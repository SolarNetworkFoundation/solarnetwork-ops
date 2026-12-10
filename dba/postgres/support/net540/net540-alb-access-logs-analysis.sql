-- NET-540: SolarQuery query styles from the production ALB access logs (2026-12-10).
--
-- Builds a small local DuckDB of SolarQuery requests: one row a request for the sub-hour
-- aggregations (FiveMinute to ThirtyMinute) and for any request naming a sort, and counts by
-- day, path and aggregation for everything else. It holds node and source IDs, client
-- addresses and user agents in its q, client_ip and ua columns: keep it local.
--
-- Run from the load-balancer folder (DuckDB 2.0.1 here; a month of files takes about 30 s):
--   duckdb /some/local/sq.duckdb -c "SET memory_limit = '1200MB'" -c "SET threads = 4" \
--     -f this-file-part-1 -c "CREATE OR REPLACE TEMP VIEW src AS SELECT * FROM alb('2026/11/*/*.log.gz')" \
--     -f this-file-part-2
-- and for rows already in logs.db: ATTACH 'logs.db' AS l (READ_ONLY), then
--   CREATE OR REPLACE TEMP VIEW src AS SELECT * FROM l.logs
-- Part 3 (the parse view) and part 4 (the profile) then read sq.

-- ===== part 1: the log reader =====
CREATE OR REPLACE TEMP MACRO alb(pattern) AS TABLE
SELECT * FROM read_csv(pattern, delim = ' ', quote = '"', escape = '"', header = false,
	auto_detect = false, null_padding = true, strict_mode = false,
	columns = {
		'type': 'VARCHAR', 'time': 'TIMESTAMP', 'elb': 'VARCHAR', 'client_port': 'VARCHAR',
		'target_port': 'VARCHAR', 'request_processing_time': 'FLOAT', 'target_processing_time': 'FLOAT',
		'response_processing_time': 'FLOAT', 'elb_status_code': 'VARCHAR', 'target_status_code': 'VARCHAR',
		'received_bytes': 'BIGINT', 'sent_bytes': 'BIGINT', 'request': 'VARCHAR', 'user_agent': 'VARCHAR',
		'ssl_cipher': 'VARCHAR', 'ssl_protocol': 'VARCHAR', 'target_group_arn': 'VARCHAR', 'trace_id': 'VARCHAR',
		'domain_name': 'VARCHAR', 'chosen_cert_arn': 'VARCHAR', 'matched_rule_priority': 'VARCHAR',
		'request_creation_time': 'TIMESTAMP', 'actions_executed': 'VARCHAR', 'redirect_url': 'VARCHAR',
		'error_reason': 'VARCHAR', 'target_port_list': 'VARCHAR', 'target_status_code_list': 'VARCHAR',
		'classification': 'VARCHAR', 'classification_reason': 'VARCHAR', 'column29': 'VARCHAR',
		'column30': 'VARCHAR', 'column31': 'VARCHAR', 'column32': 'VARCHAR', 'x33': 'VARCHAR',
		'x34': 'VARCHAR', 'x35': 'VARCHAR'
	});

-- ===== part 2: the extraction (reads the view src) =====
-- reads the view src (ALB log columns); one row a request for the sub-hour aggregations and for
-- any request naming a sort, otherwise counts a day, path and aggregation
CREATE TABLE IF NOT EXISTS sq (day DATE, path VARCHAR, agg VARCHAR, time TIMESTAMP, q VARCHAR,
	elb_status VARCHAR, target_status VARCHAR, tpt FLOAT, sent_bytes BIGINT, ua VARCHAR,
	client_ip VARCHAR, n BIGINT, n_err BIGINT, n_sorted BIGINT, sum_tpt DOUBLE);
INSERT INTO sq
WITH r AS (
	SELECT time, client_port, target_processing_time AS tpt, elb_status_code, target_status_code
		, sent_bytes, user_agent
		, regexp_extract(request, 'https://(?:data|query)\.solarnetwork\.net:443(?:/1m|/10m)?([^? ]+)', 1) AS url
		, coalesce(try(url_decode(regexp_extract(request, '[?]([^ ]+)', 1))), regexp_extract(request, '[?]([^ ]+)', 1)) AS q
	FROM src
	WHERE target_port LIKE '%:9082' OR target_port LIKE '%:8080'
)
, p AS (
	SELECT *
		, replace(regexp_replace(url, '/[0-9]+(/|$)', '/{n}\1', 'g'), '/solarquery/api/v1/', '') AS path
		, regexp_extract(q, '(?:^|&)aggregation=([^&]*)', 1) AS agg
		, q ILIKE '%sort%' AS sorted
	FROM r
)
, d AS (
	SELECT *, (agg IN ('FiveMinute', 'TenMinute', 'FifteenMinute', 'ThirtyMinute') OR sorted) AS detail
	FROM p
)
SELECT time::DATE AS day, path, agg
	, CASE WHEN detail THEN time END AS time
	, CASE WHEN detail THEN q END AS q
	, CASE WHEN detail THEN elb_status_code END AS elb_status
	, CASE WHEN detail THEN target_status_code END AS target_status
	, CASE WHEN detail THEN tpt END AS tpt
	, CASE WHEN detail THEN sent_bytes END AS sent_bytes
	, CASE WHEN detail THEN user_agent END AS ua
	, CASE WHEN detail THEN regexp_extract(client_port, '^(.+):[0-9]+$', 1) END AS client_ip
	, count(*) AS n
	, count(*) FILTER (WHERE elb_status_code >= '400') AS n_err
	, count(*) FILTER (WHERE sorted) AS n_sorted
	, sum(tpt) FILTER (WHERE tpt >= 0) AS sum_tpt
FROM d
GROUP BY ALL;

-- ===== part 3: parsed sub-hour and sorted requests =====
CREATE OR REPLACE TEMP MACRO ts(v) AS try_cast(regexp_replace(replace(v, 'T', ' '), 'Z$', '') AS TIMESTAMP);
CREATE OR REPLACE TEMP MACRO nitems(l) AS coalesce(list_sum(list_transform(l, lambda x: len(string_split(x, ',')))), 0);
CREATE OR REPLACE TEMP VIEW f AS
SELECT strftime(day, '%Y-%m') AS m, path, agg, time, q, elb_status, target_status, tpt, sent_bytes, ua, client_ip
	, try_cast(regexp_extract(q, '(?:^|&)max=([0-9]+)', 1) AS BIGINT) AS max
	, coalesce(try_cast(regexp_extract(q, '(?:^|&)offset=([0-9]+)', 1) AS BIGINT), 0) AS off
	, regexp_extract(q, '(?:^|&)localStartDate=', 0) <> '' AS local_dates
	, coalesce(date_diff('minute', ts(regexp_extract(q, '(?:^|&)startDate=([^&]*)', 1)), ts(regexp_extract(q, '(?:^|&)endDate=([^&]*)', 1)))
		, date_diff('minute', ts(regexp_extract(q, '(?:^|&)localStartDate=([^&]*)', 1)), ts(regexp_extract(q, '(?:^|&)localEndDate=([^&]*)', 1)))) / 60.0 AS range_h
	, nitems(regexp_extract_all(q, '(?:^|&)(?:nodeIds?|locationIds?)=([^&]*)', 1)) AS n_obj
	, nitems(regexp_extract_all(q, '(?:^|&)sourceIds?=([^&]*)', 1)) AS n_src
	, q ~ '(?:^|&)sourceIds?=[^&]*[*?]' AS src_pattern
	, q ~ '(?:^|&)combiningType=' AS combining
	, q ~ '(?:^|&)withoutTotalResultsCount=true' AS no_total
	, q ILIKE '%sort%' AS sorted
	, q ~ '(?:^|&)mostRecent=true' AS most_recent
FROM sq WHERE time IS NOT NULL AND day >= '2026-04-01';

-- ===== part 4: profile by month, endpoint and aggregation =====
SELECT m, replace(path, 'datum/', '') AS ep, agg, count(*) AS n
	, count(DISTINCT client_ip) AS ips
	, round(100.0 * count(*) FILTER (WHERE max IS NOT NULL) / count(*)) AS pct_max
	, median(max) AS med_max
	, round(100.0 * count(*) FILTER (WHERE off > 0) / count(*), 1) AS pct_off
	, max(off) AS max_off
	, round(100.0 * count(*) FILTER (WHERE local_dates) / count(*)) AS pct_local
	, round(median(range_h), 1) AS med_h
	, round(quantile_cont(range_h, 0.9), 1) AS p90_h
	, round(100.0 * count(*) FILTER (WHERE range_h > 168) / count(*), 1) AS pct_gt7d
	, median(n_obj) AS med_obj, max(n_obj) AS max_obj
	, median(n_src) AS med_src, max(n_src) AS max_src
	, round(100.0 * count(*) FILTER (WHERE src_pattern) / count(*)) AS pct_pat
	, round(100.0 * count(*) FILTER (WHERE combining) / count(*)) AS pct_comb
	, round(100.0 * count(*) FILTER (WHERE sorted) / count(*), 1) AS pct_sort
	, round(100.0 * count(*) FILTER (WHERE elb_status >= '400') / count(*), 1) AS pct_err
	, round(median(tpt) * 1000) AS med_ms, round(quantile_cont(tpt, 0.9) * 1000) AS p90_ms
	, round(quantile_cont(tpt, 0.99) * 1000) AS p99_ms
	, min(CASE agg WHEN 'FiveMinute' THEN 1 WHEN 'TenMinute' THEN 2 WHEN 'FifteenMinute' THEN 3 ELSE 4 END) AS lvl
FROM f WHERE agg IN ('FiveMinute', 'TenMinute', 'FifteenMinute', 'ThirtyMinute')
GROUP BY 1, 2, 3 HAVING count(*) >= 20 ORDER BY 2, lvl, 1;

-- ===== part 5: ranges, shapes, status codes, clients =====
CREATE OR REPLACE TEMP MACRO shape(n_obj, n_src, pat) AS CASE
	WHEN n_obj > 1 THEN 'many' WHEN n_obj = 1 AND n_src = 1 AND NOT pat THEN 'one' WHEN n_obj = 1 THEN 'node' ELSE '?' END;
SELECT '== ranges and paging (15m, 30m)';
SELECT m, replace(path, 'datum/', '') AS ep, agg
	, CASE WHEN range_h IS NULL THEN '0 none' WHEN range_h <= 1 THEN '1 <=1h' WHEN range_h <= 24 THEN '2 <=1d'
		WHEN range_h <= 168 THEN '3 <=7d' WHEN range_h <= 768 THEN '4 <=32d' ELSE '5 >32d' END AS range
	, count(*) AS n, count(*) FILTER (WHERE off > 0) AS offset_gt0, count(*) FILTER (WHERE max IS NULL) AS no_max
	, count(DISTINCT client_ip) AS ips, round(max(range_h)) AS max_h
FROM f WHERE agg IN ('FifteenMinute', 'ThirtyMinute') AND m IN ('2026-04', '2026-11')
GROUP BY 1, 2, 3, 4 ORDER BY 2, 3, 1, 4;
SELECT '== shapes (15m, 30m), and local dates by shape';
SELECT m, replace(path, 'datum/', '') AS ep, agg, shape(n_obj, n_src, src_pattern) AS shape, count(*) AS n
	, count(*) FILTER (WHERE local_dates) AS local_dates, round(median(n_src), 1) AS med_src, max(n_src) AS max_src
	, round(median(tpt) * 1000) AS med_ms, round(quantile_cont(tpt, 0.9) * 1000) AS p90_ms
FROM f WHERE agg IN ('FifteenMinute', 'ThirtyMinute') AND m IN ('2026-04', '2026-11')
GROUP BY 1, 2, 3, 4 ORDER BY 2, 3, 1, 4;
SELECT '== status codes (15m, 30m)';
SELECT m, agg, elb_status, target_status, count(*) AS n
FROM f WHERE agg IN ('FifteenMinute', 'ThirtyMinute') AND m IN ('2026-04', '2026-11') AND elb_status <> '200'
GROUP BY ALL ORDER BY 1, 2, n DESC;
SELECT '== clients (15m, 30m): user agent family, and the share of the busiest addresses';
WITH c AS (
	SELECT m, agg, CASE
		WHEN ua ILIKE 'Mozilla%' THEN 'browser' WHEN ua ILIKE 'python%' THEN 'python'
		WHEN ua ILIKE 'Java%' OR ua ILIKE 'Apache-HttpClient%' OR ua ILIKE 'okhttp%' OR ua ILIKE 'ReactorNetty%' THEN 'jvm'
		WHEN ua ILIKE 'node%' OR ua ILIKE 'axios%' OR ua ILIKE 'undici%' THEN 'node'
		WHEN ua ILIKE 'Go-http%' THEN 'go' WHEN ua ILIKE 'curl%' THEN 'curl' WHEN ua = '-' OR ua IS NULL THEN 'none'
		ELSE 'other' END AS fam, client_ip
	FROM f WHERE agg IN ('FifteenMinute', 'ThirtyMinute') AND m IN ('2026-04', '2026-11')
)
SELECT m, agg, fam, count(*) AS n, count(DISTINCT client_ip) AS ips FROM c GROUP BY ALL ORDER BY 1, 2, n DESC;
WITH ip AS (
	SELECT m, agg, client_ip, count(*) AS n, row_number() OVER (PARTITION BY m, agg ORDER BY count(*) DESC) AS rk
	FROM f WHERE agg IN ('FifteenMinute', 'ThirtyMinute') AND m IN ('2026-04', '2026-11') GROUP BY 1, 2, 3
)
SELECT m, agg, sum(n) AS n, round(100.0 * sum(n) FILTER (WHERE rk = 1) / sum(n)) AS top1_pct
	, round(100.0 * sum(n) FILTER (WHERE rk <= 5) / sum(n)) AS top5_pct, count(*) AS ips
FROM ip GROUP BY 1, 2 ORDER BY 1, 2;
SELECT '== most recent, rollups and combining at 15m and 30m';
SELECT m, agg, count(*) FILTER (WHERE most_recent) AS most_recent, count(*) FILTER (WHERE q ILIKE '%rollupType%') AS rollup
	, count(*) FILTER (WHERE combining) AS combining, count(*) FILTER (WHERE sorted) AS sorted, count(*) AS n
FROM f WHERE agg IN ('FifteenMinute', 'ThirtyMinute') GROUP BY 1, 2 ORDER BY 2, 1;
