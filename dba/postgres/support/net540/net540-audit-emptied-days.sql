/*
 * NET-540 step 2: find the audit rows of the days and months left with no datum before step 2,
 * and queue them for the audit jobs to count again.
 *
 * Until step 2, process_one_aud_stale_datm() left a daily audit row as it was when its day had
 * no datum, or no hourly row, left: calc_audit_datm_raw() and calc_audit_datm_hourly() return no
 * row for such a day, and the INSERT ... ON CONFLICT changed nothing. Step 2 resets those counts
 * to 0, but only for the days audited after its migration. A day that a user delete emptied
 * before then still counts its old datum, and so do its month, the stream's accumulated row of
 * every day since, and so billing's datum stored. Before NET-549 (deployed 2026-12-12),
 * delete_datm() also left the hourly count of every whole day it deleted, and queued no audit for
 * the months wholly inside its range, so those months kept all their counts and their presence.
 *
 * This script finds those rows, stream by stream. With queue set, it adds the audits that count
 * them again to solardatm.aud_stale_datm, for the audit jobs (SolarJobs) to run through the code
 * they always run:
 *
 * - day: a daily audit row with a datum, hourly or 15 minute count, or marked present, whose day
 *   has no daily aggregate row and no datum. It gets the raw audit ('0') for a datum count, the
 *   hourly audit ('h') for an hourly or 15 minute count, and the daily audit ('d') when marked
 *   present and the day has io rows (without them the daily audit changes nothing). Each of those
 *   queues the audit of its month, as always.
 * - month: a monthly audit row with a count, or marked present, whose month has no monthly or
 *   daily aggregate row and no datum, and has daily audit rows. It gets the monthly audit ('M')
 *   when that would change it, computed as the audit computes it; the audit also recomputes the
 *   stream's accumulated row for today. A month whose days are queued here is queued again by
 *   their audits, as always.
 *
 * Each is reported as emptied, or as hours-left when hourly rows remain in it without datum:
 * until NET-550 (migrate-20261128.sql), in a time zone offset from UTC by 30 or 45 minutes,
 * delete_datm() could leave the first whole UTC hour of a range neither deleted nor marked stale,
 * so that hour kept the aggregate of the datum deleted. The audits then count those hours, as they
 * are stored, and reset the rest: an hours-left day gets the hourly audit only when that would
 * change it, computed as the audit computes it. So once audited, a row is found again only with
 * nothing to queue: as hours-left, or as a day marked present with no io rows (present_left).
 *
 * These are found too, but left as they are, and reported:
 *
 * - unaligned: a row that does not start a day, or a month, in the stream's time zone now, as
 *   from before a zone change. Auditing it would delete the stream's rows less than a day, or a
 *   month, either side of it: the audit's clean-up after a zone change.
 * - has-datum: datum remain, so an aggregate row is missing for another reason, which an audit
 *   does not change.
 * - no-days: a month with no daily audit row, which the monthly audit leaves as it is.
 *
 * Node streams only: user deletes and expire delete only node datum. Not found: the days of a
 * delete by ID made before NET-549, which marked nothing stale, so they still have their
 * aggregate rows.
 *
 * Usage, on the primary (it keeps its results in a temporary table, so not on a standby), as the
 * database owner or a superuser:
 *
 *   psql -X -d solarnetwork -f net540-audit-emptied-days.sql
 *   psql -X -d solarnetwork -v queue=1 -f net540-audit-emptied-days.sql
 *
 * The first is the check, which writes nothing. psql variables:
 *
 *   queue=1    add the audits found to solardatm.aud_stale_datm, where not already there. Refused
 *              unless process_one_aud_stale_datm() is the body with step 2's reset of an emptied
 *              day, by the md5 of its source.
 *   force=1    queue even so: for a later body that keeps the reset.
 *   list=FILE  also write every row found to FILE, as CSV. It holds stream IDs: keep it out of any
 *              git work tree.
 *
 * Do not use -1 (--single-transaction): the pass commits after every 100 streams, so that it holds
 * no snapshot for long. With -1 it fails before it reads anything, having written nothing.
 *
 * The check also runs before step 2's migration (without datum_15m_count), to size the work.
 * Queue only after it: before it, the raw and hourly audits change nothing on an emptied day.
 *
 * Every read of a hypertable is of one stream, through its primary key: the stream's daily and
 * monthly audit and aggregate rows, and for each row found, at most one probe each of its datum
 * and hourly rows.
 *
 * After queueing: the raw, hourly and daily audit jobs run every 5 minutes, and the monthly one
 * every 20, each taking up to 10,000 rows a run. The audits of the days queue their months, so
 * the monthly job runs last. Once they are done, run the check again: it should find nothing to
 * queue and nothing waiting. What it still finds is what is left as it is (unaligned, has-datum,
 * no-days), the hours-left rows, and the days counted in present_left.
 */

\set ON_ERROR_STOP on
\set QUIET on
\if :{?queue}
\else
\set queue 0
\endif
\if :{?force}
\else
\set force 0
\endif

SET timezone = 'UTC';
SET statement_timeout = 0;
SET lock_timeout = '10s';
SET jit = off;
SET net540.emptied_queue = :'queue';
SET net540.emptied_force = :'force';

CREATE TEMPORARY TABLE net540_emptied (
	stream_id			UUID NOT NULL,
	rec					TEXT NOT NULL,
	ts_start			TIMESTAMP WITH TIME ZONE NOT NULL,
	local_start			TIMESTAMP NOT NULL,
	datum_count			BIGINT NOT NULL,
	datum_hourly_count	BIGINT NOT NULL,
	datum_15m_count		BIGINT NOT NULL,
	datum_daily_count	BIGINT,
	present				BOOLEAN NOT NULL,
	io					BOOLEAN,
	status				TEXT NOT NULL,
	kinds				TEXT,
	waiting				INTEGER NOT NULL,
	queued				INTEGER NOT NULL
);

DO $do$
DECLARE
	do_queue	CONSTANT BOOLEAN := current_setting('net540.emptied_queue')::BOOLEAN;
	do_force	CONSTANT BOOLEAN := current_setting('net540.emptied_force')::BOOLEAN;

	-- md5 of the prosrc of process_one_aud_stale_datm() with step 2's reset of an emptied day
	fixed_md5	CONSTANT TEXT := '1ef77bf8dcf2eaef5c315eef660d7ca9';

	-- before step 2's migration, the audit tables have no datum_15m_count
	has_15m		CONSTANT BOOLEAN := EXISTS (
		SELECT 1
		FROM pg_catalog.pg_attribute
		WHERE attrelid = 'solardatm.aud_datm_daily'::regclass
			AND attname = 'datum_15m_count'
			AND NOT attisdropped
	);

	/*
	 * The rows of one stream ($1, in time zone $2) that count something, with no aggregate row
	 * for their day or month. A month's window and time zone are the monthly audit's.
	 */
	find_sql	CONSTANT TEXT := format($sql$
		WITH aud AS MATERIALIZED (
			SELECT a.ts_start, a.datum_count, a.datum_hourly_count, %1$s AS datum_15m_count,
				a.datum_daily_pres
			FROM solardatm.aud_datm_daily a
			WHERE a.stream_id = $1
		)
		, agg AS MATERIALIZED (
			SELECT d.ts_start
			FROM solardatm.agg_datm_daily d
			WHERE d.stream_id = $1
		)
		, aggm AS MATERIALIZED (
			SELECT d.ts_start
			FROM solardatm.agg_datm_monthly d
			WHERE d.stream_id = $1
		)
		SELECT 'day' AS rec
			, a.ts_start
			, a.datum_count::BIGINT AS datum_count
			, a.datum_hourly_count::BIGINT AS datum_hourly_count
			, a.datum_15m_count::BIGINT AS datum_15m_count
			, NULL::BIGINT AS datum_daily_count
			, a.datum_daily_pres AS present
			, a.ts_start = date_trunc('day', a.ts_start AT TIME ZONE $2) AT TIME ZONE $2 AS aligned
			, TRUE AS has_days
		FROM aud a
		WHERE (a.datum_count <> 0 OR a.datum_hourly_count <> 0 OR a.datum_15m_count <> 0
				OR a.datum_daily_pres)
			AND NOT EXISTS (SELECT 1 FROM agg WHERE agg.ts_start = a.ts_start)
		UNION ALL
		SELECT 'month'
			, m.ts_start
			, m.datum_count
			, m.datum_hourly_count
			, %2$s
			, m.datum_daily_count
			, m.datum_monthly_pres
			, m.ts_start = date_trunc('month', m.ts_start AT TIME ZONE $2) AT TIME ZONE $2
			, EXISTS (
				SELECT 1
				FROM aud
				WHERE aud.ts_start >= m.ts_start
					AND aud.ts_start < (m.ts_start AT TIME ZONE $2 + INTERVAL '1 month') AT TIME ZONE $2
			)
		FROM solardatm.aud_datm_monthly m
		WHERE m.stream_id = $1
			AND (m.datum_count <> 0 OR m.datum_hourly_count <> 0 OR m.datum_daily_count <> 0
				OR %2$s <> 0 OR m.datum_monthly_pres)
			AND NOT EXISTS (SELECT 1 FROM aggm WHERE aggm.ts_start = m.ts_start)
			AND NOT EXISTS (
				SELECT 1
				FROM agg
				WHERE agg.ts_start >= m.ts_start
					AND agg.ts_start < (m.ts_start AT TIME ZONE $2 + INTERVAL '1 month') AT TIME ZONE $2
			)
		$sql$
		, CASE WHEN has_15m THEN 'a.datum_15m_count' ELSE '0' END
		, CASE WHEN has_15m THEN 'm.datum_15m_count' ELSE '0' END);

	proc_md5	TEXT;
	total		INTEGER;
	s			RECORD;
	c			RECORD;
	tz			TEXT;
	ts_end		TIMESTAMP WITH TIME ZONE;
	st			TEXT;
	k			TEXT;
	hc			INTEGER;
	fc			INTEGER;
	io			BOOLEAN;
	same		BOOLEAN;
	n_wait		INTEGER;
	n_queued	INTEGER;
	n_streams	INTEGER := 0;
	n_found		INTEGER := 0;
	started		CONSTANT TIMESTAMP WITH TIME ZONE := clock_timestamp();
BEGIN
	-- fails here when run in a transaction block (psql -1), before reading anything
	COMMIT;

	SELECT md5(p.prosrc) INTO proc_md5
	FROM pg_catalog.pg_proc p
	WHERE p.oid = 'solardatm.process_one_aud_stale_datm(character)'::regprocedure;

	IF proc_md5 IS DISTINCT FROM fixed_md5 THEN
		IF NOT do_queue THEN
			RAISE NOTICE 'process_one_aud_stale_datm() is not the body with step 2''s reset of an emptied day (md5 %, not %): queue only after step 2''s migration',
				proc_md5, fixed_md5;
		ELSIF NOT do_force THEN
			RAISE EXCEPTION 'process_one_aud_stale_datm() is not the body with step 2''s reset of an emptied day (md5 %, not %): nothing queued',
				proc_md5, fixed_md5
			USING HINT = 'Queue after step 2''s migration, or set force=1 to queue anyway.';
		ELSE
			RAISE WARNING 'process_one_aud_stale_datm() is not the body with step 2''s reset of an emptied day (md5 %, not %): queueing anyway (force)',
				proc_md5, fixed_md5;
		END IF;
	END IF;

	SELECT count(*) INTO total FROM solardatm.da_datm_meta;
	RAISE NOTICE '%: % streams to read%', CASE WHEN do_queue THEN 'queue' ELSE 'check' END, total,
		CASE WHEN has_15m THEN '' ELSE ' (no datum_15m_count: before step 2)' END;

	FOR s IN
		SELECT m.stream_id
		FROM solardatm.da_datm_meta m
		ORDER BY m.stream_id
	LOOP
		-- the time zone as the audit finds it
		tz := COALESCE(
			(SELECT f.time_zone FROM solardatm.find_metadata_for_stream_all(s.stream_id) f),
			'UTC');

		FOR c IN EXECUTE find_sql USING s.stream_id, tz LOOP
			ts_end := (c.ts_start AT TIME ZONE tz
				+ CASE c.rec WHEN 'day' THEN INTERVAL '1 day' ELSE INTERVAL '1 month' END) AT TIME ZONE tz;
			k := NULL;
			io := NULL;
			n_wait := 0;
			n_queued := 0;

			IF NOT c.aligned THEN
				st := 'unaligned';
			ELSIF NOT c.has_days THEN
				st := 'no-days';
			ELSE
				-- the windows of calc_audit_datm_raw() and calc_audit_datm_hourly()
				PERFORM 1
				FROM solardatm.da_datm d
				WHERE d.stream_id = s.stream_id
					AND d.ts >= c.ts_start
					AND d.ts < ts_end
				LIMIT 1;
				IF FOUND THEN
					st := 'has-datum';
				ELSE
					PERFORM 1
					FROM solardatm.agg_datm_hourly h
					WHERE h.stream_id = s.stream_id
						AND h.ts_start >= c.ts_start
						AND h.ts_start < ts_end
					LIMIT 1;
					st := CASE WHEN FOUND THEN 'hours-left' ELSE 'emptied' END;

					-- the audits that would change the row, computed as the audit computes them
					-- where that is not 0 (to_jsonb() for datum_15m_count, which the calc
					-- functions return only after step 2)
					IF c.rec = 'month' THEN
						SELECT (m.datum_count, m.datum_hourly_count, m.datum_daily_count,
								m.datum_monthly_pres,
								COALESCE((to_jsonb(m) ->> 'datum_15m_count')::INTEGER, 0))
							IS NOT DISTINCT FROM (c.datum_count, c.datum_hourly_count,
								c.datum_daily_count, c.present, c.datum_15m_count)
						INTO same
						FROM solardatm.calc_audit_datm_monthly(s.stream_id, c.ts_start, ts_end) m;
						k := CASE WHEN same IS FALSE THEN 'M' END;
					ELSE
						hc := 0;
						fc := 0;
						IF st = 'hours-left' THEN
							SELECT h.datum_hourly_count, (to_jsonb(h) ->> 'datum_15m_count')::INTEGER
							INTO hc, fc
							FROM solardatm.calc_audit_datm_hourly(s.stream_id, c.ts_start, ts_end) h;
							hc := COALESCE(hc, 0);
							fc := COALESCE(fc, 0);
						END IF;

						-- the daily audit changes nothing on a day with no io rows
						io := FALSE;
						IF c.present THEN
							PERFORM 1
							FROM solardatm.aud_datm_io i
							WHERE i.stream_id = s.stream_id
								AND i.ts_start >= c.ts_start
								AND i.ts_start < ts_end
							LIMIT 1;
							io := FOUND;
						END IF;

						k := NULLIF(concat(
							CASE WHEN c.datum_count <> 0 THEN '0' END,
							CASE WHEN c.datum_hourly_count <> hc OR c.datum_15m_count <> fc THEN 'h' END,
							CASE WHEN c.present AND io THEN 'd' END), '');
					END IF;

					IF k IS NOT NULL THEN
						SELECT count(*) INTO n_wait
						FROM solardatm.aud_stale_datm a
						WHERE a.aud_kind = ANY (string_to_array(k, NULL)::CHARACTER[])
							AND a.ts_start = c.ts_start
							AND a.stream_id = s.stream_id;

						IF do_queue THEN
							INSERT INTO solardatm.aud_stale_datm (stream_id, ts_start, aud_kind)
							SELECT s.stream_id, c.ts_start, x.kind
							FROM unnest(string_to_array(k, NULL)::CHARACTER[]) AS x(kind)
							ON CONFLICT DO NOTHING;
							GET DIAGNOSTICS n_queued = ROW_COUNT;
						END IF;
					END IF;
				END IF;
			END IF;

			INSERT INTO pg_temp.net540_emptied (stream_id, rec, ts_start, local_start, datum_count,
				datum_hourly_count, datum_15m_count, datum_daily_count, present, io, status, kinds,
				waiting, queued)
			VALUES (s.stream_id, c.rec, c.ts_start, c.ts_start AT TIME ZONE tz, c.datum_count,
				c.datum_hourly_count, c.datum_15m_count, c.datum_daily_count, c.present, io, st, k,
				n_wait, n_queued);
			n_found := n_found + 1;
		END LOOP;

		n_streams := n_streams + 1;
		IF n_streams % 100 = 0 THEN
			COMMIT;
		END IF;
		IF n_streams % 2000 = 0 THEN
			RAISE NOTICE '% of % streams read, % rows found, %', n_streams, total, n_found,
				date_trunc('second', clock_timestamp() - started);
		END IF;
	END LOOP;

	RAISE NOTICE '% streams read, % rows found, %', n_streams, n_found,
		date_trunc('second', clock_timestamp() - started);
END
$do$;

\echo
\echo 'Rows found, by status. present: rows marked present (datum_daily_pres or datum_monthly_pres);'
\echo 'present_left: emptied and hours-left days marked present with no io rows, which no audit'
\echo 'resets; to_queue: emptied and hours-left rows with an audit that would change them; waiting:'
\echo 'of those audits, already in aud_stale_datm before this run; queued: added by this run.'
SELECT rec
	, status
	, count(*) AS rows
	, count(DISTINCT stream_id) AS streams
	, sum(datum_count) AS datum
	, sum(datum_hourly_count) AS hourly
	, sum(datum_15m_count) AS fifteen
	, sum(datum_daily_count) AS daily
	, count(*) FILTER (WHERE present) AS present
	, count(*) FILTER (WHERE present AND NOT io) AS present_left
	, min(local_start)::DATE AS first
	, max(local_start)::DATE AS last
	, count(*) FILTER (WHERE kinds IS NOT NULL) AS to_queue
	, sum(waiting) AS waiting
	, sum(queued) AS queued
FROM pg_temp.net540_emptied
GROUP BY rec, status
ORDER BY rec, status;

\echo 'The rows to queue, by year of their day or month in the stream''s time zone.'
SELECT extract(YEAR FROM local_start)::INTEGER AS year
	, count(*) FILTER (WHERE rec = 'day') AS days
	, count(*) FILTER (WHERE rec = 'month') AS months
	, count(DISTINCT stream_id) AS streams
	, sum(datum_count) FILTER (WHERE rec = 'day') AS day_datum
	, sum(datum_hourly_count) FILTER (WHERE rec = 'day') AS day_hourly
	, count(*) FILTER (WHERE rec = 'day' AND present) AS day_present
	, sum(datum_count) FILTER (WHERE rec = 'month') AS month_datum
	, sum(datum_hourly_count) FILTER (WHERE rec = 'month') AS month_hourly
FROM pg_temp.net540_emptied
WHERE kinds IS NOT NULL
GROUP BY 1
ORDER BY 1;

\echo 'The audits of the rows to queue, by kind.'
SELECT x.kind
	, count(*) AS audits
FROM pg_temp.net540_emptied e
CROSS JOIN LATERAL unnest(string_to_array(e.kinds, NULL)) AS x(kind)
GROUP BY x.kind
ORDER BY x.kind;

\if :{?list}
\o :list
COPY (
	SELECT stream_id, rec, ts_start, local_start, status, kinds, datum_count, datum_hourly_count,
		datum_15m_count, datum_daily_count, present, waiting, queued
	FROM pg_temp.net540_emptied
	ORDER BY stream_id, rec, ts_start
) TO STDOUT WITH (FORMAT csv, HEADER);
\o
\echo 'Every row found written to' :list
\endif
