/* Production-only DDL for NET-546: grant the two new slot functions as a freshly built database
 * grants solardatm.rollup_datm_for_time_span_slots(), EXECUTE to solar only.
 *
 * RUN ORDER. Run both as solarnet, the user that runs migrations and owns the solardatm objects,
 * one straight after the other, before deploying the SolarQuery that calls
 * solardatm.rollup_datm_for_time_span_slots_stream():
 *
 *   1. The migration, from the central repo:
 *
 *          cd solarnetwork-central/solarnet-db-setup/postgres
 *          psql -1 -d solarnetwork -f migrations/migrate-20261130.sql
 *
 *   2. This script:
 *
 *          cd solarnetwork-ops/dba/postgres/updates/timescaledb
 *          psql -1 -d solarnetwork -f NET-546-production.sql
 *
 * The migration creates two functions as solarnet, which no schema default privilege covers, so
 * until this runs each has only the built-in default: EXECUTE to PUBLIC.
 *
 *   solardatm.rollup_datm_for_time_span_slots_impl()
 *       IN USE FROM THE MIGRATION ON. The function SolarQuery calls today,
 *       solardatm.rollup_datm_for_time_span_slots(), calls it from then on, as the role that runs
 *       the query. The PUBLIC default carries those queries until this script runs, and this
 *       script grants solar before it revokes PUBLIC, so none is refused in between. Should
 *       something else revoke PUBLIC first (revoke_all_public() in tsdb-init-permissions.sql
 *       does), every minute-level query fails with "permission denied for function
 *       rollup_datm_for_time_span_slots_impl" until this script has run.
 *
 *   solardatm.rollup_datm_for_time_span_slots_stream()
 *       Nothing calls it before the new SolarQuery is deployed. It calls the function above too.
 *
 * The migration's other change, to solardatm.rollup_datm_for_time_span_slots(), keeps that
 * function's signature, so its ACLs stay as they are.
 *
 * The grants below are what a fresh build gives. BEFORE running this, check them against
 * production's ACL of the function SolarQuery calls today, and add a GRANT below, on both
 * functions, for any other role listed there: once PUBLIC is revoked, such a role's minute-level
 * queries would fail.
 *
 *   SELECT p.oid::regprocedure, p.proacl FROM pg_proc p
 *   WHERE p.pronamespace = 'solardatm'::regnamespace
 *     AND p.proname LIKE 'rollup_datm_for_time_span_slots%';
 */

GRANT EXECUTE ON FUNCTION solardatm.rollup_datm_for_time_span_slots_impl(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE, INTEGER, INTERVAL, BOOLEAN) TO solar;
REVOKE ALL ON FUNCTION solardatm.rollup_datm_for_time_span_slots_impl(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE, INTEGER, INTERVAL, BOOLEAN) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION solardatm.rollup_datm_for_time_span_slots_stream(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE, INTEGER, INTERVAL) TO solar;
REVOKE ALL ON FUNCTION solardatm.rollup_datm_for_time_span_slots_stream(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE, INTEGER, INTERVAL) FROM PUBLIC;
