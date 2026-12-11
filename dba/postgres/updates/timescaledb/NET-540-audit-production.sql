/* Production-only DDL for NET-540 step 2 (audit, billing and expire of the 15 minute rows): grant
 * the four functions whose return type the migration changes as a freshly built database grants
 * them.
 *
 * RUN ORDER. Run it as solarnet, the user that runs migrations and owns the objects, in the same
 * transaction as the migration, before deploying the apps of step 2 and before running
 * support/net540/net540-audit-history.sh:
 *
 *     cd solarnetwork-central/solarnet-db-setup/postgres
 *     PGOPTIONS='-c lock_timeout=10s' psql -1 -v ON_ERROR_STOP=1 -U solarnet -d solarnetwork \
 *         -f migrations/migrate-20261211.sql \
 *         -f <ops>/dba/postgres/updates/timescaledb/NET-540-audit-production.sql
 *
 * where <ops> is the solarnetwork-ops checkout.
 *
 * The migration adds a column to solardatm.aud_datm_daily, aud_datm_monthly and
 * aud_acc_datm_daily, which locks each hypertable and its chunks until the transaction ends. The
 * lock timeout makes the whole transaction give up, changing nothing, rather than queue every
 * reader of those tables behind a long query that holds one of them: run it again later.
 *
 * The migration drops and creates these four functions, so their grants are gone and each has
 * only the built-in default, EXECUTE to PUBLIC:
 *
 *   solardatm.calc_audit_datm_hourly()
 *   solardatm.calc_audit_datm_monthly()
 *   solardatm.calc_audit_datm_acc()
 *       Called by solardatm.process_one_aud_stale_datm(), as the role that runs the audit
 *       (SolarJobs). The PUBLIC default carries those calls until this script runs, which grants
 *       solar before it revokes PUBLIC, so none is refused in between; in one transaction with
 *       the migration there is no in between.
 *
 *   solaruser.preview_expire_datum_for_policy()
 *       Called by SolarUser's expire preview, and granted as the other solaruser functions are.
 *
 * The other functions the migration replaces keep their signatures, so their owners and ACLs stay
 * as they are: solardatm.process_one_aud_stale_datm(), solardatm.delete_datm(UUID, TIMESTAMP,
 * TIMESTAMP, TEXT), solarbill.billing_usage() and solaruser.expire_datum_for_policy(). They must
 * be owned by solarnet for the migration to replace them.
 *
 * The rollback (NET-540-audit-datm-15m-rollback.sql) drops and creates the same four functions
 * with the same signatures, so run this script after it too, in the same way.
 *
 * The grants below are what a fresh build gives. BEFORE running this, check them against
 * production, and add a GRANT below for any other role listed there: once PUBLIC is revoked, that
 * role's calls would fail. Check the owners too.
 *
 *   SELECT p.oid::regprocedure, p.proowner::regrole, p.proacl
 *   FROM pg_proc p
 *   WHERE (p.pronamespace = 'solardatm'::regnamespace AND p.proname IN ('calc_audit_datm_hourly',
 *           'calc_audit_datm_monthly', 'calc_audit_datm_acc', 'process_one_aud_stale_datm',
 *           'delete_datm'))
 *       OR (p.pronamespace = 'solarbill'::regnamespace AND p.proname = 'billing_usage')
 *       OR (p.pronamespace = 'solaruser'::regnamespace AND p.proname IN (
 *           'preview_expire_datum_for_policy', 'expire_datum_for_policy'))
 *   ORDER BY 1;
 *
 * A fresh build gives solarnet as the owner of all eight, and these ACLs:
 *
 *   calc_audit_datm_* and process_one_aud_stale_datm   {solarnet=X/solarnet,solar=X/solarnet}
 *   delete_datm (both)                                {solarnet=X/solarnet,solar=X/solarnet}
 *   billing_usage, preview_expire_datum_for_policy,
 *   expire_datum_for_policy                           {solarnet=X/solarnet,solarjobs=X/solarnet,solaruser=X/solarnet}
 */

GRANT EXECUTE ON FUNCTION solardatm.calc_audit_datm_hourly(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE) TO solar;
REVOKE ALL ON FUNCTION solardatm.calc_audit_datm_hourly(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION solardatm.calc_audit_datm_monthly(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE) TO solar;
REVOKE ALL ON FUNCTION solardatm.calc_audit_datm_monthly(UUID,
	TIMESTAMP WITH TIME ZONE, TIMESTAMP WITH TIME ZONE) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION solardatm.calc_audit_datm_acc(UUID) TO solar;
REVOKE ALL ON FUNCTION solardatm.calc_audit_datm_acc(UUID) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION solaruser.preview_expire_datum_for_policy(BIGINT, JSONB, INTERVAL)
	TO solarjobs, solaruser;
REVOKE ALL ON FUNCTION solaruser.preview_expire_datum_for_policy(BIGINT, JSONB, INTERVAL)
	FROM PUBLIC;
