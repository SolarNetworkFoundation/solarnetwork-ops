/*
 * NET-540: mark stale the hours whose rollup read raw datum stored as array slices, where the
 * stored hourly row differs from today's rollup, so that stale processing computes them again
 * from the rewritten arrays (D18, for the slice hours only).
 *
 * The backfill (net540-backfill.sh) in count mode left out every hour whose rollup would read a
 * slice. Once its rewrite command had stored those datum from position 1, retry and fill
 * computed the hours, and listed in net540_backfill.diff each one whose stored hourly row
 * differs from today's rollup. The backfill never changes an hourly row, so those rows are
 * stored as they were: some as an older rollup left them, some computed while the arrays were
 * slices, which the rollup misread.
 *
 * This script takes those hours: the rows of the list compared after the last slice was
 * rewritten, with the verdict read_end, compact or other. With queue set, it adds each one to
 * solardatm.agg_stale_datm as an hour ('h'), for the hourly job (SolarJobs) to process as it
 * does any stale hour:
 *
 * - The hourly row is replaced by today's rollup. Its 15 minute rows are computed with it and,
 *   being equal already, are not rewritten.
 * - The hour's day is marked stale, then the day's month, and each queues its audits, which
 *   count what they counted before.
 * - For a node stream, SolarJobs raises a datum/agg/update event for each hour, day and month
 *   it processes, and every event hook of the node's owner that matches gets a task: a message
 *   to the hook's service, about an hour long past. The hours of a stream with such a hook are
 *   held back unless hooks is set.
 * - No SolarFlux message: only the current hour, day and month are published.
 *
 * Each hour taken is given a status, and only an unchanged one is queued:
 *
 * - unchanged: the hourly row is the one the backfill compared, by its md5.
 * - changed: the row differs from the one compared, so it was computed again since.
 * - gone: the hour has no hourly row now.
 * - no_meta: the stream has no metadata now. Processing would delete the hourly row.
 *
 * Left alone, and reported: the hours listed before the rewrite (counted only), and any
 * stored_only hour listed after it. Marked stale, a stored_only hour loses its hourly row,
 * which may be the only copy of its values.
 *
 * Usage, on the primary (it keeps its results in a temporary table, so not on a standby), as
 * the role the backfill ran as, and before net540-backfill.sh drop, which removes the list:
 *
 *   psql -X -d solarnetwork -f net540-slice-hours-stale.sql
 *   psql -X -d solarnetwork -v queue=1 -f net540-slice-hours-stale.sql
 *
 * The first is the check, which writes nothing. psql variables:
 *
 *   queue=1    add the unchanged hours to solardatm.agg_stale_datm, where not already there.
 *              Refused while a slice is still listed as found (not rewritten): an hour
 *              processed while its datum are slices is misread again.
 *   hooks=1    take also the hours of streams with a matching event hook.
 *   batch=N    hours added in one transaction (default 1000).
 *   hold=N     before each batch, wait while more than N hours are in the hourly stale queue
 *              (default 1000; 0 never waits, and queues everything at once).
 *   pause=N    seconds between looks at the queue while waiting (default 10).
 *   list=FILE  also write every hour taken to FILE, as CSV. It holds stream IDs: keep it out of
 *              any git work tree. Once the hours are processed and the backfill's schema is
 *              dropped, it is the only record of which hours were queued.
 *
 * The hourly job takes stale hours in no particular order, so the hours of datum arriving now
 * wait among whatever else is queued. Hence the batches: no more than hold + batch hours are in
 * the queue once a batch is added, 2,000 with the defaults. They are added in stream and then
 * time order, so the hours of one day mostly reach the queue together and the day is computed
 * once.
 *
 * It can be stopped at any time and run again: each batch is committed, a queued hour is
 * reported as waiting until it is processed, and as changed after that. Do not use -1
 * (--single-transaction): with it the script fails before it reads anything.
 *
 * Once the queue has drained, run the check again: every hour queued should be changed, with
 * none unchanged other than those held back for a hook, and none waiting.
 *
 * The md5 of a row depends on how the session writes a timestamp. The time zone is set to UTC
 * here, as the backfill set it; the rest is left to the role's settings, hence the same role. A
 * check that finds every hour changed, before any was queued, means the settings differ.
 *
 * Reads: the backfill's list, and for each stream the hourly rows of its listed hours, one
 * probe each through the primary key within the stream's first and last listed hour, given as
 * literals. No raw datum is read.
 */

\set ON_ERROR_STOP on
\set QUIET on
\if :{?queue}
\else
\set queue 0
\endif
\if :{?hooks}
\else
\set hooks 0
\endif
\if :{?batch}
\else
\set batch 1000
\endif
\if :{?hold}
\else
\set hold 1000
\endif
\if :{?pause}
\else
\set pause 10
\endif

SET timezone = 'UTC';
SET statement_timeout = 0;
SET lock_timeout = '10s';
SET jit = off;
SET net540.slice_queue = :'queue';
SET net540.slice_hooks = :'hooks';
SET net540.slice_batch = :'batch';
SET net540.slice_hold = :'hold';
SET net540.slice_pause = :'pause';

CREATE TEMPORARY TABLE net540_slice_hours (
	stream_id			UUID NOT NULL,
	ts_start			TIMESTAMP WITH TIME ZONE NOT NULL,
	verdict				TEXT NOT NULL,
	kind				CHARACTER(1),
	stored_md5			TEXT NOT NULL,
	now_md5				TEXT,
	status				TEXT,
	hook				BOOLEAN NOT NULL DEFAULT FALSE,
	waiting				BOOLEAN NOT NULL DEFAULT FALSE,
	seq					INTEGER,
	queued				BOOLEAN NOT NULL DEFAULT FALSE,
	PRIMARY KEY (stream_id, ts_start)
);

DO $do$
DECLARE
	do_queue	CONSTANT BOOLEAN := current_setting('net540.slice_queue')::BOOLEAN;
	do_hooks	CONSTANT BOOLEAN := current_setting('net540.slice_hooks')::BOOLEAN;
	batch		CONSTANT INTEGER := current_setting('net540.slice_batch')::INTEGER;
	hold		CONSTANT INTEGER := current_setting('net540.slice_hold')::INTEGER;
	pause		CONSTANT INTEGER := current_setting('net540.slice_pause')::INTEGER;

	-- the topic of the event SolarJobs raises for each node aggregate it processes
	-- (AggregateUpdatedEventInfo.AGGREGATE_UPDATED_TOPIC)
	topic		CONSTANT TEXT := 'datum/agg/update';

	cut			TIMESTAMP WITH TIME ZONE;
	n_found		BIGINT;
	n_before	BIGINT;
	n_taken		BIGINT;
	n_todo		BIGINT;
	n_wait		INTEGER;
	n_ins		BIGINT;
	n_queued	BIGINT := 0;
	n_batches	INTEGER := 0;
	n_holds		INTEGER := 0;
	pos			BIGINT := 0;
	s			RECORD;
	meta		RECORD;
	has_meta	BOOLEAN;
	has_hook	BOOLEAN;
	started		CONSTANT TIMESTAMP WITH TIME ZONE := clock_timestamp();
BEGIN
	-- fails here when run in a transaction block (psql -1), before reading anything
	COMMIT;

	IF batch < 1 OR hold < 0 OR pause < 1 THEN
		RAISE EXCEPTION 'batch and pause must be 1 or more, and hold 0 or more';
	END IF;

	IF to_regclass('net540_backfill.diff') IS NULL OR to_regclass('net540_backfill.slice') IS NULL THEN
		RAISE EXCEPTION 'net540_backfill.diff or net540_backfill.slice is not here: the hours come from the backfill''s lists'
		USING HINT = 'They are removed by net540-backfill.sh drop. Nothing was read or queued.';
	END IF;

	-- the rewrite: every listed slice stored from position 1, the last one at cut
	SELECT count(*) FILTER (WHERE sl.state = 'found')
		, max(sl.rewritten) FILTER (WHERE sl.state = 'rewritten')
	INTO n_found, cut
	FROM net540_backfill.slice sl;

	IF cut IS NULL THEN
		RAISE EXCEPTION 'no slice is listed as rewritten: there are no hours to take'
		USING HINT = 'The hours are those the backfill compared after its rewrite command.';
	END IF;
	IF n_found > 0 THEN
		IF do_queue THEN
			RAISE EXCEPTION '% listed slices are still found, not rewritten: nothing queued', n_found
			USING HINT = 'Run net540-backfill.sh rewrite, then retry the chunks and fill: an hour processed while its datum are slices is misread again.';
		END IF;
		RAISE WARNING '% listed slices are still found, not rewritten: queue is refused until they are',
			n_found;
	END IF;

	-- the hours compared after the rewrite; those from before it are counted only
	INSERT INTO pg_temp.net540_slice_hours (stream_id, ts_start, verdict, kind, stored_md5)
	SELECT d.stream_id, d.ts_start, d.verdict, d.kind, d.stored_md5
	FROM net540_backfill.diff d
	WHERE NOT d.dry
		AND d.compared > cut;
	GET DIAGNOSTICS n_taken = ROW_COUNT;

	SELECT count(*) INTO n_before
	FROM net540_backfill.diff d
	WHERE NOT d.dry
		AND d.compared <= cut;

	RAISE NOTICE '%: the last slice was rewritten at %; % hours listed after it are taken, % listed before it are left alone',
		CASE WHEN do_queue THEN 'queue' ELSE 'check' END, cut, n_taken, n_before;

	-- each stream's hourly rows as stored now: one probe an hour through the primary key, the
	-- stream and its time bounds as literals so that chunks are excluded when it is planned
	FOR s IN
		SELECT t.stream_id, min(t.ts_start) AS ts_min, max(t.ts_start) AS ts_max
		FROM pg_temp.net540_slice_hours t
		GROUP BY t.stream_id
		ORDER BY t.stream_id
	LOOP
		-- the metadata as stale processing finds it; only a node stream raises events
		SELECT m.obj_id, m.source_id, m.kind INTO meta
		FROM solardatm.find_metadata_for_stream(s.stream_id) m;
		has_meta := FOUND;
		has_hook := has_meta AND meta.kind = 'n' AND EXISTS (
			SELECT 1
			FROM solaruser.find_user_node_event_tasks(meta.obj_id
				, meta.source_id::CHARACTER VARYING(64), topic)
		);

		EXECUTE format($sql$
			UPDATE pg_temp.net540_slice_hours t
			SET now_md5 = (
					SELECT md5((ROW(h.stream_id, h.ts_start, h.data_i, h.data_a, h.data_s, h.data_t
						, h.stat_i, h.read_a)::solardatm.agg_datm)::text)
					FROM solardatm.agg_datm_hourly h
					WHERE h.stream_id = %1$L::uuid
						AND h.ts_start >= %2$L::timestamptz
						AND h.ts_start <= %3$L::timestamptz
						AND h.ts_start = t.ts_start
				)
				, waiting = EXISTS (
					SELECT 1
					FROM solardatm.agg_stale_datm st
					WHERE st.agg_kind = 'h'
						AND st.ts_start = t.ts_start
						AND st.stream_id = t.stream_id
				)
				, hook = %4$L::boolean
				, status = CASE WHEN %5$L::boolean THEN NULL ELSE 'no_meta' END
			WHERE t.stream_id = %1$L::uuid
			$sql$, s.stream_id, s.ts_min, s.ts_max, has_hook, has_meta);
		COMMIT;
	END LOOP;

	UPDATE pg_temp.net540_slice_hours t
	SET status = CASE
			WHEN t.verdict NOT IN ('read_end', 'compact', 'other') THEN t.verdict
			WHEN t.status IS NOT NULL THEN t.status
			WHEN t.now_md5 IS NULL THEN 'gone'
			WHEN t.now_md5 = t.stored_md5 THEN 'unchanged'
			ELSE 'changed'
		END;

	-- the hours to queue, numbered in stream and time order
	UPDATE pg_temp.net540_slice_hours t
	SET seq = x.seq
	FROM (
		SELECT c.stream_id, c.ts_start
			, row_number() OVER (ORDER BY c.stream_id, c.ts_start) AS seq
		FROM pg_temp.net540_slice_hours c
		WHERE c.status = 'unchanged'
			AND NOT c.waiting
			AND (do_hooks OR NOT c.hook)
	) x
	WHERE t.stream_id = x.stream_id
		AND t.ts_start = x.ts_start;
	GET DIAGNOSTICS n_todo = ROW_COUNT;
	COMMIT;

	IF NOT do_queue THEN
		RAISE NOTICE 'check: % hours to queue; nothing written', n_todo;
		RETURN;
	ELSIF n_todo = 0 THEN
		RAISE NOTICE 'queue: no hour to queue; nothing written';
		RETURN;
	END IF;

	WHILE pos < n_todo LOOP
		-- hold back while the hourly job has more than hold hours waiting
		IF hold > 0 THEN
			LOOP
				SELECT count(*) INTO n_wait
				FROM (
					SELECT 1
					FROM solardatm.agg_stale_datm
					WHERE agg_kind = 'h'
					LIMIT hold + 1
				) x;
				COMMIT;
				EXIT WHEN n_wait <= hold;
				IF n_holds % 30 = 0 THEN
					RAISE NOTICE 'waiting: more than % hours in the hourly stale queue; % of % queued, %',
						hold, n_queued, n_todo, date_trunc('second', clock_timestamp() - started);
				END IF;
				n_holds := n_holds + 1;
				PERFORM pg_sleep(pause);
			END LOOP;
		END IF;

		INSERT INTO solardatm.agg_stale_datm (stream_id, ts_start, agg_kind)
		SELECT t.stream_id, t.ts_start, 'h'
		FROM pg_temp.net540_slice_hours t
		WHERE t.seq > pos
			AND t.seq <= pos + batch
		ORDER BY t.seq
		ON CONFLICT DO NOTHING;
		GET DIAGNOSTICS n_ins = ROW_COUNT;

		UPDATE pg_temp.net540_slice_hours t
		SET queued = TRUE
		WHERE t.seq > pos
			AND t.seq <= pos + batch;
		COMMIT;

		pos := pos + batch;
		n_queued := n_queued + n_ins;
		n_batches := n_batches + 1;
		IF n_batches % 10 = 0 AND pos < n_todo THEN
			RAISE NOTICE '% of % hours queued, %', n_queued, n_todo,
				date_trunc('second', clock_timestamp() - started);
		END IF;
	END LOOP;

	RAISE NOTICE 'queue: % hours added to the hourly stale queue in % batches, %; check again once the hourly job has processed them',
		n_queued, n_batches, date_trunc('second', clock_timestamp() - started);
END
$do$;

\echo
\echo 'The hours taken, by stream kind (n node, l location), verdict and status. Of the unchanged'
\echo 'hours: hook, those of a stream with a matching event hook; waiting, those already in the'
\echo 'stale queue before this run; to_queue, those this run queues (less the two before, unless'
\echo 'hooks is set); queued, those it has added, or found added meanwhile.'
SELECT kind
	, verdict
	, status
	, count(*) AS hours
	, count(DISTINCT stream_id) AS streams
	, min(ts_start)::DATE AS first
	, max(ts_start)::DATE AS last
	, count(*) FILTER (WHERE status = 'unchanged' AND hook) AS hook
	, count(*) FILTER (WHERE status = 'unchanged' AND waiting) AS waiting
	, count(seq) AS to_queue
	, count(*) FILTER (WHERE queued) AS queued
FROM pg_temp.net540_slice_hours
GROUP BY kind, verdict, status
ORDER BY kind, verdict, status;

\echo 'The hours to queue, by year (UTC), with the UTC days they fall on: about the days, and'
\echo 'through them the months, that are computed again after the hours.'
SELECT extract(YEAR FROM ts_start)::INTEGER AS year
	, count(*) AS hours
	, count(DISTINCT stream_id) AS streams
	, count(DISTINCT (stream_id, ts_start::DATE)) AS days
	, count(DISTINCT (stream_id, date_trunc('month', ts_start))) AS months
	, count(*) FILTER (WHERE queued) AS queued
FROM pg_temp.net540_slice_hours
WHERE seq IS NOT NULL
GROUP BY 1
ORDER BY 1;

\if :{?list}
\o :list
COPY (
	SELECT stream_id, ts_start, kind, verdict, status, hook, waiting, queued
	FROM pg_temp.net540_slice_hours
	ORDER BY stream_id, ts_start
) TO STDOUT WITH (FORMAT csv, HEADER);
\o
\echo 'Every hour taken written to' :list
\endif
