-- TEST ONLY; never put in application migrations. Requires the proven identity fixture.
GRANT USAGE,CREATE ON SCHEMA gp_id_fixture_api TO gp_function_owner;
SET LOCAL ROLE gp_schema_owner;
CREATE TABLE gp_id_fixture.command_effect (
 project_id text NOT NULL,actor_id text NOT NULL,operation text NOT NULL,command_id text NOT NULL,
 PRIMARY KEY(project_id,operation,command_id)
);
REVOKE ALL ON gp_id_fixture.command_effect FROM PUBLIC;
GRANT SELECT,INSERT ON gp_id_fixture.command_effect TO gp_function_owner;
ALTER TABLE gp_id_fixture.command_effect ENABLE ROW LEVEL SECURITY;
ALTER TABLE gp_id_fixture.command_effect FORCE ROW LEVEL SECURITY;
RESET ROLE;
CREATE POLICY fixture_effect_read ON gp_id_fixture.command_effect FOR SELECT TO gp_function_owner
 USING(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());
CREATE POLICY fixture_effect_insert ON gp_id_fixture.command_effect FOR INSERT TO gp_function_owner
 WITH CHECK(project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());

SET LOCAL ROLE gp_function_owner;
CREATE FUNCTION gp_id_fixture_api.idem_claim(p_op text,p_key text,p_hash text,p_type text DEFAULT NULL,p_target text DEFAULT NULL)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT pg_catalog.to_jsonb(guardian_prime_api.claim_command(p_op,p_key,p_hash,p_type,p_target)) $body$;
CREATE FUNCTION gp_id_fixture_api.idem_result(p_op text,p_key text,p_hash text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT pg_catalog.to_jsonb(guardian_prime_api.get_command_result(p_op,p_key,p_hash)) $body$;
CREATE FUNCTION gp_id_fixture_api.idem_execute(p_op text,p_key text,p_hash text,p_outcome text DEFAULT 'COMPLETED')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$
DECLARE r guardian_prime.idempotency_claim_result;
BEGIN
 SELECT * INTO r FROM guardian_prime_api.claim_command(p_op,p_key,p_hash,NULL,NULL);
 IF r.disposition='NEW' THEN
   IF p_outcome='COMPLETED' THEN
     INSERT INTO gp_id_fixture.command_effect VALUES(guardian_prime.current_project_id(),guardian_prime.current_actor_id(),p_op,p_key);
     PERFORM guardian_prime_api.complete_command(r.idempotency_id,'READY',jsonb_build_object('allowed',true));
   ELSIF p_outcome='DENIED' THEN
     PERFORM guardian_prime_api.deny_command(r.idempotency_id,'DENIED_FIXTURE',jsonb_build_object('allowed',false));
   ELSIF p_outcome='FAILED' THEN
     PERFORM guardian_prime_api.fail_command(r.idempotency_id,'FAILED_FIXTURE',jsonb_build_object('allowed',false));
   ELSE
     INSERT INTO gp_id_fixture.command_effect VALUES(guardian_prime.current_project_id(),guardian_prime.current_actor_id(),p_op,p_key);
     RAISE EXCEPTION USING MESSAGE='FIXTURE_UNEXPECTED_FAILURE';
   END IF;
 END IF;
 RETURN pg_catalog.to_jsonb(r);
END
$body$;
CREATE FUNCTION gp_id_fixture_api.idem_complete_again(p_id uuid)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ SELECT guardian_prime_api.complete_command(p_id,'FAKE','{}'::jsonb) $body$;
CREATE FUNCTION gp_id_fixture_api.idem_mutate_terminal(p_id uuid)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,guardian_prime,pg_temp
AS $body$ UPDATE guardian_prime.command_idempotency SET result_code='TAMPERED' WHERE idempotency_id=p_id $body$;
REVOKE ALL ON FUNCTION gp_id_fixture_api.idem_claim(text,text,text,text,text),
 gp_id_fixture_api.idem_result(text,text,text),gp_id_fixture_api.idem_execute(text,text,text,text),
 gp_id_fixture_api.idem_complete_again(uuid),gp_id_fixture_api.idem_mutate_terminal(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gp_id_fixture_api.idem_claim(text,text,text,text,text),
 gp_id_fixture_api.idem_result(text,text,text),gp_id_fixture_api.idem_execute(text,text,text,text),
 gp_id_fixture_api.idem_complete_again(uuid),gp_id_fixture_api.idem_mutate_terminal(uuid) TO gp_runtime;
RESET ROLE;
REVOKE CREATE ON SCHEMA gp_id_fixture_api FROM gp_function_owner;
