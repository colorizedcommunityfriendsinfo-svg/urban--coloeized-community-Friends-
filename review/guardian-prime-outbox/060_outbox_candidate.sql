-- REVIEW ONLY. Proposed transactional queue, not external delivery or an audited migration.
SET LOCAL ROLE gp_schema_owner;
CREATE TABLE guardian_prime.outbox_event (
 event_id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
 audit_id uuid NOT NULL UNIQUE REFERENCES guardian_prime.status_transition_audit(audit_id),
 project_id text NOT NULL, record_id uuid NOT NULL, source_actor text NOT NULL,
 event_type text NOT NULL CHECK(event_type IN ('RED_ACTIVATED','RED_RELEASED','HOLD_PLACED')),
 payload jsonb NOT NULL CHECK(pg_catalog.jsonb_typeof(payload)='object'),
 created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
 state text NOT NULL DEFAULT 'PENDING' CHECK(state IN ('PENDING','LEASED','ACKED')),
 attempt_count bigint NOT NULL DEFAULT 0 CHECK(attempt_count>=0),
 lease_actor text, lease_token uuid, lease_until timestamptz, acked_at timestamptz,
 FOREIGN KEY(project_id,record_id) REFERENCES guardian_prime.compliance_record,
 CHECK((state='PENDING' AND attempt_count=0 AND lease_actor IS NULL AND lease_token IS NULL AND lease_until IS NULL AND acked_at IS NULL)
    OR (state='LEASED' AND attempt_count>0 AND lease_actor IS NOT NULL AND lease_token IS NOT NULL AND lease_until IS NOT NULL AND acked_at IS NULL)
    OR (state='ACKED' AND attempt_count>0 AND lease_actor IS NOT NULL AND lease_token IS NOT NULL AND lease_until IS NOT NULL AND acked_at IS NOT NULL AND acked_at<lease_until))
);
CREATE INDEX ix_outbox_available ON guardian_prime.outbox_event(project_id,created_at,event_id) WHERE state IN ('PENDING','LEASED');
ALTER TABLE guardian_prime.outbox_event ENABLE ROW LEVEL SECURITY;
ALTER TABLE guardian_prime.outbox_event FORCE ROW LEVEL SECURITY;
REVOKE ALL ON guardian_prime.outbox_event FROM PUBLIC,gp_runtime,gp_red_release,gp_outbox_worker;
GRANT SELECT,INSERT ON guardian_prime.outbox_event TO gp_function_owner;
GRANT UPDATE(state,attempt_count,lease_actor,lease_token,lease_until,acked_at) ON guardian_prime.outbox_event TO gp_function_owner;
RESET ROLE;

CREATE POLICY outbox_read ON guardian_prime.outbox_event FOR SELECT TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id());
CREATE POLICY outbox_insert ON guardian_prime.outbox_event FOR INSERT TO gp_function_owner
 WITH CHECK(project_id=guardian_prime.current_project_id() AND source_actor=guardian_prime.current_actor_id() AND state='PENDING');
CREATE POLICY outbox_update ON guardian_prime.outbox_event FOR UPDATE TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id())
 WITH CHECK(project_id=guardian_prime.current_project_id() AND lease_actor=guardian_prime.current_actor_id());

GRANT CREATE ON SCHEMA guardian_prime_api TO gp_function_owner;
SET LOCAL ROLE gp_function_owner;
CREATE FUNCTION guardian_prime_api.enqueue_status_event()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
BEGIN
 -- Only the protected audit INSERT invokes this trigger. No client payload.
 INSERT INTO guardian_prime.outbox_event(audit_id,project_id,record_id,source_actor,event_type,payload)
 VALUES(NEW.audit_id,NEW.project_id,NEW.record_id,NEW.actor_id,NEW.event_type,
   pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('schema_version',1,'audit_id',NEW.audit_id,
       'event_type',NEW.event_type,'record_id',NEW.record_id,'from_status',NEW.from_status,'to_status',NEW.to_status,
       'incident_id',NEW.incident_id,'hold_id',NEW.hold_id)));
 RETURN NULL;
END
$body$;
CREATE FUNCTION guardian_prime_api.guard_outbox_update()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp
AS $body$
BEGIN
 IF ROW(NEW.event_id,NEW.audit_id,NEW.project_id,NEW.record_id,NEW.source_actor,NEW.event_type,NEW.payload,NEW.created_at)
    IS DISTINCT FROM ROW(OLD.event_id,OLD.audit_id,OLD.project_id,OLD.record_id,OLD.source_actor,OLD.event_type,OLD.payload,OLD.created_at) THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_OUTBOX_PAYLOAD_IMMUTABLE';
 END IF;
 IF OLD.state='ACKED' THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_OUTBOX_ACK_IMMUTABLE'; END IF;
 IF NEW.state='LEASED' THEN
   IF NEW.attempt_count<>OLD.attempt_count+1 OR NEW.lease_token IS NOT DISTINCT FROM OLD.lease_token OR
      (OLD.state='LEASED' AND OLD.lease_until>pg_catalog.clock_timestamp()) THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_OUTBOX_INVALID_LEASE';
   END IF;
 ELSIF NEW.state='ACKED' THEN
   IF OLD.state<>'LEASED' OR ROW(NEW.attempt_count,NEW.lease_actor,NEW.lease_token,NEW.lease_until)
      IS DISTINCT FROM ROW(OLD.attempt_count,OLD.lease_actor,OLD.lease_token,OLD.lease_until) THEN
     RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_OUTBOX_INVALID_ACK';
   END IF;
 ELSE RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='GP_OUTBOX_INVALID_STATE';
 END IF;
 RETURN NEW;
END
$body$;
CREATE FUNCTION guardian_prime_api.claim_outbox_event(p_lease_seconds integer DEFAULT 60)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE v_project text:=guardian_prime.current_project_id(); v_actor text:=guardian_prime.current_actor_id();
 r guardian_prime.outbox_event%ROWTYPE;
BEGIN
 IF p_lease_seconds IS NULL OR p_lease_seconds NOT BETWEEN 1 AND 300 THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='GP_OUTBOX_INVALID_LEASE_SECONDS';
 END IF;
 IF current_setting('transaction_isolation')<>'read committed' THEN
   RAISE EXCEPTION USING ERRCODE='0A000',MESSAGE='GP_OUTBOX_READ_COMMITTED_REQUIRED';
 END IF;
 SELECT * INTO r FROM guardian_prime.outbox_event
 WHERE project_id=v_project AND (state='PENDING' OR (state='LEASED' AND lease_until<=pg_catalog.clock_timestamp()))
 ORDER BY created_at,event_id LIMIT 1 FOR UPDATE SKIP LOCKED;
 IF NOT FOUND THEN RETURN pg_catalog.jsonb_build_object('code','EMPTY'); END IF;
 UPDATE guardian_prime.outbox_event SET state='LEASED',attempt_count=r.attempt_count+1,
   lease_actor=v_actor,lease_token=pg_catalog.gen_random_uuid(),
   lease_until=pg_catalog.clock_timestamp()+p_lease_seconds*interval '1 second'
 WHERE event_id=r.event_id RETURNING * INTO r;
 RETURN pg_catalog.jsonb_build_object('code','LEASED','event_id',r.event_id,'lease_token',r.lease_token,
   'lease_until',r.lease_until,'attempt_count',r.attempt_count,'payload',r.payload);
END
$body$;
CREATE FUNCTION guardian_prime_api.ack_outbox_event(p_event uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE v_project text:=guardian_prime.current_project_id(); v_actor text:=guardian_prime.current_actor_id();
 r guardian_prime.outbox_event%ROWTYPE; v_now timestamptz;
BEGIN
 IF p_event IS NULL OR p_token IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='GP_OUTBOX_INVALID_ACK_ARGUMENT'; END IF;
 IF current_setting('transaction_isolation')<>'read committed' THEN
   RAISE EXCEPTION USING ERRCODE='0A000',MESSAGE='GP_OUTBOX_READ_COMMITTED_REQUIRED';
 END IF;
 SELECT * INTO r FROM guardian_prime.outbox_event WHERE project_id=v_project AND event_id=p_event FOR UPDATE;
 IF NOT FOUND OR r.lease_actor IS DISTINCT FROM v_actor OR r.lease_token IS DISTINCT FROM p_token THEN
   RETURN pg_catalog.jsonb_build_object('code','ACK_DENIED');
 END IF;
 IF r.state='ACKED' THEN RETURN pg_catalog.jsonb_build_object('code','ACKED','event_id',r.event_id); END IF;
 v_now:=pg_catalog.clock_timestamp();
 IF r.state<>'LEASED' OR r.lease_until<=v_now THEN RETURN pg_catalog.jsonb_build_object('code','ACK_DENIED'); END IF;
 UPDATE guardian_prime.outbox_event SET state='ACKED',acked_at=v_now WHERE event_id=r.event_id;
 RETURN pg_catalog.jsonb_build_object('code','ACKED','event_id',r.event_id);
END
$body$;
REVOKE ALL ON FUNCTION guardian_prime_api.enqueue_status_event(),guardian_prime_api.guard_outbox_update(),
 guardian_prime_api.claim_outbox_event(integer),guardian_prime_api.ack_outbox_event(uuid,uuid)
 FROM PUBLIC,gp_runtime,gp_red_release,gp_outbox_worker;
GRANT EXECUTE ON FUNCTION guardian_prime_api.claim_outbox_event(integer),guardian_prime_api.ack_outbox_event(uuid,uuid) TO gp_outbox_worker;
RESET ROLE;
REVOKE CREATE ON SCHEMA guardian_prime_api FROM gp_function_owner;
GRANT USAGE ON SCHEMA guardian_prime_api TO gp_outbox_worker;
CREATE TRIGGER outbox_from_status_audit AFTER INSERT ON guardian_prime.status_transition_audit
 FOR EACH ROW EXECUTE FUNCTION guardian_prime_api.enqueue_status_event();
CREATE TRIGGER outbox_immutable BEFORE UPDATE ON guardian_prime.outbox_event
 FOR EACH ROW EXECUTE FUNCTION guardian_prime_api.guard_outbox_update();
