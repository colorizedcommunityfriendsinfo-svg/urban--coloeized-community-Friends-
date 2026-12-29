-- REVIEW-ONLY CANDIDATE; not an audited migration or deployable baseline.
-- Apply with psql -X --single-transaction -v ON_ERROR_STOP=1 only to a new
-- isolated PostgreSQL 16 cluster. No role collision is silently accepted.
CREATE ROLE gp_identity_owner NOLOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_schema_owner NOLOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_function_owner NOLOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_runtime NOLOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_red_release NOLOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_outbox_worker NOLOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;

CREATE SCHEMA guardian_prime AUTHORIZATION gp_schema_owner;
CREATE SCHEMA guardian_prime_identity AUTHORIZATION gp_identity_owner;
REVOKE ALL ON SCHEMA guardian_prime, guardian_prime_identity FROM PUBLIC;
-- Temporary CREATE for creation of identity accessors, revoked below.
GRANT USAGE, CREATE ON SCHEMA guardian_prime TO gp_identity_owner;
GRANT USAGE ON SCHEMA guardian_prime TO gp_function_owner;

ALTER DEFAULT PRIVILEGES FOR ROLE gp_identity_owner REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE gp_function_owner REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

SET LOCAL ROLE gp_identity_owner;
CREATE TABLE guardian_prime_identity.principal_binding (
    role_oid oid PRIMARY KEY,
    role_name name NOT NULL UNIQUE,
    project_id text NOT NULL CHECK (length(btrim(project_id)) BETWEEN 1 AND 200 AND project_id=btrim(project_id)),
    actor_id text NOT NULL CHECK (length(btrim(actor_id)) BETWEEN 1 AND 200 AND actor_id=btrim(actor_id)),
    capability name NOT NULL CHECK (capability IN ('gp_runtime','gp_red_release','gp_outbox_worker')),
    enabled boolean NOT NULL DEFAULT false
);
REVOKE ALL ON TABLE guardian_prime_identity.principal_binding FROM PUBLIC, gp_runtime, gp_red_release, gp_outbox_worker, gp_function_owner;

-- Bind to the authenticated session principal, never current_user or a GUC.
-- Exact OID and name match denies renamed/recreated roles. Reject all
-- unexpected transitive memberships, including predefined privileged roles.
-- A trusted administrator must control role provisioning and revocation.
CREATE FUNCTION guardian_prime_identity.bound_context()
RETURNS TABLE(project_id text, actor_id text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $body$
BEGIN
    RETURN QUERY
    SELECT b.project_id, b.actor_id
    FROM guardian_prime_identity.principal_binding AS b
    JOIN pg_catalog.pg_roles AS login
      ON login.oid=b.role_oid AND login.rolname=b.role_name
    JOIN pg_catalog.pg_roles AS cap ON cap.rolname=b.capability
    WHERE b.enabled AND login.rolname=session_user
      AND login.rolcanlogin AND NOT login.rolsuper AND NOT login.rolbypassrls
      AND NOT login.rolcreaterole AND NOT login.rolcreatedb AND NOT login.rolreplication
      AND NOT cap.rolcanlogin AND NOT cap.rolsuper AND NOT cap.rolbypassrls
      AND NOT cap.rolcreaterole AND NOT cap.rolcreatedb AND NOT cap.rolreplication
      AND pg_catalog.pg_has_role(login.oid, cap.oid, 'MEMBER')
      AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members m
                      WHERE m.member=login.oid AND m.admin_option)
      AND NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_roles AS other_role
          WHERE other_role.oid NOT IN (login.oid,cap.oid)
          AND pg_catalog.pg_has_role(login.oid,other_role.oid,'MEMBER')
      );
    IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='GP_IDENTITY_DENIED';
    END IF;
END
$body$;
REVOKE ALL ON FUNCTION guardian_prime_identity.bound_context() FROM PUBLIC;

CREATE FUNCTION guardian_prime.current_project_id()
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $body$
 SELECT c.project_id FROM guardian_prime_identity.bound_context() AS c
$body$;
CREATE FUNCTION guardian_prime.current_actor_id()
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $body$
 SELECT c.actor_id FROM guardian_prime_identity.bound_context() AS c
$body$;
REVOKE ALL ON FUNCTION guardian_prime.current_project_id(), guardian_prime.current_actor_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION guardian_prime.current_project_id(), guardian_prime.current_actor_id() TO gp_function_owner;
RESET ROLE;
REVOKE CREATE ON SCHEMA guardian_prime FROM gp_identity_owner;
-- Group roles have no business API privileges yet. No production login,
-- password, connection grant, business schema, test fixture or manifest here.
