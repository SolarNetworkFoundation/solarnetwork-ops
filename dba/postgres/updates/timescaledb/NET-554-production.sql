/* Production-only DDL for NET-554. Run the migration FIRST, from the central repo, then this
 * script:
 *
 *     cd solarnetwork-central/solarnet-db-setup/postgres
 *     psql -1 -d solarnetwork -f migrations/migrate-20261224.sql
 *
 *     cd solarnetwork-ops/dba/postgres/updates/timescaledb
 *     psql -1 -d solarnetwork -f NET-554-production.sql
 *
 * The grants match the ones the same kind of solardatm object has in a freshly built database.
 * They are given explicitly because the solardatm default privileges only apply to objects
 * created by the role that registered them.
 *
 * Aliases can be saved between the two scripts: Postgres checks EXECUTE on a trigger function only
 * when the trigger is created. The function reads solardatm.da_datm_meta as the role that saves the
 * alias, as solardatm.da_datm_alias_validate_stream_id() does already.
 */

REVOKE ALL ON FUNCTION solardatm.da_datm_alias_validate_node_source() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION solardatm.da_datm_alias_validate_node_source() TO solar;
