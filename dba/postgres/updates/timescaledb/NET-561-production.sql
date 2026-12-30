/* Production-only DDL for NET-561. Run the migration FIRST, from the central repo, then this
 * script:
 *
 *     cd solarnetwork-central/solarnet-db-setup/postgres
 *     psql -1 -d solarnetwork -f migrations/migrate-20261230_C.sql
 *
 *     cd solarnetwork-ops/dba/postgres/updates/timescaledb
 *     psql -1 -d solarnetwork -f NET-561-production.sql
 *
 * SolarDIN checks the security policy of the token that a datum input endpoint was last saved
 * with, each time data is posted to it. The grant here matches the one in a freshly built
 * database (see tsdb-init-permissions-solardin.sql). It does not include the token secrets.
 *
 * Run both scripts BEFORE deploying SolarDIN and SolarUser. The running versions of the apps are
 * not affected by them. Without this grant, the new SolarDIN fails all posts to the endpoints
 * that were saved with a token.
 */

GRANT SELECT(auth_token, user_id, status, token_type, jpolicy) ON solaruser.user_auth_token TO solardin;
