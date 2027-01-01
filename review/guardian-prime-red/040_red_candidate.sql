-- REVIEW ONLY. New proposed minimal state machine, NOT recovered legacy SQL.
-- Install only after the identity and command review candidates, in private CI.
SET LOCAL ROLE gp_schema_owner;
CREATE TABLE guardian_prime.compliance_record (
 project_id text NOT NULL, record_id uuid NOT NULL,
 status text NOT NULL DEFAULT 'CLEAR' CHECK(status IN ('CLEAR','RED')),
 PRIMARY KEY(project_id,record_id)
);
CREATE TABLE guardian_prime.record_permission (
 project_id text NOT NULL, record_id uuid NOT NULL, actor_id text NOT NULL,
 can_activate boolean NOT NULL DEFAULT false,
 can_release boolean NOT NULL DEFAULT false,
 can_place_hold boolean NOT NULL DEFAULT false,
 PRIMARY KEY(project_id,record_id,actor_id),
 FOREIGN KEY(project_id,record_id) REFERENCES guardian_prime.compliance_record
);
CREATE TABLE guardian_prime.red_incident (
 project_id text NOT NULL, record_id uuid NOT NULL,
 incident_id uuid NOT NULL DEFAULT pg_catalog.gen_random_uuid(),
 activated_by text NOT NULL, activated_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
 released_by text, released_at timestamptz,
 PRIMARY KEY(project_id,record_id,incident_id),
 FOREIGN KEY(project_id,record_id) REFERENCES guardian_prime.compliance_record,
 CHECK((released_by IS NULL AND released_at IS NULL) OR
       (released_by IS NOT NULL AND released_at IS NOT NULL AND released_by<>activated_by))
);
CREATE UNIQUE INDEX ux_one_active_red_per_record ON guardian_prime.red_incident(project_id,record_id)
 WHERE released_at IS NULL;
-- Deliberately no clear/expire/delete API or automatic expiry. This is an
-- internal workflow review hold, not a determination of legal obligations.
CREATE TABLE guardian_prime.legal_hold (
 project_id text NOT NULL, record_id uuid NOT NULL,
 hold_id uuid NOT NULL DEFAULT pg_catalog.gen_random_uuid(),
 placed_by text NOT NULL, placed_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
 PRIMARY KEY(project_id,record_id),
 UNIQUE(project_id,record_id,hold_id),
 FOREIGN KEY(project_id,record_id) REFERENCES guardian_prime.compliance_record
);
CREATE TABLE guardian_prime.status_transition_audit (
 audit_id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
 project_id text NOT NULL, record_id uuid NOT NULL, actor_id text NOT NULL,
 command_ref uuid NOT NULL UNIQUE REFERENCES guardian_prime.command_idempotency(idempotency_id),
 event_type text NOT NULL, from_status text NOT NULL, to_status text NOT NULL,
 incident_id uuid, hold_id uuid, event_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
 FOREIGN KEY(project_id,record_id) REFERENCES guardian_prime.compliance_record,
 FOREIGN KEY(project_id,record_id,incident_id) REFERENCES guardian_prime.red_incident,
 FOREIGN KEY(project_id,record_id,hold_id) REFERENCES guardian_prime.legal_hold(project_id,record_id,hold_id),
 CHECK ((event_type='RED_ACTIVATED' AND from_status='CLEAR' AND to_status='RED' AND incident_id IS NOT NULL AND hold_id IS NULL)
     OR (event_type='RED_RELEASED' AND from_status='RED' AND to_status='CLEAR' AND incident_id IS NOT NULL AND hold_id IS NULL)
     OR (event_type='HOLD_PLACED' AND from_status IN ('CLEAR','RED') AND to_status=from_status AND hold_id IS NOT NULL AND incident_id IS NULL))
);
REVOKE ALL ON guardian_prime.compliance_record,guardian_prime.record_permission,guardian_prime.red_incident,
 guardian_prime.legal_hold,guardian_prime.status_transition_audit FROM PUBLIC,gp_runtime,gp_red_release,gp_outbox_worker;
GRANT SELECT ON guardian_prime.compliance_record,guardian_prime.record_permission,guardian_prime.red_incident,guardian_prime.legal_hold TO gp_function_owner;
GRANT UPDATE(status) ON guardian_prime.compliance_record TO gp_function_owner;
GRANT INSERT ON guardian_prime.red_incident,guardian_prime.legal_hold,guardian_prime.status_transition_audit TO gp_function_owner;
GRANT UPDATE(released_by,released_at) ON guardian_prime.red_incident TO gp_function_owner;
ALTER TABLE guardian_prime.compliance_record ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.compliance_record FORCE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.record_permission ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.record_permission FORCE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.red_incident ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.red_incident FORCE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.legal_hold ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.legal_hold FORCE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.status_transition_audit ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.status_transition_audit FORCE ROW LEVEL SECURITY;
RESET ROLE;

CREATE POLICY record_read ON guardian_prime.compliance_record FOR SELECT TO gp_function_owner USING(project_id=guardian_prime.current_project_id());
CREATE POLICY record_status ON guardian_prime.compliance_record FOR UPDATE TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id()) WITH CHECK(project_id=guardian_prime.current_project_id());
CREATE POLICY permission_read ON guardian_prime.record_permission FOR SELECT TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());
CREATE POLICY incident_read ON guardian_prime.red_incident FOR SELECT TO gp_function_owner USING(project_id=guardian_prime.current_project_id());
CREATE POLICY incident_insert ON guardian_prime.red_incident FOR INSERT TO gp_function_owner
 WITH CHECK(project_id=guardian_prime.current_project_id() AND activated_by=guardian_prime.current_actor_id() AND released_at IS NULL);
CREATE POLICY incident_release ON guardian_prime.red_incident FOR UPDATE TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id() AND released_at IS NULL AND activated_by<>guardian_prime.current_actor_id())
 WITH CHECK(project_id=guardian_prime.current_project_id() AND released_by=guardian_prime.current_actor_id() AND released_at IS NOT NULL);
CREATE POLICY hold_read ON guardian_prime.legal_hold FOR SELECT TO gp_function_owner USING(project_id=guardian_prime.current_project_id());
CREATE POLICY hold_insert ON guardian_prime.legal_hold FOR INSERT TO gp_function_owner
 WITH CHECK(project_id=guardian_prime.current_project_id() AND placed_by=guardian_prime.current_actor_id());
CREATE POLICY audit_insert ON guardian_prime.status_transition_audit FOR INSERT TO gp_function_owner
 WITH CHECK(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());

GRANT CREATE ON SCHEMA guardian_prime_api TO gp_function_owner;
SET LOCAL ROLE gp_function_owner;
-- All three wrappers enter here. The operation is a literal chosen by the
-- wrapper, not a caller-controlled authorization or hash argument.
CREATE FUNCTION guardian_prime_api.red_control(p_operation text,p_command_id text,p_record uuid,p_expected_incident uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE
 v_project text:=guardian_prime.current_project_id(); v_actor text:=guardian_prime.current_actor_id();
 v_hash text; v_claim guardian_prime.idempotency_claim_result;
 v_record guardian_prime.compliance_record%ROWTYPE; v_incident guardian_prime.red_incident%ROWTYPE;
 v_incident_id uuid; v_hold_id uuid; v_code text; v_event text; v_next text; v_result jsonb;
BEGIN
 IF p_record IS NULL OR p_operation IS NULL OR p_operation NOT IN ('ACTIVATE_RED','RELEASE_RED','PLACE_HOLD')
    OR ((p_operation='RELEASE_RED')<>(p_expected_incident IS NOT NULL)) THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='GP_RED_INVALID_ARGUMENT';
 END IF;
 -- Authorization is checked before a command result may be disclosed.
 -- Missing and foreign record identifiers receive the same denial.
 IF NOT EXISTS(SELECT 1 FROM guardian_prime.record_permission p
   WHERE p.project_id=v_project AND p.record_id=p_record AND p.actor_id=v_actor AND
    CASE p_operation WHEN 'ACTIVATE_RED' THEN p.can_activate WHEN 'RELEASE_RED' THEN p.can_release
       WHEN 'PLACE_HOLD' THEN p.can_place_hold END) THEN
   RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_RECORD_ACCESS_DENIED';
 END IF;
 v_hash:=pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
   pg_catalog.jsonb_build_array('gp-red-review-v1',p_operation,p_record,p_expected_incident)::text,'UTF8')),'hex');
 v_claim:=guardian_prime_api.claim_command(p_operation,p_command_id,v_hash,'COMPLIANCE_RECORD',p_record::text);
 -- The claim may have waited for another transaction; recheck before replay.
 IF NOT EXISTS(SELECT 1 FROM guardian_prime.record_permission p
   WHERE p.project_id=v_project AND p.record_id=p_record AND p.actor_id=v_actor AND
    CASE p_operation WHEN 'ACTIVATE_RED' THEN p.can_activate WHEN 'RELEASE_RED' THEN p.can_release
       WHEN 'PLACE_HOLD' THEN p.can_place_hold END) THEN
   RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_RECORD_ACCESS_DENIED';
 END IF;
 IF v_claim.disposition='REPLAY' THEN RETURN v_claim.result_payload; END IF;
 IF v_claim.disposition='HASH_MISMATCH' THEN RETURN pg_catalog.jsonb_build_object('code','IDEMPOTENCY_HASH_MISMATCH'); END IF;
 IF v_claim.disposition<>'NEW' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_RED_COMMAND_NOT_NEW'; END IF;
 -- Serialize each authorized control operation for a record after its
 -- command lock. No API spans multiple records or exposes raw row locks.
 SELECT * INTO v_record FROM guardian_prime.compliance_record
 WHERE project_id=v_project AND record_id=p_record FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_RECORD_ACCESS_DENIED'; END IF;
 IF NOT EXISTS(SELECT 1 FROM guardian_prime.record_permission p
   WHERE p.project_id=v_project AND p.record_id=p_record AND p.actor_id=v_actor AND
    CASE p_operation WHEN 'ACTIVATE_RED' THEN p.can_activate WHEN 'RELEASE_RED' THEN p.can_release
       WHEN 'PLACE_HOLD' THEN p.can_place_hold END) THEN
   RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GP_RECORD_ACCESS_DENIED';
 END IF;
 SELECT * INTO v_incident FROM guardian_prime.red_incident
 WHERE project_id=v_project AND record_id=p_record AND released_at IS NULL;
 IF (v_record.status='RED')<>(v_incident.incident_id IS NOT NULL) THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_RED_INVARIANT';
 END IF;
 v_next:=v_record.status;
 IF p_operation='ACTIVATE_RED' THEN
   IF v_record.status='RED' THEN v_code:='RED_ALREADY_ACTIVE';
   ELSE
     INSERT INTO guardian_prime.red_incident(project_id,record_id,activated_by)
     VALUES(v_project,p_record,v_actor) RETURNING incident_id INTO v_incident_id;
     v_next:='RED'; v_event:='RED_ACTIVATED'; v_code:=v_event;
   END IF;
 ELSIF p_operation='RELEASE_RED' THEN
   IF v_record.status<>'RED' OR v_incident.incident_id IS DISTINCT FROM p_expected_incident THEN v_code:='RED_INCIDENT_NOT_CURRENT';
   ELSIF v_incident.activated_by=v_actor THEN v_code:='RED_INDEPENDENT_ACTOR_REQUIRED';
   ELSIF EXISTS(SELECT 1 FROM guardian_prime.legal_hold h WHERE h.project_id=v_project AND h.record_id=p_record) THEN v_code:='RED_RELEASE_HELD';
   ELSE
     UPDATE guardian_prime.red_incident SET released_by=v_actor,released_at=pg_catalog.clock_timestamp()
     WHERE project_id=v_project AND record_id=p_record AND incident_id=p_expected_incident AND released_at IS NULL;
     IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_RED_INVARIANT'; END IF;
     v_incident_id:=p_expected_incident; v_next:='CLEAR'; v_event:='RED_RELEASED'; v_code:=v_event;
   END IF;
 ELSE
   IF EXISTS(SELECT 1 FROM guardian_prime.legal_hold h WHERE h.project_id=v_project AND h.record_id=p_record) THEN v_code:='HOLD_ALREADY_PLACED';
   ELSE
     INSERT INTO guardian_prime.legal_hold(project_id,record_id,placed_by)
     VALUES(v_project,p_record,v_actor) RETURNING hold_id INTO v_hold_id;
     v_event:='HOLD_PLACED'; v_code:=v_event;
   END IF;
 END IF;
 IF v_event IS NULL THEN
   v_result:=pg_catalog.jsonb_build_object('code',v_code);
   PERFORM guardian_prime_api.deny_command(v_claim.idempotency_id,v_code,v_result);
 ELSE
   IF v_next<>v_record.status THEN
     UPDATE guardian_prime.compliance_record SET status=v_next WHERE project_id=v_project AND record_id=p_record;
     IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_RED_INVARIANT'; END IF;
   END IF;
   INSERT INTO guardian_prime.status_transition_audit(project_id,record_id,actor_id,command_ref,event_type,from_status,to_status,incident_id,hold_id)
   VALUES(v_project,p_record,v_actor,v_claim.idempotency_id,v_event,v_record.status,v_next,v_incident_id,v_hold_id);
   v_result:=pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('code',v_code,'record_id',p_record,
     'incident_id',v_incident_id,'hold_id',v_hold_id,'status',v_next));
   PERFORM guardian_prime_api.complete_command(v_claim.idempotency_id,v_code,v_result);
 END IF;
 RETURN v_result;
END
$body$;
CREATE FUNCTION guardian_prime_api.activate_red(p_command_id text,p_record uuid)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT guardian_prime_api.red_control('ACTIVATE_RED',p_command_id,p_record,NULL::uuid) $body$;
CREATE FUNCTION guardian_prime_api.release_red(p_command_id text,p_record uuid,p_expected_incident uuid)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT guardian_prime_api.red_control('RELEASE_RED',p_command_id,p_record,p_expected_incident) $body$;
CREATE FUNCTION guardian_prime_api.place_hold(p_command_id text,p_record uuid)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT guardian_prime_api.red_control('PLACE_HOLD',p_command_id,p_record,NULL::uuid) $body$;
REVOKE ALL ON FUNCTION guardian_prime_api.red_control(text,text,uuid,uuid),
 guardian_prime_api.activate_red(text,uuid),guardian_prime_api.release_red(text,uuid,uuid),
 guardian_prime_api.place_hold(text,uuid) FROM PUBLIC,gp_runtime,gp_red_release,gp_outbox_worker;
GRANT EXECUTE ON FUNCTION guardian_prime_api.activate_red(text,uuid),guardian_prime_api.place_hold(text,uuid) TO gp_runtime;
GRANT EXECUTE ON FUNCTION guardian_prime_api.release_red(text,uuid,uuid) TO gp_red_release;
RESET ROLE;
REVOKE CREATE ON SCHEMA guardian_prime_api FROM gp_function_owner;
GRANT USAGE ON SCHEMA guardian_prime_api TO gp_runtime,gp_red_release;
