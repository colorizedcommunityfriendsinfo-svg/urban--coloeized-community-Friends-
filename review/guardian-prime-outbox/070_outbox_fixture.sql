-- Disposable worker identities, no credentials or actual delivery.
CREATE ROLE gp_id_test_worker_a LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_id_test_worker_a2 LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
CREATE ROLE gp_id_test_worker_b LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION;
GRANT gp_outbox_worker TO gp_id_test_worker_a,gp_id_test_worker_a2,gp_id_test_worker_b;
GRANT CONNECT ON DATABASE guardian_prime_test TO gp_outbox_worker;
SET LOCAL ROLE gp_identity_owner;
INSERT INTO guardian_prime_identity.principal_binding(role_oid,role_name,project_id,actor_id,capability,enabled)
SELECT r.oid,r.rolname,v.project,v.actor,'gp_outbox_worker',true
FROM (VALUES ('gp_id_test_worker_a','PROJECT-A','WORKER-A'),('gp_id_test_worker_a2','PROJECT-A','WORKER-A2'),
 ('gp_id_test_worker_b','PROJECT-B','WORKER-B')) v(role_name,project,actor) JOIN pg_catalog.pg_roles r ON r.rolname=v.role_name::name;
RESET ROLE;
INSERT INTO guardian_prime.compliance_record(project_id,record_id)
SELECT 'PROJECT-A',('00000000-0000-4000-8000-'||lpad(g::text,12,'0'))::uuid FROM generate_series(101,110) g;
INSERT INTO guardian_prime.compliance_record(project_id,record_id) VALUES('PROJECT-B','00000000-0000-4000-8000-000000000101');
INSERT INTO guardian_prime.record_permission(project_id,record_id,actor_id,can_activate,can_release,can_place_hold)
SELECT project_id,record_id,CASE WHEN project_id='PROJECT-A' THEN 'ACTOR-A' ELSE 'ACTOR-B' END,true,false,true
FROM guardian_prime.compliance_record WHERE record_id::text>='00000000-0000-4000-8000-000000000101';
INSERT INTO guardian_prime.record_permission(project_id,record_id,actor_id,can_activate,can_release,can_place_hold)
SELECT project_id,record_id,'ACTOR-RELEASE',false,true,false FROM guardian_prime.compliance_record
WHERE project_id='PROJECT-A' AND record_id::text>='00000000-0000-4000-8000-000000000101';
