"""Integration tests for real peer-authenticated PostgreSQL 16 fixture logins.
Do not run against a shared or production database. The shell runner
provisions and verifies a new private cluster; this file independently
rechecks its socket/database identity before issuing SQL.
"""
import os
import pathlib
import pwd
import re
import subprocess
import unittest

A="gp_id_test_a"
B="gp_id_test_b"
A2="gp_id_test_same_project"
UNMAPPED="gp_id_test_unmapped"
DISABLED="gp_id_test_disabled"
RECREATED="gp_id_test_recreated"
RENAMED="gp_id_test_renamed"
RELEASE="gp_id_test_release"
ADMIN=os.environ.get("PGUSER", "")
ROOT=pathlib.Path(os.environ.get("RUNNER_TEMP","")) / ("gp-db-"+os.environ.get("GP_TEST_RUN_ID",""))
HOST=str(ROOT/"socket")

def query(role, sql):
    return subprocess.run(
        ["psql","-X","-Atq","-w","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose",
         "-h",HOST,"-p","5432","-d","guardian_prime_test","-U",role,"-c",sql],
        text=True,capture_output=True,timeout=12,check=False)

def verify_cluster():
    rid=os.environ.get("GP_TEST_RUN_ID","")
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,40}",rid) or not ADMIN or ADMIN != pwd.getpwuid(os.getuid()).pw_name:
        raise RuntimeError("Review runner identity missing")
    if not ROOT.is_absolute() or ROOT.is_symlink() or not ROOT.is_dir() or ROOT.stat().st_uid!=os.getuid():
        raise RuntimeError("Review cluster not owned by runner")
    if (ROOT/"run-id").read_text().strip()!=rid or os.environ.get("PGHOST")!=HOST or os.environ.get("TEST_DB")!="guardian_prime_test":
        raise RuntimeError("Review cluster identity mismatch")
    for key in ("PGHOSTADDR","PGSERVICE","PGSERVICEFILE","PGOPTIONS","PGPASSWORD","PGPASSFILE"):
        if key in os.environ:
            raise RuntimeError("Unexpected connection override: "+key)
    result=query(ADMIN, "SELECT current_setting('data_directory')||'|'||current_setting('guardian_prime.environment',true)||'|'||current_database()||'|'||current_setting('listen_addresses')")
    expected=f"{ROOT}/data|test|guardian_prime_test|"
    if result.returncode or result.stdout.strip()!=expected:
        raise RuntimeError("Server identity mismatch; no test SQL sent")

class IdentitySecurity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        verify_cluster()

    def ok(self, role, sql, expected=None):
        r=query(role,sql)
        self.assertEqual(r.returncode,0,r.stderr)
        if expected is not None:
            self.assertEqual(r.stdout.strip(),expected)
        return r.stdout.strip()

    def deny(self,role,sql,message=None):
        r=query(role,sql)
        self.assertNotEqual(r.returncode,0, "Unexpected SQL success: "+sql)
        self.assertRegex(r.stderr,r"\b42501\b",r.stderr)
        if message:
            self.assertIn(message,r.stderr)

    def test_01_distinct_peer_sessions(self):
        self.ok(A,"SELECT session_user||'|'||current_user",f"{A}|{A}")
        self.ok(B,"SELECT session_user||'|'||current_user",f"{B}|{B}")
        self.ok(A,"SELECT gp_id_fixture_api.whoami()","PROJECT-A|ACTOR-A")
        self.ok(B,"SELECT gp_id_fixture_api.whoami()","PROJECT-B|ACTOR-B")
        self.ok(RELEASE,"SELECT gp_id_fixture_api.whoami()","PROJECT-A|ACTOR-RELEASE")

    def test_02_unmapped_and_disabled(self):
        self.ok(UNMAPPED,"SELECT session_user",UNMAPPED)
        self.deny(UNMAPPED,"SELECT gp_id_fixture_api.whoami()","GP_IDENTITY_DENIED")
        self.deny(DISABLED,"SELECT gp_id_fixture_api.whoami()","GP_IDENTITY_DENIED")
        self.deny(UNMAPPED,"SELECT gp_id_fixture_api.read_probe('not-exists')","GP_IDENTITY_DENIED")

    def test_03_spoofed_gucs_and_set_role(self):
        self.ok(A,"BEGIN; SET LOCAL app.project_id='PROJECT-B'; SET LOCAL app.actor_id='ACTOR-B'; SET LOCAL ROLE gp_runtime; SELECT session_user||'|'||gp_id_fixture_api.whoami(); ROLLBACK",f"{A}|PROJECT-A|ACTOR-A")
        self.deny(A,"SET ROLE "+B)
        self.deny(A,"SET ROLE gp_function_owner")
        self.deny(A,"SET SESSION AUTHORIZATION "+B)

    def test_04_cross_project_read_and_same_key(self):
        self.ok(A,"SELECT gp_id_fixture_api.write_probe('PROJECT-A','ACTOR-A','shared','a-private')")
        self.ok(B,"SELECT count(*) FROM gp_id_fixture_api.read_probe('shared')","0")
        self.ok(B,"SELECT gp_id_fixture_api.write_probe('PROJECT-B','ACTOR-B','shared','b-private')")
        self.ok(A,"SELECT gp_id_fixture_api.read_probe('shared')","a-private")
        self.ok(B,"SELECT gp_id_fixture_api.read_probe('shared')","b-private")
        self.ok(A2,"SELECT gp_id_fixture_api.read_probe('shared')","a-private")

    def test_05_rls_write_checks(self):
        self.deny(A,"SELECT gp_id_fixture_api.write_probe('PROJECT-B','ACTOR-A','spoof1','bad')")
        self.deny(A,"SELECT gp_id_fixture_api.write_probe('PROJECT-A','ACTOR-B','spoof2','bad')")
        self.deny(A2,"SELECT gp_id_fixture_api.write_probe('PROJECT-A','ACTOR-A','spoof3','bad')")
        self.ok(ADMIN,"SELECT count(*) FROM gp_id_fixture.probe WHERE probe_key LIKE 'spoof%'","0")

    def test_06_no_direct_data_or_registry_access(self):
        for role in (A,RELEASE):
            with self.subTest(role=role):
                self.deny(role,"SELECT * FROM guardian_prime_identity.principal_binding")
                self.deny(role,"UPDATE guardian_prime_identity.principal_binding SET enabled=true")
                self.deny(role,"SELECT guardian_prime.current_project_id()")
                self.deny(role,"SELECT * FROM gp_id_fixture.probe")
                self.deny(role,"INSERT INTO gp_id_fixture.probe VALUES ('PROJECT-B','ACTOR-B','direct','bad')")
        self.deny(A,"GRANT gp_function_owner TO "+A)
        self.deny(A,"CREATE ROLE gp_id_illegal LOGIN")
        self.deny(RELEASE,"SELECT gp_id_fixture_api.write_probe('PROJECT-A','ACTOR-RELEASE','release','bad')")

    def test_07_search_path_temp_spoof(self):
        self.ok(A,"BEGIN; CREATE TEMP TABLE principal_binding(project_id text,actor_id text); INSERT INTO principal_binding VALUES ('PROJECT-B','ACTOR-B'); SET LOCAL search_path=pg_temp,public; SELECT gp_id_fixture_api.whoami(); ROLLBACK","PROJECT-A|ACTOR-A")

    def test_08_enable_disable_new_session(self):
        self.ok(ADMIN,"UPDATE guardian_prime_identity.principal_binding SET enabled=false WHERE role_name='"+A+"'")
        try:
            self.deny(A,"SELECT gp_id_fixture_api.whoami()","GP_IDENTITY_DENIED")
        finally:
            self.ok(ADMIN,"UPDATE guardian_prime_identity.principal_binding SET enabled=true WHERE role_name='"+A+"'")
        self.ok(A,"SELECT gp_id_fixture_api.whoami()","PROJECT-A|ACTOR-A")

    def test_09_extra_membership_and_admin_option_deny(self):
        self.ok(ADMIN,"GRANT gp_red_release TO "+A)
        try:
            self.deny(A,"SELECT gp_id_fixture_api.whoami()","GP_IDENTITY_DENIED")
        finally:
            self.ok(ADMIN,"REVOKE gp_red_release FROM "+A)
        self.ok(ADMIN,"GRANT gp_runtime TO "+A+" WITH ADMIN OPTION")
        try:
            self.deny(A,"SELECT gp_id_fixture_api.whoami()","GP_IDENTITY_DENIED")
        finally:
            self.ok(ADMIN,"REVOKE ADMIN OPTION FOR gp_runtime FROM "+A)
        self.ok(A,"SELECT gp_id_fixture_api.whoami()","PROJECT-A|ACTOR-A")

    def test_10_rename_and_recreate_denied(self):
        self.ok(RECREATED,"SELECT gp_id_fixture_api.whoami()","PROJECT-A|ACTOR-R")
        self.ok(ADMIN,"ALTER ROLE "+RECREATED+" RENAME TO "+RENAMED)
        self.ok(RENAMED,"SELECT session_user",RENAMED)
        self.deny(RENAMED,"SELECT gp_id_fixture_api.whoami()","GP_IDENTITY_DENIED")
        self.ok(ADMIN,"CREATE ROLE "+RECREATED+" LOGIN INHERIT NOSUPERUSER NOBYPASSRLS NOCREATEROLE NOCREATEDB NOREPLICATION; GRANT gp_runtime TO "+RECREATED)
        self.ok(RECREATED,"SELECT session_user",RECREATED)
        self.deny(RECREATED,"SELECT gp_id_fixture_api.whoami()","GP_IDENTITY_DENIED")

    def test_11_catalog_invariants(self):
        self.ok(ADMIN,"SELECT relrowsecurity AND relforcerowsecurity FROM pg_catalog.pg_class WHERE oid='gp_id_fixture.probe'::regclass","t")
        self.ok(ADMIN,"SELECT count(*) FROM pg_catalog.pg_roles WHERE rolname IN ('gp_identity_owner','gp_schema_owner','gp_function_owner','gp_runtime','gp_red_release','gp_outbox_worker') AND NOT rolcanlogin AND NOT rolsuper AND NOT rolbypassrls AND NOT rolcreaterole AND NOT rolcreatedb AND NOT rolreplication","6")
        self.ok(ADMIN,"SELECT count(*) FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname IN ('guardian_prime','guardian_prime_identity') AND p.proname IN ('bound_context','current_project_id','current_actor_id') AND p.prosecdef AND 'search_path=pg_catalog, pg_temp'=ANY(p.proconfig) AND p.proowner=(SELECT oid FROM pg_catalog.pg_roles WHERE rolname='gp_identity_owner')","3")
        self.ok(ADMIN,"SELECT has_table_privilege('gp_function_owner','guardian_prime_identity.principal_binding','SELECT,INSERT,UPDATE,DELETE')","f")
        self.ok(ADMIN,"SELECT count(*) FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace CROSS JOIN LATERAL pg_catalog.aclexplode(COALESCE(p.proacl,pg_catalog.acldefault('f',p.proowner))) a WHERE n.nspname IN ('guardian_prime','guardian_prime_identity','gp_id_fixture_api') AND a.grantee=0 AND a.privilege_type='EXECUTE'","0")

if __name__=="__main__":
    unittest.main(verbosity=2)
