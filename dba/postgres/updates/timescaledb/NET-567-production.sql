/* Production-only DDL for NET-567: move the new indexes to the solarindex tablespace, and let
 * SolarUser delete the tokens of OSCP systems.
 *
 * Run the central migration first, from solarnetwork-central/solarnet-db-setup/postgres:
 *
 *     psql -1 -d solarnetwork -f migrations/migrate-20270101.sql
 *
 * then this script. The new columns need no grants, as those of their tables apply.
 *
 * SolarUser deletes the token of a system when its base URL is changed, and the token that the
 * system authenticates with when the system is deleted. The grants here match those in a freshly
 * built database (see tsdb-init-permissions-solaroscp.sql). They do not include reading the
 * tokens. Without them, the new SolarUser fails to save a changed URL, and to delete a system.
 */

ALTER INDEX solaroscp.oscp_cp_heartbeat_next_idx SET TABLESPACE solarindex;
ALTER INDEX solaroscp.oscp_co_heartbeat_next_idx SET TABLESPACE solarindex;
ALTER INDEX solaroscp.oscp_cg_cp_meas_next_idx SET TABLESPACE solarindex;
ALTER INDEX solaroscp.oscp_cg_co_meas_next_idx SET TABLESPACE solarindex;

GRANT SELECT(user_id, id), DELETE ON solaroscp.oscp_cp_token TO solaruser;
GRANT SELECT(user_id, id), DELETE ON solaroscp.oscp_co_token TO solaruser;
GRANT SELECT(user_id, id), DELETE ON solaroscp.oscp_fp_token TO solaruser;
