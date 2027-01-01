-- REVIEW ONLY: narrow reserved PUBLICATION_RELEASE request/decision.
-- No publication, execution authority, RED release integration, or audited migration.
SET LOCAL ROLE gp_schema_owner;
CREATE TABLE guardian_prime.approval_request_grant (
 project_id text NOT NULL, record_id uuid NOT NULL, actor_id text NOT NULL,
 PRIMARY KEY(project_id,record_id,actor_id),
 FOREIGN KEY(project_id,record_id) REFERENCES guardian_prime.compliance_record
);
CREATE TABLE guardian_prime.approval_authority_assignment (
 assignment_id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
 project_id text NOT NULL, record_id uuid NOT NULL, actor_id text NOT NULL,
 action_type text NOT NULL CHECK(action_type='PUBLICATION_RELEASE'),
 appointment_reference text NOT NULL CHECK(length(btrim(appointment_reference)) BETWEEN 1 AND 200),
 effective_at timestamptz NOT NULL, expires_at timestamptz, active boolean NOT NULL DEFAULT false,
 CHECK(expires_at IS NULL OR expires_at>effective_at),
 FOREIGN KEY(project_id,record_id) REFERENCES guardian_prime.compliance_record,
 UNIQUE(project_id,record_id,actor_id,action_type),
 UNIQUE(project_id,record_id,actor_id,assignment_id)
);
CREATE TABLE guardian_prime.approval_request (
 request_id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
 project_id text NOT NULL, record_id uuid NOT NULL, requested_by text NOT NULL,
 action_type text NOT NULL CHECK(action_type='PUBLICATION_RELEASE'),
 package_digest text NOT NULL CHECK(package_digest ~ '^[0-9a-f]{64}$'),
 request_command uuid NOT NULL UNIQUE REFERENCES guardian_prime.command_idempotency(idempotency_id),
 created_at timestamptz NOT NULL, expires_at timestamptz NOT NULL CHECK(expires_at>created_at),
 status text NOT NULL DEFAULT 'PENDING' CHECK(status IN ('PENDING','APPROVED','DENIED')),
 decided_by text, decided_at timestamptz,
 CHECK((status='PENDING' AND decided_by IS NULL AND decided_at IS NULL)
   OR (status IN ('APPROVED','DENIED') AND decided_by IS NOT NULL AND decided_by<>requested_by
       AND decided_at IS NOT NULL AND decided_at<expires_at)),
 UNIQUE(project_id,record_id,action_type,package_digest),
 UNIQUE(project_id,record_id,request_id),
 FOREIGN KEY(project_id,record_id) REFERENCES guardian_prime.compliance_record
);
CREATE TABLE guardian_prime.approval_decision_record (
 decision_id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
 project_id text NOT NULL, record_id uuid NOT NULL, request_id uuid NOT NULL UNIQUE,
 actor_id text NOT NULL, assignment_id uuid NOT NULL,
 appointment_reference text NOT NULL, decision text NOT NULL CHECK(decision IN ('APPROVED','DENIED')),
 package_digest text NOT NULL CHECK(package_digest ~ '^[0-9a-f]{64}$'),
 decided_at timestamptz NOT NULL,
 decision_command uuid NOT NULL UNIQUE REFERENCES guardian_prime.command_idempotency(idempotency_id),
 FOREIGN KEY(project_id,record_id,request_id) REFERENCES guardian_prime.approval_request(project_id,record_id,request_id),
 FOREIGN KEY(project_id,record_id,actor_id,assignment_id) REFERENCES guardian_prime.approval_authority_assignment(project_id,record_id,actor_id,assignment_id)
);
REVOKE ALL ON guardian_prime.approval_request_grant,guardian_prime.approval_authority_assignment,
 guardian_prime.approval_request,guardian_prime.approval_decision_record FROM PUBLIC,gp_runtime,gp_red_release,gp_outbox_worker;
GRANT SELECT ON guardian_prime.approval_request_grant,guardian_prime.approval_authority_assignment,
 guardian_prime.approval_request TO gp_function_owner;
GRANT INSERT ON guardian_prime.approval_request,guardian_prime.approval_decision_record TO gp_function_owner;
GRANT UPDATE(status,decided_by,decided_at) ON guardian_prime.approval_request TO gp_function_owner;
ALTER TABLE guardian_prime.approval_request_grant ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.approval_request_grant FORCE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.approval_authority_assignment ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.approval_authority_assignment FORCE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.approval_request ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.approval_request FORCE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.approval_decision_record ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.approval_decision_record FORCE ROW LEVEL SECURITY;
RESET ROLE;

CREATE POLICY approval_grant_read ON guardian_prime.approval_request_grant FOR SELECT TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());
CREATE POLICY approval_assignment_read ON guardian_prime.approval_authority_assignment FOR SELECT TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());
CREATE POLICY approval_request_read ON guardian_prime.approval_request FOR SELECT TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id());
CREATE POLICY approval_request_insert ON guardian_prime.approval_request FOR INSERT TO gp_function_owner
 WITH CHECK(project_id=guardian_prime.current_project_id() AND requested_by=guardian_prime.current_actor_id() AND status='PENDING');
CREATE POLICY approval_request_decide ON guardian_prime.approval_request FOR UPDATE TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id())
 WITH CHECK(project_id=guardian_prime.current_project_id() AND decided_by=guardian_prime.current_actor_id() AND requested_by<>decided_by AND status IN ('APPROVED','DENIED'));
CREATE POLICY approval_decision_insert ON guardian_prime.approval_decision_record FOR INSERT TO gp_function_owner
 WITH CHECK(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());

GRANT CREATE ON SCHEMA guardian_prime_api TO gp_function_owner;
SET LOCAL ROLE gp_function_owner;
CREATE FUNCTION guardian_prime_api.guard_approval_request()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp
AS $body$
BEGIN
 IF ROW(NEW.request_id,NEW.project_id,NEW.record_id,NEW.requested_by,NEW.action_type,NEW.package_digest,NEW.request_command,NEW.created_at,NEW.expires_at)
 IS DISTINCT FROM ROW(OLD.request_id,OLD.project_id,OLD.record_id,OLD.requested_by,OLD.action_type,OLD.package_digest,OLD.request_command,OLD.created_at,OLD.expires_at)
 OR OLD.status<>'PENDING' OR NEW.status NOT IN ('APPROVED','DENIED') THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_APPROVAL_IMMUTABLE';
 END IF;
 RETURN NEW;
END
$body$;
CREATE FUNCTION guardian_prime_api.request_publication_approval(p_command_id text,p_record uuid,p_digest text,p_seconds integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE v_project text:=guardian_prime.current_project_id(); v_actor text:=guardian_prime.current_actor_id();
 v_hash text; c guardian_prime.idempotency_claim_result; v_id uuid; v_now timestamptz; v_result jsonb;
BEGIN
 IF p_record IS NULL OR p_digest IS NULL OR p_digest !~ '^[0-9a-f]{64}$' OR p_seconds IS NULL OR p_seconds NOT BETWEEN 1 AND 86400 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='GP_APPROVAL_INVALID_ARGUMENT';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM guardian_prime.approval_request_grant g WHERE g.project_id=v_project AND g.record_id=p_record AND g.actor_id=v_actor) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_APPROVAL_ACCESS_DENIED';
 END IF;
 v_hash:=pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_catalog.jsonb_build_array('gp-approval-review-v1','REQUEST_PUBLICATION',p_record,p_digest,p_seconds)::text,'UTF8')),'hex');
 c:=guardian_prime_api.claim_command('REQUEST_PUBLICATION',p_command_id,v_hash,'COMPLIANCE_RECORD',p_record::text);
 IF NOT EXISTS(SELECT 1 FROM guardian_prime.approval_request_grant g WHERE g.project_id=v_project AND g.record_id=p_record AND g.actor_id=v_actor) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_APPROVAL_ACCESS_DENIED';
 END IF;
 IF c.disposition='REPLAY' THEN RETURN c.result_payload; END IF;
 IF c.disposition='HASH_MISMATCH' THEN RETURN pg_catalog.jsonb_build_object('code','IDEMPOTENCY_HASH_MISMATCH'); END IF;
 IF c.disposition<>'NEW' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_APPROVAL_COMMAND_NOT_NEW'; END IF;
 -- Same record lock for competing request writers. No business mutation.
 PERFORM 1 FROM guardian_prime.compliance_record WHERE project_id=v_project AND record_id=p_record FOR UPDATE;
 IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM guardian_prime.approval_request_grant g WHERE g.project_id=v_project AND g.record_id=p_record AND g.actor_id=v_actor) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_APPROVAL_ACCESS_DENIED';
 END IF;
 IF EXISTS(SELECT 1 FROM guardian_prime.approval_request r WHERE r.project_id=v_project AND r.record_id=p_record AND r.action_type='PUBLICATION_RELEASE' AND r.package_digest=p_digest) THEN
  v_result:=pg_catalog.jsonb_build_object('code','APPROVAL_REQUEST_EXISTS');
  PERFORM guardian_prime_api.deny_command(c.idempotency_id,'APPROVAL_REQUEST_EXISTS',v_result);
 ELSE
  v_now:=pg_catalog.clock_timestamp();
  INSERT INTO guardian_prime.approval_request(project_id,record_id,requested_by,action_type,package_digest,request_command,created_at,expires_at)
   VALUES(v_project,p_record,v_actor,'PUBLICATION_RELEASE',p_digest,c.idempotency_id,v_now,v_now+p_seconds*interval '1 second')
   RETURNING request_id INTO v_id;
  v_result:=pg_catalog.jsonb_build_object('code','APPROVAL_REQUESTED','request_id',v_id,'package_digest',p_digest,'expires_at',v_now+p_seconds*interval '1 second');
  PERFORM guardian_prime_api.complete_command(c.idempotency_id,'APPROVAL_REQUESTED',v_result);
 END IF;
 RETURN v_result;
END
$body$;
CREATE FUNCTION guardian_prime_api.decide_publication_approval(p_command_id text,p_request uuid,p_digest text,p_decision text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE v_project text:=guardian_prime.current_project_id(); v_actor text:=guardian_prime.current_actor_id();
 r guardian_prime.approval_request%ROWTYPE; a guardian_prime.approval_authority_assignment%ROWTYPE;
 v_hash text; c guardian_prime.idempotency_claim_result; v_now timestamptz; v_code text; v_result jsonb;
BEGIN
 IF p_request IS NULL OR p_digest IS NULL OR p_digest !~ '^[0-9a-f]{64}$' OR p_decision IS NULL OR p_decision NOT IN ('APPROVED','DENIED') THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='GP_APPROVAL_INVALID_DECISION';
 END IF;
 -- Check actual authority before touching a command. No caller authority field.
 SELECT * INTO r FROM guardian_prime.approval_request WHERE project_id=v_project AND request_id=p_request;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_APPROVAL_ACCESS_DENIED'; END IF;
 SELECT * INTO a FROM guardian_prime.approval_authority_assignment WHERE project_id=v_project AND record_id=r.record_id
   AND actor_id=v_actor AND action_type=r.action_type AND active AND effective_at<=pg_catalog.clock_timestamp()
   AND (expires_at IS NULL OR expires_at>pg_catalog.clock_timestamp());
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_APPROVAL_ACCESS_DENIED'; END IF;
 v_hash:=pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_catalog.jsonb_build_array('gp-approval-review-v1','DECIDE_PUBLICATION',p_request,p_digest,p_decision)::text,'UTF8')),'hex');
 c:=guardian_prime_api.claim_command('DECIDE_PUBLICATION',p_command_id,v_hash,'APPROVAL_REQUEST',p_request::text);
 SELECT * INTO a FROM guardian_prime.approval_authority_assignment WHERE project_id=v_project AND record_id=r.record_id
   AND actor_id=v_actor AND action_type=r.action_type AND active AND effective_at<=pg_catalog.clock_timestamp()
   AND (expires_at IS NULL OR expires_at>pg_catalog.clock_timestamp());
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_APPROVAL_ACCESS_DENIED'; END IF;
 IF c.disposition='REPLAY' THEN RETURN c.result_payload; END IF;
 IF c.disposition='HASH_MISMATCH' THEN RETURN pg_catalog.jsonb_build_object('code','IDEMPOTENCY_HASH_MISMATCH'); END IF;
 IF c.disposition<>'NEW' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_APPROVAL_COMMAND_NOT_NEW'; END IF;
 SELECT * INTO r FROM guardian_prime.approval_request WHERE project_id=v_project AND request_id=p_request FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_APPROVAL_ACCESS_DENIED'; END IF;
 v_now:=pg_catalog.clock_timestamp();
 SELECT * INTO a FROM guardian_prime.approval_authority_assignment WHERE project_id=v_project AND record_id=r.record_id
   AND actor_id=v_actor AND action_type=r.action_type AND active AND effective_at<=v_now AND (expires_at IS NULL OR expires_at>v_now);
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_APPROVAL_ACCESS_DENIED'; END IF;
 IF r.requested_by=v_actor THEN v_code:='APPROVAL_INDEPENDENT_ACTOR_REQUIRED';
 ELSIF r.package_digest<>p_digest THEN v_code:='APPROVAL_PACKAGE_MISMATCH';
 ELSIF r.status<>'PENDING' THEN v_code:='APPROVAL_ALREADY_DECIDED';
 ELSIF r.expires_at<=v_now THEN v_code:='APPROVAL_EXPIRED';
 END IF;
 IF v_code IS NOT NULL THEN
  v_result:=pg_catalog.jsonb_build_object('code',v_code);
  PERFORM guardian_prime_api.deny_command(c.idempotency_id,v_code,v_result);
 ELSE
  UPDATE guardian_prime.approval_request SET status=p_decision,decided_by=v_actor,decided_at=v_now WHERE request_id=p_request AND project_id=v_project AND status='PENDING';
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_APPROVAL_INVARIANT'; END IF;
  INSERT INTO guardian_prime.approval_decision_record(project_id,record_id,request_id,actor_id,assignment_id,appointment_reference,decision,package_digest,decided_at,decision_command)
   VALUES(v_project,r.record_id,r.request_id,v_actor,a.assignment_id,a.appointment_reference,p_decision,p_digest,v_now,c.idempotency_id);
  v_result:=pg_catalog.jsonb_build_object('code','APPROVAL_DECISION_RECORDED','request_id',r.request_id,'decision',p_decision,'package_digest',p_digest,'execution_authorized',false);
  PERFORM guardian_prime_api.complete_command(c.idempotency_id,'APPROVAL_DECISION_RECORDED',v_result);
 END IF;
 RETURN v_result;
END
$body$;
REVOKE ALL ON FUNCTION guardian_prime_api.guard_approval_request(),guardian_prime_api.request_publication_approval(text,uuid,text,integer),guardian_prime_api.decide_publication_approval(text,uuid,text,text)
 FROM PUBLIC,gp_runtime,gp_red_release,gp_outbox_worker;
GRANT EXECUTE ON FUNCTION guardian_prime_api.request_publication_approval(text,uuid,text,integer),guardian_prime_api.decide_publication_approval(text,uuid,text,text) TO gp_runtime;
RESET ROLE;
REVOKE CREATE ON SCHEMA guardian_prime_api FROM gp_function_owner;
CREATE TRIGGER approval_request_immutable BEFORE UPDATE ON guardian_prime.approval_request
 FOR EACH ROW EXECUTE FUNCTION guardian_prime_api.guard_approval_request();
