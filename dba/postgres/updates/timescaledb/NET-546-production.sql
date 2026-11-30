/* Production-only DDL for NET-546: grant the new slot function as a freshly built database grants
 * solardatm.rollup_datm_for_time_span_slots(), EXECUTE to solar only.
 *
 * RUN ORDER. Run both as solarnet, the user that runs migrations and owns the solardatm objects,
 * before deploying the SolarQuery that calls solardatm.rollup_datm_for_time_span_slots_stream():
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
 * The migration creates the function as solarnet, which no schema default privilege covers, so
 * until this runs it has only the built-in default: EXECUTE to PUBLIC. Nothing calls it before the
 * new SolarQuery is deployed. The migration's other change, to
 * solardatm.rollup_datm_for_time_span_slots(), keeps that function's signature, so its ACLs stay
 * as they are.
 *
 * The grant below is what a fresh build gives. Check it against production's ACL of the function
 * SolarQuery calls today, and grant any other role listed there too:
 *
 *   SELECT p.oid::regprocedure, p.proacl FROM pg_proc p
 *   WHERE p.pronamespace = 'solardatm'::regnamespace
 *     AND p.proname LIKE 'rollup_datm_for_time_span_slots%';
 */

REVOKE ALL ON FUNCTION solardatm.rollup_datm_for_time_span_slots_stream(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE, INTEGER, INTERVAL) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION solardatm.rollup_datm_for_time_span_slots_stream(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE, INTEGER, INTERVAL) TO solar;
