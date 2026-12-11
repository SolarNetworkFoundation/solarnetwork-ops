/*
 * NET-540 step 2: install the net540_audit schema, which net540-audit-history.sh uses to count
 * the 15 minute rows of the stream-days audited before step 2 was deployed (plan section 8).
 *
 * Run by `net540-audit-history.sh install`, never by hand, with the psql variable
 * script_version, the script's version.
 *
 * Step 2's migration adds datum_15m_count to the three datum audit tables with a default of 0,
 * and from then on the hourly audit pass, process_one_aud_stale_datm('h'), sets it for each day
 * it recomputes. The days audited before then keep 0, although their 15 minute rows are stored
 * (step 1 and its backfill). The pass installed here sets them. For every daily audit row it
 * computes what the hourly audit pass would, with the same function over the same day:
 * calc_audit_datm_hourly() from the row's start to one day later in the stream's time zone, the
 * zone found as that pass finds it. It sets datum_15m_count where it differs, and queues the
 * monthly audit of each month whose days it changed (an 'M' row in aud_stale_datm), as the
 * hourly audit pass does. The monthly audit job then recomputes those months, and with them the
 * stream's accumulated row for today, through the code it always runs. aud_acc_datm_daily needs
 * nothing for the past: each of its rows is the sum of the stream's monthly rows on its day.
 *
 * Nothing else changes: no other column, no audit row added or removed, no hourly audit queued.
 * A day with no hourly row is left as it is, as the hourly audit pass leaves it.
 *
 * Everything the pass keeps is in this schema: dropping it (`net540-audit-history.sh drop`)
 * removes it all. Every read of a hypertable goes stream by stream through its primary key,
 * with the stream and the time bounds as literals.
 */

\set ON_ERROR_STOP on
SET timezone = 'UTC';

CREATE SCHEMA net540_audit;
COMMENT ON SCHEMA net540_audit IS
	'NET-540 step 2: the pass that counts the 15 minute rows of the days audited before step 2. Drop it when done.';

-- ---------------------------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------------------------

/* What the pass was installed for, in one row. */
CREATE TABLE net540_audit.setting (
	id					BOOLEAN NOT NULL DEFAULT TRUE PRIMARY KEY CHECK (id),
	installed			TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
	script_version		INTEGER NOT NULL
);
INSERT INTO net540_audit.setting (script_version) VALUES (:'script_version');

/* stop asks a running pass to stop after the unit it is on. */
CREATE TABLE net540_audit.control (
	id					BOOLEAN NOT NULL DEFAULT TRUE PRIMARY KEY CHECK (id),
	stop				BOOLEAN NOT NULL DEFAULT FALSE,
	changed				TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);
INSERT INTO net540_audit.control DEFAULT VALUES;

/*
 * The streams to do: every stream with a row in aud_datm_daily when the pass was installed.
 * Their daily audit rows are done in time order, a unit (one transaction) at a time; pos is the
 * start of the last row done (-infinity before the first). done is set when no row is left
 * after pos, failed when a unit of the stream met an error its data can cause (the hourly audit
 * pass would meet it too); a failed stream is passed over, its rows from pos on not done. The
 * counters add up its units:
 *   days      daily audit rows read
 *   counted   of them, rows of a day with hourly rows (the others are left as they are)
 *   changed   rows whose datum_15m_count was set
 *   added     the sum of what was set less what was there (15 minute rows now counted)
 *   months    monthly audits queued (rows inserted into aud_stale_datm; a month already queued
 *             is not counted again)
 */
CREATE TABLE net540_audit.stream (
	stream_id			UUID NOT NULL PRIMARY KEY,
	pos					TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT '-infinity',
	done				TIMESTAMP WITH TIME ZONE,
	failed				TIMESTAMP WITH TIME ZONE,
	failure				TEXT,
	units				INTEGER NOT NULL DEFAULT 0,
	days				BIGINT NOT NULL DEFAULT 0,
	counted				BIGINT NOT NULL DEFAULT 0,
	changed				BIGINT NOT NULL DEFAULT 0,
	added				BIGINT NOT NULL DEFAULT 0,
	months				BIGINT NOT NULL DEFAULT 0
);
CREATE INDEX stream_todo_idx ON net540_audit.stream (stream_id) WHERE done IS NULL AND failed IS NULL;

/* One row for each unit done, for the pace (status) and the record. */
CREATE TABLE net540_audit.unit_log (
	at					TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT clock_timestamp(),
	stream_id			UUID NOT NULL,
	pos_from			TIMESTAMP WITH TIME ZONE NOT NULL,
	pos_to				TIMESTAMP WITH TIME ZONE NOT NULL,
	days				INTEGER NOT NULL,
	counted				INTEGER NOT NULL,
	changed				INTEGER NOT NULL,
	added				BIGINT NOT NULL,
	months				INTEGER NOT NULL,
	ms					NUMERIC NOT NULL
);
CREATE INDEX unit_log_at_idx ON net540_audit.unit_log (at);

/* What do_unit() returns. */
CREATE TYPE net540_audit.unit_result AS (
	pos_to				TIMESTAMP WITH TIME ZONE,
	done				BOOLEAN,
	days				INTEGER,
	counted				INTEGER,
	changed				INTEGER,
	added				BIGINT,
	months				INTEGER
);

-- ---------------------------------------------------------------------------------------------
-- Functions
-- ---------------------------------------------------------------------------------------------

/*
 * Every stream with a row in aud_datm_daily, in order: a skip scan of the primary key, one
 * probe of each chunk's index for each stream.
 */
CREATE FUNCTION net540_audit.audited_streams() RETURNS SETOF UUID LANGUAGE sql STABLE AS $$
	WITH RECURSIVE s AS (
		(SELECT a.stream_id FROM solardatm.aud_datm_daily a ORDER BY a.stream_id LIMIT 1)
		UNION ALL
		SELECT (
			SELECT a.stream_id FROM solardatm.aud_datm_daily a
			WHERE a.stream_id > s.stream_id
			ORDER BY a.stream_id
			LIMIT 1
		)
		FROM s
		WHERE s.stream_id IS NOT NULL
	)
	SELECT s.stream_id FROM s WHERE s.stream_id IS NOT NULL
$$;

/* The stream's time zone, as process_one_aud_stale_datm() finds it. */
CREATE FUNCTION net540_audit.stream_zone(p_sid UUID) RETURNS TEXT LANGUAGE sql STABLE AS $$
	SELECT COALESCE((SELECT m.time_zone FROM solardatm.find_metadata_for_stream_all(p_sid) m LIMIT 1), 'UTC')
$$;

/*
 * Why the pass should wait, or NULL to go on:
 *   p_max_m     more than this many monthly audits queued (0: never)
 *   p_max_lag   a replica more than this many bytes of WAL behind, or a replication slot
 *               holding more (0: never)
 *   p_replicas  fewer replicas streaming (0: never)
 */
CREATE FUNCTION net540_audit.hold_reason(
		p_max_m		INTEGER,
		p_max_lag	BIGINT,
		p_replicas	INTEGER
	) RETURNS TEXT LANGUAGE plpgsql STABLE AS $$
DECLARE
	n			INTEGER;
	lag			NUMERIC;
	slot		TEXT;
BEGIN
	IF p_max_m > 0 THEN
		SELECT count(*) INTO n
		FROM (SELECT 1 FROM solardatm.aud_stale_datm WHERE aud_kind = 'M' LIMIT p_max_m + 1) x;
		IF n > p_max_m THEN
			RETURN 'monthly audit queue over ' || p_max_m;
		END IF;
	END IF;
	IF p_replicas > 0 OR p_max_lag > 0 THEN
		SELECT count(*) FILTER (WHERE r.state = 'streaming')
			, max(pg_wal_lsn_diff(pg_current_wal_lsn(), r.replay_lsn))
		INTO n, lag
		FROM pg_catalog.pg_stat_replication r;
		IF p_replicas > 0 AND n < p_replicas THEN
			RETURN n || ' of ' || p_replicas || ' replicas streaming';
		ELSIF p_max_lag > 0 AND lag > p_max_lag THEN
			RETURN 'replica ' || pg_size_pretty(lag) || ' behind';
		END IF;
	END IF;
	IF p_max_lag > 0 THEN
		-- a slot nothing reads from keeps WAL in pg_wal, and no streaming replica shows it
		SELECT s.slot_name, pg_wal_lsn_diff(pg_current_wal_lsn(), s.restart_lsn)
		INTO slot, lag
		FROM pg_catalog.pg_replication_slots s
		WHERE s.restart_lsn IS NOT NULL
		ORDER BY 2 DESC
		LIMIT 1;
		IF lag > p_max_lag THEN
			RETURN 'replication slot ' || slot || ' holds over ' || pg_size_pretty(p_max_lag) || ' of WAL';
		END IF;
	END IF;
	RETURN NULL;
END
$$;

/*
 * What work() does about an error, by its SQLSTATE:
 *   cancel     a cancel or a shutdown: raised again; the unit is rolled back
 *   transient  a lock wait, a deadlock or a serialization failure: the unit is rolled back, and
 *              work() returns, to be called again after a wait
 *   data       what the stream's own data can cause (a data exception, say: a time zone name
 *              PostgreSQL does not know), which the hourly audit pass would meet too: the unit
 *              is rolled back and the stream is marked failed and passed over
 *   fatal      anything else: the pass stops
 */
CREATE FUNCTION net540_audit.error_kind(p_state TEXT) RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
	SELECT CASE
		WHEN p_state IN ('57014', '57P01', '57P02', '57P03') THEN 'cancel'
		WHEN p_state IN ('55P03', '40P01', '40001') THEN 'transient'
		WHEN left(p_state, 2) IN ('21', '22', '23', '2F', 'P0') OR p_state IN ('20000', '54000', 'XX000') THEN 'data'
		ELSE 'fatal'
		END
$$;

/* one_line(): a message on one line, without the | psql separates fields with. */
CREATE FUNCTION net540_audit.one_line(p_text TEXT) RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
	SELECT translate(regexp_replace(COALESCE(p_text, ''), '\s+', ' ', 'g'), '|', '/')
$$;

/*
 * One unit: the next p_days daily audit rows of stream p_sid after p_pos, in time order.
 *
 * First, without locking anything, the rows are read with what calc_audit_datm_hourly() gives
 * each one's day now (a day with no hourly row gets no row from it, and is left as it is). Only
 * the rows whose count differs go further, so that a row already right is neither locked nor
 * written. Those are locked, so that no audit pass changes them until the unit commits, and in
 * a statement of its own: the next statement's snapshot, taken after the lock, computes their
 * counts again. A change to the stream's hourly or 15 minute rows that commits after that
 * snapshot leads to an hourly audit of its day (through the daily rollup it queues), which runs
 * after it and waits for the unit's lock, so the last count written is never older than the last
 * change. Each locked row whose count still differs gets the new count, and each month with a
 * row changed is queued for the monthly audit, as process_one_aud_stale_datm('h') queues it.
 */
CREATE FUNCTION net540_audit.do_unit(p_sid UUID, p_pos TIMESTAMP WITH TIME ZONE, p_days INTEGER)
	RETURNS net540_audit.unit_result LANGUAGE plpgsql VOLATILE AS $$
DECLARE
	tz			TEXT := net540_audit.stream_zone(p_sid);
	cand		TIMESTAMP WITH TIME ZONE[];
	locked		TIMESTAMP WITH TIME ZONE[];
	olds		SMALLINT[];
	r			net540_audit.unit_result;
BEGIN
	r.changed := 0;
	r.added := 0;
	r.months := 0;

	EXECUTE format($q$
		WITH a AS (
			SELECT a.ts_start, a.datum_15m_count
			FROM solardatm.aud_datm_daily a
			WHERE a.stream_id = %1$L::uuid
				AND a.ts_start > %2$L::timestamptz
			ORDER BY a.ts_start
			LIMIT %3$s
		)
		SELECT count(*)::INTEGER
			, max(a.ts_start)
			, count(x.datum_15m_count)::INTEGER
			, COALESCE(array_agg(a.ts_start ORDER BY a.ts_start)
				FILTER (WHERE x.datum_15m_count <> a.datum_15m_count), '{}')
		FROM a
		LEFT OUTER JOIN LATERAL solardatm.calc_audit_datm_hourly(%1$L::uuid, a.ts_start
			, (a.ts_start AT TIME ZONE %4$L + INTERVAL '1 day') AT TIME ZONE %4$L) x ON TRUE
		$q$, p_sid, p_pos, p_days, tz) INTO r.days, r.pos_to, r.counted, cand;
	r.done := r.days < p_days;
	r.pos_to := COALESCE(r.pos_to, p_pos);
	IF cardinality(cand) = 0 THEN
		RETURN r;
	END IF;

	EXECUTE format($q$
		SELECT COALESCE(array_agg(x.ts_start ORDER BY x.ts_start), '{}')
			, COALESCE(array_agg(x.datum_15m_count ORDER BY x.ts_start), '{}')
		FROM (
			SELECT a.ts_start, a.datum_15m_count
			FROM solardatm.aud_datm_daily a
			WHERE a.stream_id = %1$L::uuid
				AND a.ts_start >= %2$L::timestamptz
				AND a.ts_start <= %3$L::timestamptz
				AND a.ts_start = ANY(%4$L::timestamptz[])
			ORDER BY a.ts_start
			FOR UPDATE
		) x
		$q$, p_sid, cand[1], cand[cardinality(cand)], cand) INTO locked, olds;
	IF cardinality(locked) = 0 THEN
		-- deleted meanwhile
		RETURN r;
	END IF;

	EXECUTE format($q$
		WITH c AS (
			SELECT o.ts, o.old, x.datum_15m_count AS cnt
			FROM unnest(%1$L::timestamptz[], %2$L::smallint[]) o(ts, old)
			CROSS JOIN LATERAL solardatm.calc_audit_datm_hourly(%3$L::uuid, o.ts
				, (o.ts AT TIME ZONE %4$L + INTERVAL '1 day') AT TIME ZONE %4$L) x
		)
		, u AS (
			UPDATE solardatm.aud_datm_daily a
			SET datum_15m_count = c.cnt
			FROM c
			WHERE a.stream_id = %3$L::uuid
				AND a.ts_start >= %5$L::timestamptz
				AND a.ts_start <= %6$L::timestamptz
				AND a.ts_start = c.ts
				AND a.datum_15m_count <> c.cnt
			RETURNING a.ts_start, c.cnt - c.old AS diff
		)
		, q AS (
			INSERT INTO solardatm.aud_stale_datm (stream_id, ts_start, aud_kind)
			SELECT DISTINCT %3$L::uuid, date_trunc('month', u.ts_start AT TIME ZONE %4$L) AT TIME ZONE %4$L, 'M'
			FROM u
			ON CONFLICT DO NOTHING
			RETURNING 1
		)
		SELECT (SELECT count(*) FROM u)::INTEGER
			, (SELECT COALESCE(sum(u.diff), 0) FROM u)::BIGINT
			, (SELECT count(*) FROM q)::INTEGER
		$q$, locked, olds, p_sid, tz, locked[1], locked[cardinality(locked)]) INTO r.changed, r.added, r.months;
	RETURN r;
END
$$;

/*
 * The pass: units, one transaction each, stream by stream in stream_id order, until p_units are
 * done or p_seconds have passed, then return with p_status:
 *   ok        more to do: call again (after a pause)
 *   hold: ..  held back by the monthly audit queue or replication (hold_reason()): call again
 *             later
 *   retry: .. a unit met a lock wait, a deadlock or a serialization failure, and was rolled
 *             back: call again after a wait
 *   failed: ..  a unit met an error its stream's data can cause: the stream is marked failed and
 *             passed over, and the pass goes on (call again)
 *   error: .. a unit met another error: stop and look
 *   done      no stream left
 *   stop      net540_audit.control.stop is set
 * p_done is the units done.
 */
CREATE PROCEDURE net540_audit.work(
		p_days			INTEGER,
		p_units			INTEGER,
		p_seconds		NUMERIC,
		p_max_m			INTEGER,
		p_max_lag		BIGINT,
		p_replicas		INTEGER,
		INOUT p_done	INTEGER DEFAULT NULL,
		INOUT p_status	TEXT DEFAULT NULL
	) LANGUAGE plpgsql AS $$
DECLARE
	t_end		CONSTANT TIMESTAMP WITH TIME ZONE := clock_timestamp() + p_seconds * INTERVAL '1 second';
	t_unit		TIMESTAMP WITH TIME ZONE;
	reason		TEXT;
	s			net540_audit.stream;
	r			net540_audit.unit_result;
	outcome		TEXT;
	e_state		TEXT;
	e_msg		TEXT;
BEGIN
	p_done := 0;
	LOOP
		IF (SELECT c.stop FROM net540_audit.control c) THEN
			p_status := 'stop';
			RETURN;
		END IF;
		reason := net540_audit.hold_reason(p_max_m, p_max_lag, p_replicas);
		IF reason IS NOT NULL THEN
			p_status := 'hold: ' || reason;
			RETURN;
		END IF;

		SELECT x.* INTO s FROM net540_audit.stream x
		WHERE x.done IS NULL AND x.failed IS NULL
		ORDER BY x.stream_id
		LIMIT 1
		FOR UPDATE SKIP LOCKED;
		IF s.stream_id IS NULL THEN
			p_status := 'done';
			RETURN;
		END IF;

		t_unit := clock_timestamp();
		outcome := 'ok';
		BEGIN
			r := net540_audit.do_unit(s.stream_id, s.pos, p_days);
		EXCEPTION WHEN OTHERS THEN
			GET STACKED DIAGNOSTICS e_state = RETURNED_SQLSTATE, e_msg = MESSAGE_TEXT;
			outcome := net540_audit.error_kind(e_state);
			IF outcome = 'cancel' THEN
				RAISE;
			END IF;
		END;
		IF outcome = 'data' THEN
			-- the block's subtransaction rolled the unit back
			UPDATE net540_audit.stream
			SET failed = now(), failure = e_state || ' ' || net540_audit.one_line(e_msg)
			WHERE stream_id = s.stream_id;
			COMMIT;
			p_status := 'failed: stream ' || s.stream_id || ' at ' || s.pos || ': '
				|| e_state || ' ' || net540_audit.one_line(e_msg);
			RETURN;
		ELSIF outcome <> 'ok' THEN
			ROLLBACK;
			p_status := CASE WHEN outcome = 'transient' THEN 'retry: ' ELSE 'error: ' END
				|| e_state || ' ' || net540_audit.one_line(e_msg) || ' (stream ' || s.stream_id || ')';
			RETURN;
		END IF;

		UPDATE net540_audit.stream SET
			pos = r.pos_to
			, done = CASE WHEN r.done THEN now() END
			, units = units + 1
			, days = days + r.days
			, counted = counted + r.counted
			, changed = changed + r.changed
			, added = added + r.added
			, months = months + r.months
		WHERE stream_id = s.stream_id;
		INSERT INTO net540_audit.unit_log (stream_id, pos_from, pos_to, days, counted, changed, added, months, ms)
		VALUES (s.stream_id, s.pos, r.pos_to, r.days, r.counted, r.changed, r.added, r.months
			, round(EXTRACT(EPOCH FROM clock_timestamp() - t_unit)::NUMERIC * 1000, 1));
		COMMIT;
		p_done := p_done + 1;
		IF p_done >= p_units OR clock_timestamp() >= t_end THEN
			p_status := 'ok';
			RETURN;
		END IF;
	END LOOP;
END
$$;

/*
 * The check, which writes nothing: for each stream given, its daily audit rows whose
 * datum_15m_count differs from what the hourly audit pass would give them now, and its monthly
 * audit rows whose datum_15m_count differs from what the monthly audit pass would give them now
 * (a month queued and not yet recomputed counts as differing). Days with no hourly row and
 * months with no daily row are left out, as those passes leave them. One row per stream:
 *   days, counted       daily rows, and of them those of a day with hourly rows
 *   differ              of those, rows whose count differs
 *   stored, computed    the sums of the counted rows' stored and computed counts
 *   first_differ, last_differ   the first and last day that differs
 *   months, months_differ       monthly rows, and of them those whose count differs
 */
CREATE FUNCTION net540_audit.check_streams(p_ids UUID[])
	RETURNS TABLE (
		stream_id		UUID,
		time_zone		TEXT,
		days			BIGINT,
		counted			BIGINT,
		differ			BIGINT,
		stored			BIGINT,
		computed		BIGINT,
		first_differ	TIMESTAMP WITH TIME ZONE,
		last_differ		TIMESTAMP WITH TIME ZONE,
		months			BIGINT,
		months_differ	BIGINT
	) LANGUAGE plpgsql STABLE AS $$
DECLARE
	sid			UUID;
	tz			TEXT;
BEGIN
	FOREACH sid IN ARRAY p_ids LOOP
		tz := net540_audit.stream_zone(sid);
		RETURN QUERY EXECUTE format($q$
			WITH d AS (
				SELECT a.ts_start, a.datum_15m_count AS stored, x.datum_15m_count AS computed
				FROM solardatm.aud_datm_daily a
				LEFT OUTER JOIN LATERAL solardatm.calc_audit_datm_hourly(%1$L::uuid, a.ts_start
					, (a.ts_start AT TIME ZONE %2$L + INTERVAL '1 day') AT TIME ZONE %2$L) x ON TRUE
				WHERE a.stream_id = %1$L::uuid
			)
			, m AS (
				SELECT m.datum_15m_count AS stored, x.datum_15m_count AS computed
				FROM solardatm.aud_datm_monthly m
				LEFT OUTER JOIN LATERAL solardatm.calc_audit_datm_monthly(%1$L::uuid, m.ts_start
					, (m.ts_start AT TIME ZONE %2$L + INTERVAL '1 month') AT TIME ZONE %2$L) x ON TRUE
				WHERE m.stream_id = %1$L::uuid
			)
			SELECT %1$L::uuid, %2$L::text
				, count(*)
				, count(d.computed)
				, count(*) FILTER (WHERE d.computed <> d.stored)
				, COALESCE(sum(d.stored) FILTER (WHERE d.computed IS NOT NULL), 0)::BIGINT
				, COALESCE(sum(d.computed), 0)::BIGINT
				, min(d.ts_start) FILTER (WHERE d.computed <> d.stored)
				, max(d.ts_start) FILTER (WHERE d.computed <> d.stored)
				, (SELECT count(*) FROM m)
				, (SELECT count(*) FROM m WHERE m.computed <> m.stored)
			FROM d
			$q$, sid, tz);
	END LOOP;
END
$$;

-- ---------------------------------------------------------------------------------------------
-- The streams to do
-- ---------------------------------------------------------------------------------------------

INSERT INTO net540_audit.stream (stream_id)
SELECT s FROM net540_audit.audited_streams() s;

ANALYZE net540_audit.stream;
