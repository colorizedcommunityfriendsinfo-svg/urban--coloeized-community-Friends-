-- REVIEW ONLY: internal command primitive after 001_identity_foundation.sql.
-- Never install on a live database. No production business operation is implemented.
CREATE SCHEMA guardian_prime_api AUTHORIZATION gp_schema_owner;
REVOKE ALL ON SCHEMA guardian_prime_api FROM PUBLIC;
GRANT USAGE,CREATE ON SCHEMA guardian_prime_api TO gp_function_owner;
SET LOCAL ROLE gp_schema_owner;
CREATE TYPE guardian_prime.idempotency_state AS ENUM ('IN_PROGRESS','COMPLETED','DENIED','FAILED');
CREATE TYPE guardian_prime.idempotency_claim_result AS (
  disposition text,idempotency_id uuid,state guardian_prime.idempotency_state,
  result_code text,result_payload jsonb
);
REVOKE ALL ON TYPE guardian_prime.idempotency_state, guardian_prime.idempotency_claim_result FROM PUBLIC;
GRANT USAGE ON TYPE guardian_prime.idempotency_state,guardian_prime.idempotency_claim_result TO gp_function_owner;
CREATE TABLE guardian_prime.command_idempotency (
  idempotency_id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  project_id text NOT NULL CHECK (length(btrim(project_id)) BETWEEN 1 AND 200 AND project_id=btrim(project_id)),
  operation text NOT NULL CHECK (length(btrim(operation)) BETWEEN 1 AND 200 AND operation=btrim(operation)),
  command_id text NOT NULL CHECK (length(btrim(command_id)) BETWEEN 1 AND 200 AND command_id=btrim(command_id)),
  request_hash text NOT NULL CHECK (length(btrim(request_hash)) BETWEEN 1 AND 256 AND request_hash=btrim(request_hash)),
  state guardian_prime.idempotency_state NOT NULL DEFAULT 'IN_PROGRESS',
  result_code text,
  result_payload jsonb,
  target_type text,
  target_id text,
  actor_id text NOT NULL CHECK (length(btrim(actor_id)) BETWEEN 1 AND 200 AND actor_id=btrim(actor_id)),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  completed_at timestamptz,
  last_replayed_at timestamptz,
  replay_count bigint NOT NULL DEFAULT 0 CHECK (replay_count>=0),
  UNIQUE(project_id,operation,command_id),
  CHECK ((target_type IS NULL AND target_id IS NULL) OR
         (target_type IS NOT NULL AND target_id IS NOT NULL AND
          length(btrim(target_type)) BETWEEN 1 AND 200 AND target_type=btrim(target_type) AND
          length(btrim(target_id)) BETWEEN 1 AND 200 AND target_id=btrim(target_id))),
  CHECK (result_payload IS NULL OR pg_catalog.jsonb_typeof(result_payload)='object'),
  CHECK ((state='IN_PROGRESS' AND completed_at IS NULL AND result_code IS NULL AND result_payload IS NULL AND replay_count=0 AND last_replayed_at IS NULL)
      OR (state IN ('COMPLETED','DENIED','FAILED') AND completed_at IS NOT NULL AND
          result_code IS NOT NULL AND length(btrim(result_code)) BETWEEN 1 AND 200 AND result_code=btrim(result_code))),
  CHECK ((replay_count=0 AND last_replayed_at IS NULL) OR (replay_count>0 AND last_replayed_at IS NOT NULL))
);
CREATE INDEX ix_command_idempotency_target ON guardian_prime.command_idempotency(project_id,target_type,target_id);
CREATE INDEX ix_command_idempotency_created ON guardian_prime.command_idempotency(project_id,created_at DESC);
REVOKE ALL ON guardian_prime.command_idempotency FROM PUBLIC,gp_runtime,gp_red_release,gp_outbox_worker;
GRANT SELECT,INSERT,UPDATE ON guardian_prime.command_idempotency TO gp_function_owner;
ALTER TABLE guardian_prime.command_idempotency ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.command_idempotency FORCE ROW LEVEL SECURITY;
RESET ROLE;
-- Only the internal function owner can read within the bound project. Writes
-- are also bound to the same actor. API checks below deny other actors even
-- when they share that project, pending reviewed business authorization.
CREATE POLICY command_read ON guardian_prime.command_idempotency FOR SELECT TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id());
CREATE POLICY command_insert ON guardian_prime.command_idempotency FOR INSERT TO gp_function_owner
 WITH CHECK(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());
CREATE POLICY command_update ON guardian_prime.command_idempotency FOR UPDATE TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id())
 WITH CHECK(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());

SET LOCAL ROLE gp_function_owner;
CREATE FUNCTION guardian_prime_api.validate_command(p_operation text,p_command_id text,p_hash text)
RETURNS void LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog,pg_temp
AS $body$
BEGIN
 IF p_operation IS NULL OR p_command_id IS NULL OR p_hash IS NULL OR
    length(btrim(p_operation)) NOT BETWEEN 1 AND 200 OR p_operation<>btrim(p_operation) OR
    length(btrim(p_command_id)) NOT BETWEEN 1 AND 200 OR p_command_id<>btrim(p_command_id) OR
    length(btrim(p_hash)) NOT BETWEEN 1 AND 256 OR p_hash<>btrim(p_hash) THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_IDEMPOTENCY_ARGUMENTS';
 END IF;
END
$body$;
CREATE FUNCTION guardian_prime_api.idempotency_lock_key(p_project text,p_operation text,p_command_id text)
RETURNS bigint LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=pg_catalog,pg_temp
AS $body$
 SELECT pg_catalog.hashtextextended(pg_catalog.jsonb_build_array(p_project,p_operation,p_command_id)::text,0)
$body$;
CREATE FUNCTION guardian_prime_api.guard_immutable()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp
AS $body$
BEGIN
 IF ROW(NEW.idempotency_id,NEW.project_id,NEW.operation,NEW.command_id,NEW.request_hash,NEW.target_type,NEW.target_id,NEW.actor_id,NEW.created_at)
   IS DISTINCT FROM ROW(OLD.idempotency_id,OLD.project_id,OLD.operation,OLD.command_id,OLD.request_hash,OLD.target_type,OLD.target_id,OLD.actor_id,OLD.created_at) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_COMMAND_IDENTITY_IMMUTABLE';
 END IF;
 IF OLD.state<>'IN_PROGRESS' THEN
   IF ROW(NEW.state,NEW.result_code,NEW.result_payload,NEW.completed_at)
      IS DISTINCT FROM ROW(OLD.state,OLD.result_code,OLD.result_payload,OLD.completed_at) OR
      NEW.replay_count<>OLD.replay_count+1 OR NEW.last_replayed_at IS NULL THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_COMMAND_TERMINAL_IMMUTABLE';
   END IF;
 ELSE
   IF NEW.state='IN_PROGRESS' OR NEW.replay_count<>0 OR NEW.last_replayed_at IS NOT NULL THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_COMMAND_INVALID_STATE';
   END IF;
 END IF;
 RETURN NEW;
END
$body$;
-- A committed IN_PROGRESS reservation could strand a command indefinitely.
-- Deliberate candidate change: require terminalization in the transaction
-- that creates a claim; no autonomous/raw claim interface to runtime.
CREATE FUNCTION guardian_prime_api.require_terminal_at_commit()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE v_state guardian_prime.idempotency_state;
BEGIN
 SELECT c.state INTO v_state FROM guardian_prime.command_idempotency c
 WHERE c.idempotency_id=NEW.idempotency_id AND c.project_id=guardian_prime.current_project_id()
 AND c.actor_id=guardian_prime.current_actor_id();
 IF NOT FOUND OR v_state='IN_PROGRESS' THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_COMMAND_UNFINISHED';
 END IF;
 RETURN NULL;
END
$body$;

CREATE FUNCTION guardian_prime_api.claim_command(
 p_operation text,p_command_id text,p_request_hash text,p_target_type text DEFAULT NULL,p_target_id text DEFAULT NULL)
RETURNS guardian_prime.idempotency_claim_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE
 v_project text:=guardian_prime.current_project_id();
 v_actor text:=guardian_prime.current_actor_id();
 r guardian_prime.command_idempotency%ROWTYPE;
BEGIN
 PERFORM guardian_prime_api.validate_command(p_operation,p_command_id,p_request_hash);
 IF current_setting('transaction_isolation')<>'read committed' THEN
   RAISE EXCEPTION USING ERRCODE='0A000',MESSAGE='GP_COMMAND_READ_COMMITTED_REQUIRED';
 END IF;
 IF (p_target_type IS NULL)<>(p_target_id IS NULL) OR
   (p_target_type IS NOT NULL AND (length(btrim(p_target_type)) NOT BETWEEN 1 AND 200 OR p_target_type<>btrim(p_target_type) OR
      length(btrim(p_target_id)) NOT BETWEEN 1 AND 200 OR p_target_id<>btrim(p_target_id))) THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_IDEMPOTENCY_TARGET';
 END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(guardian_prime_api.idempotency_lock_key(v_project,p_operation,p_command_id));
 SELECT * INTO r FROM guardian_prime.command_idempotency
 WHERE project_id=v_project AND operation=p_operation AND command_id=p_command_id;
 IF FOUND THEN
   IF r.actor_id<>v_actor THEN
     RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_COMMAND_ACCESS_DENIED';
   END IF;
   IF r.request_hash<>p_request_hash OR r.target_type IS DISTINCT FROM p_target_type OR r.target_id IS DISTINCT FROM p_target_id THEN
     RETURN ROW('HASH_MISMATCH',NULL::uuid,NULL::guardian_prime.idempotency_state,'IDEMPOTENCY_HASH_MISMATCH',NULL::jsonb)::guardian_prime.idempotency_claim_result;
   END IF;
   IF r.state='IN_PROGRESS' THEN
     RETURN ROW('IN_PROGRESS',r.idempotency_id,r.state,NULL::text,NULL::jsonb)::guardian_prime.idempotency_claim_result;
   END IF;
   UPDATE guardian_prime.command_idempotency c SET replay_count=c.replay_count+1,last_replayed_at=pg_catalog.clock_timestamp()
   WHERE c.idempotency_id=r.idempotency_id;
   RETURN ROW('REPLAY',r.idempotency_id,r.state,r.result_code,r.result_payload)::guardian_prime.idempotency_claim_result;
 END IF;
 INSERT INTO guardian_prime.command_idempotency(project_id,operation,command_id,request_hash,target_type,target_id,actor_id)
 VALUES(v_project,p_operation,p_command_id,p_request_hash,p_target_type,p_target_id,v_actor)
 RETURNING * INTO r;
 RETURN ROW('NEW',r.idempotency_id,r.state,NULL::text,NULL::jsonb)::guardian_prime.idempotency_claim_result;
END
$body$;

CREATE FUNCTION guardian_prime_api.get_command_result(p_operation text,p_command_id text,p_request_hash text)
RETURNS guardian_prime.idempotency_claim_result
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE
 v_project text:=guardian_prime.current_project_id();
 v_actor text:=guardian_prime.current_actor_id();
 r guardian_prime.command_idempotency%ROWTYPE;
BEGIN
 PERFORM guardian_prime_api.validate_command(p_operation,p_command_id,p_request_hash);
 SELECT * INTO r FROM guardian_prime.command_idempotency
 WHERE project_id=v_project AND operation=p_operation AND command_id=p_command_id;
 IF NOT FOUND THEN
   RETURN ROW('NEW',NULL::uuid,NULL::guardian_prime.idempotency_state,NULL::text,NULL::jsonb)::guardian_prime.idempotency_claim_result;
 END IF;
 IF r.actor_id<>v_actor THEN
   RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_COMMAND_ACCESS_DENIED';
 END IF;
 IF r.request_hash<>p_request_hash THEN
   RETURN ROW('HASH_MISMATCH',NULL::uuid,NULL::guardian_prime.idempotency_state,'IDEMPOTENCY_HASH_MISMATCH',NULL::jsonb)::guardian_prime.idempotency_claim_result;
 END IF;
 IF r.state='IN_PROGRESS' THEN
   RETURN ROW('IN_PROGRESS',r.idempotency_id,r.state,NULL::text,NULL::jsonb)::guardian_prime.idempotency_claim_result;
 END IF;
 RETURN ROW('REPLAY',r.idempotency_id,r.state,r.result_code,r.result_payload)::guardian_prime.idempotency_claim_result;
END
$body$;

CREATE FUNCTION guardian_prime_api.terminalize(p_id uuid,p_state guardian_prime.idempotency_state,p_code text,p_payload jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE
 v_project text:=guardian_prime.current_project_id();
 v_actor text:=guardian_prime.current_actor_id();
BEGIN
 IF p_id IS NULL OR p_state IS NULL OR p_state='IN_PROGRESS' OR p_code IS NULL OR
    length(btrim(p_code)) NOT BETWEEN 1 AND 200 OR p_code<>btrim(p_code) OR
    (p_payload IS NOT NULL AND pg_catalog.jsonb_typeof(p_payload)<>'object') THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_IDEMPOTENCY_RESULT';
 END IF;
 UPDATE guardian_prime.command_idempotency c
 SET state=p_state,result_code=p_code,result_payload=p_payload,completed_at=pg_catalog.clock_timestamp()
 WHERE c.idempotency_id=p_id AND c.project_id=v_project AND c.actor_id=v_actor AND c.state='IN_PROGRESS';
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_COMMAND_INVALID_STATE'; END IF;
END
$body$;
CREATE FUNCTION guardian_prime_api.complete_command(p_id uuid,p_code text,p_payload jsonb)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT guardian_prime_api.terminalize(p_id,'COMPLETED'::guardian_prime.idempotency_state,p_code,p_payload) $body$;
CREATE FUNCTION guardian_prime_api.deny_command(p_id uuid,p_code text,p_payload jsonb)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT guardian_prime_api.terminalize(p_id,'DENIED'::guardian_prime.idempotency_state,p_code,p_payload) $body$;
CREATE FUNCTION guardian_prime_api.fail_command(p_id uuid,p_code text,p_payload jsonb)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT guardian_prime_api.terminalize(p_id,'FAILED'::guardian_prime.idempotency_state,p_code,p_payload) $body$;
-- No runtime, worker or release grant for any raw command primitive.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA guardian_prime_api FROM PUBLIC,gp_runtime,gp_red_release,gp_outbox_worker;
RESET ROLE;
REVOKE CREATE ON SCHEMA guardian_prime_api FROM gp_function_owner;
CREATE TRIGGER command_immutable BEFORE UPDATE ON guardian_prime.command_idempotency
 FOR EACH ROW EXECUTE FUNCTION guardian_prime_api.guard_immutable();
CREATE CONSTRAINT TRIGGER command_terminal_by_commit AFTER INSERT OR UPDATE ON guardian_prime.command_idempotency
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION guardian_prime_api.require_terminal_at_commit();
