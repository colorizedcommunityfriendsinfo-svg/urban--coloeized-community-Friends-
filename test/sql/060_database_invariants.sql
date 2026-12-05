\set ON_ERROR_STOP on
-- PS-SG-006Y-G: missing run-ID guard; this is NOT the full GATE-08 suite.
\getenv GP_TEST_RUN_ID GP_TEST_RUN_ID
\if :{?GP_TEST_RUN_ID}
\else
  DO $guard$ BEGIN
    RAISE EXCEPTION 'FATAL: GP_TEST_RUN_ID is not available to GATE-08';
  END $guard$;
\endif

-- Fail closed on empty or malformed IDs. The shell gate must treat any
-- failed pgTAP assertion as a nonzero result.
SELECT plan(7);
SELECT ok(
  :'GP_TEST_RUN_ID' ~ '^[A-Za-z0-9._-]{1,40}$',
  'GATE-08 run ID is nonempty and valid'
);
SELECT is(
  (SELECT count(*)::integer FROM pg_catalog.pg_stat_activity
   WHERE datname = pg_catalog.current_database()
     AND pid <> pg_catalog.pg_backend_pid()
     AND application_name IN ('gp_pgtap_concurrency_' || :'GP_TEST_RUN_ID' || '_a', 'gp_pgtap_concurrency_' || :'GP_TEST_RUN_ID' || '_b')),
  0,
  'No run-scoped concurrency sessions remain'
);
SELECT ok(COALESCE((SELECT relrowsecurity AND relforcerowsecurity FROM pg_catalog.pg_class WHERE oid=to_regclass('guardian_prime.command_idempotency')),false),'Idempotency RLS enabled and forced');
SELECT ok(COALESCE((SELECT relrowsecurity AND relforcerowsecurity FROM pg_catalog.pg_class WHERE oid=to_regclass('guardian_prime.status_transition_audit')),false),'Transition audit RLS enabled and forced');
SELECT ok(COALESCE((SELECT NOT rolsuper AND NOT rolbypassrls FROM pg_catalog.pg_roles WHERE rolname='gp_runtime'),false),'Runtime cannot bypass RLS');
SELECT ok(COALESCE((SELECT NOT rolsuper AND NOT rolbypassrls AND NOT rolcanlogin FROM pg_catalog.pg_roles WHERE rolname='gp_function_owner'),false),'Function owner is restricted');
SELECT ok(EXISTS(SELECT 1 FROM pg_catalog.pg_index WHERE indrelid=to_regclass('guardian_prime.red_incident') AND indisunique AND indisvalid AND indpred IS NOT NULL AND indexrelid=to_regclass('guardian_prime.ux_one_active_red_per_record')),'Active RED partial unique index exists and is valid');
SELECT * FROM finish();
