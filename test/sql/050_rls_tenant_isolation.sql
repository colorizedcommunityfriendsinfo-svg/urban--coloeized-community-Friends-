\set ON_ERROR_STOP on
BEGIN;
SELECT plan(6);
SELECT ok((SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid='guardian_prime.command_idempotency'::regclass),'Idempotency RLS enabled');
SELECT ok((SELECT relforcerowsecurity FROM pg_catalog.pg_class WHERE oid='guardian_prime.command_idempotency'::regclass),'Idempotency RLS forced');
-- Internal API contract test; runner must have test-only helper access.
SET LOCAL app.project_id = 'PROJECT-SHINE-PGTAP-TENANT-A';
SET LOCAL app.actor_id = 'PGTAP-TENANT-A';
CREATE TEMP TABLE tenant_a_claim AS
SELECT * FROM guardian_prime_api.claim_command('AUTHORIZE_EXECUTION','TENANT-001','HASH-A','EXECUTION_ATTEMPT','TEST-001');
DO $$ BEGIN
 PERFORM guardian_prime_api.complete_command((SELECT idempotency_id FROM tenant_a_claim),'READY','{"tenant":"A"}'::jsonb);
END $$;
SELECT is((SELECT result_payload FROM guardian_prime_api.get_command_result('AUTHORIZE_EXECUTION','TENANT-001','HASH-A')),'{"tenant":"A"}'::jsonb,'Tenant A can retrieve own result');
SET LOCAL app.project_id = 'PROJECT-SHINE-PGTAP-TENANT-B';
SET LOCAL app.actor_id = 'PGTAP-TENANT-B';
SELECT is((SELECT result_payload FROM guardian_prime_api.get_command_result('AUTHORIZE_EXECUTION','TENANT-001','HASH-A')),NULL::jsonb,'Tenant B cannot retrieve A payload');
CREATE TEMP TABLE tenant_b_claim AS
SELECT * FROM guardian_prime_api.claim_command('AUTHORIZE_EXECUTION','TENANT-001','HASH-B','EXECUTION_ATTEMPT','TEST-001');
SELECT is((SELECT disposition::text FROM tenant_b_claim),'NEW','Tenant B has independent command namespace');
SET LOCAL app.project_id = 'PROJECT-SHINE-PGTAP-TENANT-A';
SET LOCAL app.actor_id = 'PGTAP-TENANT-A';
SELECT is((SELECT result_payload FROM guardian_prime_api.get_command_result('AUTHORIZE_EXECUTION','TENANT-001','HASH-A')),'{"tenant":"A"}'::jsonb,'Tenant B claim does not alter A result');
SELECT * FROM finish();
ROLLBACK;
