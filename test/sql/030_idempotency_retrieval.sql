\set ON_ERROR_STOP on
BEGIN;
SELECT plan(4);
SET LOCAL app.project_id = 'PROJECT-SHINE-PGTAP-RETRIEVAL';
SET LOCAL app.actor_id = 'PGTAP-RETRIEVAL';
CREATE TEMP TABLE gp_claim AS SELECT * FROM guardian_prime_api.claim_command('AUTHORIZE_EXECUTION','GET-001','HASH-A','EXECUTION_ATTEMPT','TEST-001');
DO $$ BEGIN PERFORM guardian_prime_api.complete_command((SELECT idempotency_id FROM gp_claim),'READY','{"allowed":true,"status":"READY"}'::jsonb); END $$;
CREATE TEMP TABLE gp_result AS SELECT * FROM guardian_prime_api.get_command_result('AUTHORIZE_EXECUTION','GET-001','HASH-A');
SELECT is((SELECT disposition::text FROM gp_result),'REPLAY','Completed result recoverable');
SELECT is((SELECT result_code FROM gp_result),'READY','Original code preserved');
SELECT is((SELECT result_payload FROM gp_result),'{"allowed":true,"status":"READY"}'::jsonb,'Original payload preserved');
SELECT is((SELECT result_payload FROM guardian_prime_api.get_command_result('AUTHORIZE_EXECUTION','GET-001','HASH-B')),NULL::jsonb,'Wrong hash receives no payload');
SELECT * FROM finish();
ROLLBACK;
