-- Disposable fixtures ONLY. Never put this in an application migration.
-- The isolated runner uses peer-auth mappings for distinct login sessions.
CREATE ROLE gp_id_test_a LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_id_test_b LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_id_test_same_project LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_id_test_unmapped LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_id_test_disabled LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_id_test_recreated LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_id_test_release LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
GRANT gp_runtime TO gp_id_test_a,gp_id_test_b,gp_id_test_same_project,gp_id_test_unmapped,gp_id_test_disabled,gp_id_test_recreated;
GRANT gp_red_release TO gp_id_test_release;
GRANT CONNECT ON DATABASE guardian_prime_test TO gp_runtime,gp_red_release;
-- Temporary objects are allowed deliberately for search-path spoof tests.
GRANT TEMPORARY ON DATABASE guardian_prime_test TO gp_runtime,gp_red_release;

SET LOCAL ROLE gp_identity_owner;
INSERT INTO guardian_prime_identity.principal_binding(role_oid,role_name,project_id,actor_id,capability,enabled)
SELECT r.oid,r.rolname,v.project_id,v.actor_id,v.capability::name,v.enabled
FROM (VALUES
 ('gp_id_test_a','PROJECT-A','ACTOR-A','gp_runtime',true),
 ('gp_id_test_b','PROJECT-B','ACTOR-B','gp_runtime',true),
 ('gp_id_test_same_project','PROJECT-A','ACTOR-A2','gp_runtime',true),
 ('gp_id_test_disabled','PROJECT-A','ACTOR-D','gp_runtime',false),
 ('gp_id_test_recreated','PROJECT-A','ACTOR-R','gp_runtime',true),
 ('gp_id_test_release','PROJECT-A','ACTOR-RELEASE','gp_red_release',true)
) AS v(role_name,project_id,actor_id,capability,enabled)
JOIN pg_catalog.pg_roles r ON r.rolname=v.role_name::name;
RESET ROLE;

CREATE SCHEMA gp_id_fixture AUTHORIZATION gp_schema_owner;
CREATE SCHEMA gp_id_fixture_api AUTHORIZATION gp_schema_owner;
REVOKE ALL ON SCHEMA gp_id_fixture,gp_id_fixture_api FROM PUBLIC;
GRANT USAGE ON SCHEMA gp_id_fixture TO gp_function_owner;
GRANT USAGE,CREATE ON SCHEMA gp_id_fixture_api TO gp_function_owner;
GRANT USAGE ON SCHEMA gp_id_fixture_api TO gp_runtime,gp_red_release;

SET LOCAL ROLE gp_schema_owner;
CREATE TABLE gp_id_fixture.probe (
    project_id text NOT NULL,
    actor_id text NOT NULL,
    probe_key text NOT NULL,
    payload text NOT NULL,
    PRIMARY KEY(project_id,probe_key)
);
REVOKE ALL ON TABLE gp_id_fixture.probe FROM PUBLIC;
GRANT SELECT,INSERT ON TABLE gp_id_fixture.probe TO gp_function_owner;
ALTER TABLE gp_id_fixture.probe ENABLE ROW LEVEL SECURITY;
ALTER TABLE gp_id_fixture.probe FORCE ROW LEVEL SECURITY;
RESET ROLE;
-- Create policies as test superuser; table/function runtime ACLs remain narrow.
CREATE POLICY fixture_read ON gp_id_fixture.probe FOR SELECT TO gp_function_owner
USING (project_id=guardian_prime.current_project_id());
CREATE POLICY fixture_insert ON gp_id_fixture.probe FOR INSERT TO gp_function_owner
WITH CHECK (project_id=guardian_prime.current_project_id() AND actor_id=guardian_prime.current_actor_id());

SET LOCAL ROLE gp_function_owner;
CREATE FUNCTION gp_id_fixture_api.whoami()
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp
AS $body$
 SELECT guardian_prime.current_project_id() || '|' || guardian_prime.current_actor_id()
$body$;
-- Deliberately accepts spoofable identifiers to prove RLS rejects them.
-- This is NOT a production command API.
CREATE FUNCTION gp_id_fixture_api.write_probe(p_project text,p_actor text,p_key text,p_payload text)
RETURNS void LANGUAGE sql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp
AS $body$
 INSERT INTO gp_id_fixture.probe(project_id,actor_id,probe_key,payload)
 VALUES(p_project,p_actor,p_key,p_payload)
$body$;
CREATE FUNCTION gp_id_fixture_api.read_probe(p_key text)
RETURNS SETOF text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp
AS $body$
BEGIN
 PERFORM guardian_prime.current_project_id();
 PERFORM guardian_prime.current_actor_id();
 RETURN QUERY SELECT p.payload FROM gp_id_fixture.probe AS p WHERE p.probe_key=p_key;
END
$body$;
REVOKE ALL ON FUNCTION gp_id_fixture_api.whoami(),gp_id_fixture_api.write_probe(text,text,text,text),gp_id_fixture_api.read_probe(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gp_id_fixture_api.whoami() TO gp_runtime,gp_red_release;
GRANT EXECUTE ON FUNCTION gp_id_fixture_api.write_probe(text,text,text,text),gp_id_fixture_api.read_probe(text) TO gp_runtime;
RESET ROLE;
REVOKE CREATE ON SCHEMA gp_id_fixture_api FROM gp_function_owner;
