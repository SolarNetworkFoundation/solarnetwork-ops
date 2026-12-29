/* Production-only DDL for NET-558. Run the migration FIRST, from the central repo, then this
 * script:
 *
 *     cd solarnetwork-central/solarnet-db-setup/postgres
 *     psql -1 -d solarnetwork -f migrations/migrate-20261230.sql
 *
 *     cd solarnetwork-ops/dba/postgres/updates/timescaledb
 *     psql -1 -d solarnetwork -f NET-558-production.sql
 *
 * The migration drops and creates the solarbill.bill_account_info view, so it loses its grants.
 * The grants here match the ones every other solarbill view has in a freshly built database. They
 * are given explicitly because the solarbill default privileges only apply to objects created by
 * the role that registered them.
 *
 * To see if the view has other grants or another owner now, run this BEFORE the migration:
 *
 *     SELECT relowner::regrole, relacl FROM pg_class
 *     WHERE oid = 'solarbill.bill_account_info'::regclass;
 *
 * No app reads the view, so nothing fails between the two scripts.
 *
 * SolarUser and SolarJobs read the solarbill.bill_account table, however. Each of their open
 * connections that has prepared a query with the changed column fails once in a transaction, with
 * "cached plan must not change result type". Restart (or deploy) both apps after the migration.
 */

GRANT ALL ON TABLE solarbill.bill_account_info TO solarjobs;
GRANT SELECT ON TABLE solarbill.bill_account_info TO solaruser;
