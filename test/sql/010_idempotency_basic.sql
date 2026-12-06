\set ON_ERROR_STOP on
BEGIN;
SELECT plan(5);
SET LOCAL app.project_id = 'PROJECT-SHINE-PGTAP-BASIC';
SET LOCAL app.actor_id = 'PGTAP-BASIC';
CREATE TEMP TABLE gp_claim AS SELECT * FROM guardian_prime_api.claim_command('AUTHORIZE_EXECUTION','BASIC-001','HASH-A','EXECUTION_ATTEMPT','TEST-001');
SELECT is((SELECT disposition::text FROM gp_claim),'NEW','First claim is NEW');
DO $$ BEGIN PERFORM guardian_prime_api.complete_command((SELECT idempotency_id FROM gp_claim),'READY','{"allowed":true}'::jsonb); END $$;
CREATE TEMP TABLE gp_replay AS SELECT * FROM guardian_prime_api.claim_command('AUTHORIZE_EXECUTION','BASIC-001','HASH-A','EXECUTION_ATTEMPT','TEST-001');
SELECT is((SELECT disposition::text FROM gp_replay),'REPLAY','Same command replays');
SELECT is((SELECT result_payload FROM gp_replay),'{"allowed":true}'::jsonb,'Exact payload');
CREATE TEMP TABLE gp_mismatch AS SELECT * FROM guardian_prime_api.claim_command('AUTHORIZE_EXECUTION','BASIC-001','HASH-B','EXECUTION_ATTEMPT','TEST-001');
SELECT is((SELECT disposition::text FROM gp_mismatch),'HASH_MISMATCH','Different hash rejected');
SELECT is((SELECT result_payload FROM gp_mismatch),NULL::jsonb,'Mismatch does not disclose payload');
SELECT * FROM finish();
ROLLBACK;
