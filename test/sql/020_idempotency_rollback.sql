\set ON_ERROR_STOP on
BEGIN;
SELECT plan(2);
SET LOCAL app.project_id = 'PROJECT-SHINE-PGTAP-ROLLBACK';
SET LOCAL app.actor_id = 'PGTAP-ROLLBACK';
SAVEPOINT before_claim;
-- Do not emit TAP inside the rolled-back savepoint.
DO $$ BEGIN
 IF (SELECT disposition::text FROM guardian_prime_api.claim_command('AUTHORIZE_EXECUTION','ROLLBACK-001','HASH-A','EXECUTION_ATTEMPT','TEST-001')) IS DISTINCT FROM 'NEW' THEN
 RAISE EXCEPTION 'Expected NEW before rollback'; END IF;
END $$;
ROLLBACK TO SAVEPOINT before_claim;
SELECT is((SELECT disposition::text FROM guardian_prime_api.claim_command('AUTHORIZE_EXECUTION','ROLLBACK-001','HASH-A','EXECUTION_ATTEMPT','TEST-001')),'NEW','Rolled-back claim can be acquired again');
SELECT is((SELECT state::text FROM guardian_prime_api.get_command_result('AUTHORIZE_EXECUTION','ROLLBACK-001','HASH-A')),'IN_PROGRESS','Replacement claim is in progress');
SELECT * FROM finish();
ROLLBACK;
