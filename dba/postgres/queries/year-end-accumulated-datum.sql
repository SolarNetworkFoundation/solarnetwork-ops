-- total datum stored on last day of calendar year (UTC), stream by stream through the primary key
-- of solardatm.aud_acc_datm_daily, as each stream has one row a day
SELECT
	  SUM(d.datum_count) AS datum_count
	, SUM(d.datum_15m_count) AS datum_15m_count
	, SUM(d.datum_hourly_count) AS datum_hourly_count
	, SUM(d.datum_daily_count) AS datum_daily_count
	, SUM(d.datum_monthly_count) AS datum_monthly_count
	, SUM(d.datum_total_count) AS datum_total_count
FROM (
	SELECT stream_id FROM solardatm.da_datm_meta
	UNION ALL
	SELECT stream_id FROM solardatm.da_loc_datm_meta
) s
INNER JOIN LATERAL (
	SELECT
		  SUM(a.datum_count) AS datum_count
		, SUM(a.datum_15m_count) AS datum_15m_count
		, SUM(a.datum_hourly_count) AS datum_hourly_count
		, SUM(a.datum_daily_count) AS datum_daily_count
		, SUM(a.datum_monthly_count) AS datum_monthly_count
		, SUM(a.datum_count + a.datum_15m_count + a.datum_daily_count + a.datum_hourly_count
			+ a.datum_monthly_count) AS datum_total_count
	FROM solardatm.aud_acc_datm_daily a
	WHERE a.stream_id = s.stream_id
		AND a.ts_start >= '2022-12-31 00:00Z'::TIMESTAMPTZ
		AND a.ts_start < '2023-01-01 00:00Z'::TIMESTAMPTZ
) d ON TRUE
