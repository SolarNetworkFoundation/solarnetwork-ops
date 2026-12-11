/*
 * NET-540 step 2: how many 15 minute rows the first datum expire run after step 2's migration
 * will delete (plan section 8, part 6). Read-only: run it with psql on the primary or a replica,
 * before the migration, as any user that can read the tables below:
 *
 *   psql -X -d solarnetwork -f net540-expire-15m-left.sql
 *
 * Before step 2, solaruser.expire_datum_for_policy() deletes raw datum, and for a policy with an
 * aggregationKey of h, d or M the hourly, daily and monthly rows up to that level, but never a
 * 15 minute row. Step 2's migration replaces it with one that also deletes the 15 minute rows of
 * those policies (each level deletes itself and every level below it, D3). So the first expire
 * run after the migration (the SolarJobs user-datum-expire job, daily at 03:25) deletes, for each
 * such policy, every 15 minute row older than its cutoff that has been left behind since step 1:
 * rows the live rollup or the 15 minute backfill made while the raw datum of their hour still
 * existed, and that have aged past the cutoff since. Each later run deletes about one day of
 * them, as it does for every other level.
 *
 * Each policy is one statement, with the 1800 s timeout of the MyBatis mapper. A statement that
 * times out rolls the policy's whole run back, raw datum included, and the next run meets the
 * same rows and a day more, so a policy whose backlog cannot be deleted in time fails every day.
 * This counts that backlog, policy by policy, as the migrated function would select it now:
 * the same nodes (the user's, limited by nodeIds), sources (sourceIds as Ant patterns), time zone
 * (the node's location, else UTC) and cutoff (the start of today in that zone, less expire_days).
 * Rows that age past the cutoff between now and the first run add about one day of rows a day.
 *
 * For scale, raw_next_run is what each run deletes from da_datm anyway: the raw datum in the day
 * that the next run's cutoff moves past (from today's cutoff to one day later).
 *
 * Every read of a hypertable goes stream by stream through its primary key; the cutoff comes
 * from the stream's row, so TimescaleDB excludes the newer chunks as each stream is read.
 *
 * Prints, for the 20 policies with the most 15 minute rows to delete, then for all of them:
 *   policy, agg, days      the policy's id, aggregationKey and expire_days
 *   streams                its streams (node streams matching its nodes and sources)
 *   streams_15m            of them, streams with 15 minute rows older than the cutoff
 *   rows_15m               15 minute rows older than the cutoff: what the first run deletes
 *   oldest_15m_days        age in days of the oldest of them
 *   raw_next_run           raw datum the next run deletes anyway, for scale
 * The last row adds up every enabled policy with h, d or M (and 15m, once step 2's apps offer
 * it) that has a stream; its rows_15m is what the first run deletes in all, and the first policy
 * row's is the most one statement deletes. A stream in two policies is counted in each, although
 * the first to run leaves the second none of its rows.
 *
 * Then, from pg_stat_statements, if installed (run it on the primary for this part: a replica
 * keeps its own), what the expire runs have taken so far: the whole run of one policy (the
 * statement the 1800 s timeout applies to) and the deleting statements of a run, by longest
 * run. max_ms of the first against 1800000 is the headroom the 15 minute rows come out of.
 *
 * It reads every 15 minute row of those streams older than their cutoff, and one day of their
 * raw datum, and takes about as long as the first run's 15 minute delete would take to find its
 * rows. On a replica a long statement can be cancelled by a conflict with recovery: if so, run
 * it again, or on the primary.
 */

\set ON_ERROR_STOP on
\pset footer off

BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '60min';
SET LOCAL jit = off;
SET LOCAL max_parallel_workers_per_gather = 0;

\echo
\echo 'The 20 policies with the most 15 minute rows the first expire run after the migration deletes, then all:'
WITH p AS (
	SELECT c.id, c.user_id, c.expire_days, c.filter AS jpolicy, c.filter->>'aggregationKey' AS agg_key
	FROM solaruser.user_expire_data_conf c
	WHERE c.enabled
		AND c.filter->>'aggregationKey' IN ('15m', 'h', 'd', 'M')
)
, s AS (
	SELECT p.id, p.agg_key, p.expire_days, m.stream_id
		, (date_trunc('day', CURRENT_TIMESTAMP AT TIME ZONE COALESCE(l.time_zone, 'UTC'))
			- make_interval(days => p.expire_days)) AT TIME ZONE COALESCE(l.time_zone, 'UTC') AS cutoff
	FROM p
	INNER JOIN solaruser.user_node un ON un.user_id = p.user_id
		AND (p.jpolicy->'nodeIds' IS NULL OR p.jpolicy->'nodeIds' @> un.node_id::text::jsonb)
	INNER JOIN solardatm.da_datm_meta m ON m.node_id = un.node_id
	INNER JOIN solarnet.sn_node n ON n.node_id = m.node_id
	INNER JOIN solarnet.sn_loc l ON l.id = n.loc_id
	WHERE p.jpolicy->'sourceIds' IS NULL
		OR m.source_id ~ ANY(ARRAY(
			SELECT solarcommon.ant_pattern_to_regexp(jsonb_array_elements_text(p.jpolicy->'sourceIds'))))
)
, pp AS (
	SELECT s.id, s.agg_key, s.expire_days
		, count(*) AS streams
		, count(*) FILTER (WHERE f.n > 0) AS streams_15m
		, sum(f.n) AS rows_15m
		, round(EXTRACT(EPOCH FROM CURRENT_TIMESTAMP - min(f.oldest)) / 86400) AS oldest_15m_days
		, sum(r.n) AS raw_next_run
	FROM s
	CROSS JOIN LATERAL (
		SELECT count(*) AS n, min(x.ts_start) AS oldest
		FROM solardatm.agg_datm_15m x
		WHERE x.stream_id = s.stream_id
			AND x.ts_start < s.cutoff
	) f
	CROSS JOIN LATERAL (
		SELECT count(*) AS n
		FROM solardatm.da_datm d
		WHERE d.stream_id = s.stream_id
			AND d.ts >= s.cutoff
			AND d.ts < s.cutoff + INTERVAL '1 day'
	) r
	GROUP BY s.id, s.agg_key, s.expire_days
)
SELECT policy, agg, days, streams, streams_15m, rows_15m, oldest_15m_days, raw_next_run
FROM (
	SELECT 1 AS k, row_number() OVER (ORDER BY pp.rows_15m DESC, pp.id) AS rn
		, pp.id::TEXT AS policy, pp.agg_key AS agg, pp.expire_days AS days, pp.streams
		, pp.streams_15m, pp.rows_15m, pp.oldest_15m_days, pp.raw_next_run
	FROM pp
	UNION ALL
	SELECT 2, NULL, 'all ' || count(*) || ' (' || count(*) FILTER (WHERE pp.rows_15m > 0) || ' with rows)'
		, NULL, NULL, COALESCE(sum(pp.streams), 0), COALESCE(sum(pp.streams_15m), 0)
		, COALESCE(sum(pp.rows_15m), 0), max(pp.oldest_15m_days), COALESCE(sum(pp.raw_next_run), 0)
	FROM pp
) x
WHERE x.k = 2 OR x.rn <= 20
ORDER BY x.k, x.rn;

\echo
\echo 'Expire runs so far on this server (pg_stat_statements): one policy a call, then the statements of a run'
SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'pg_stat_statements') AS have_pss \gset
\if :have_pss
SELECT COALESCE('delete from ' || substring(query FROM 'DELETE FROM solardatm\.(\w+)'), 'one policy, whole run')
		AS statement
	, calls, round(mean_exec_time) AS mean_ms, round(max_exec_time) AS max_ms
	, round(rows::NUMERIC / NULLIF(calls, 0)) AS rows_a_call
FROM pg_stat_statements
WHERE (query LIKE '%expire_datum_for_policy(%'
		OR (query LIKE '%audit AS (%' AND query LIKE '%DELETE FROM solardatm.%USING s%'))
	AND query NOT LIKE '%preview_expire_datum_for_policy%'
	AND query NOT ILIKE '%CREATE OR REPLACE FUNCTION%'
ORDER BY max_exec_time DESC
LIMIT 12;
\else
\echo 'pg_stat_statements is not installed here'
\endif

ROLLBACK;
