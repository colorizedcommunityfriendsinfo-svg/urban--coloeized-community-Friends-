"""Review-only integration suite. All assertions require the private PG16 runner."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import time
import unittest

HERE=Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location("identity",HERE.parent/"guardian-prime-identity/test_identity_security.py")
identity=importlib.util.module_from_spec(spec)
spec.loader.exec_module(identity)
A,B,A2,ADMIN,RELEASE=identity.A,identity.B,identity.A2,identity.ADMIN,identity.RELEASE

def rec(n):
    return f"00000000-0000-4000-8000-{n:012d}"

class RedSecurity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        identity.verify_cluster()

    def sql(self,role,sql):
        r=identity.query(role,sql)
        self.assertEqual(r.returncode,0,r.stderr)
        return r.stdout.strip()

    def deny(self,role,sql,state="42501",message=None):
        r=identity.query(role,sql)
        self.assertNotEqual(r.returncode,0,sql)
        self.assertRegex(r.stderr,rf"\b{state}\b")
        if message:self.assertIn(message,r.stderr)

    def command(self,role,method,key,n,incident=None):
        return json.loads(self.sql(role,self.statement(method,key,n,incident)))

    @staticmethod
    def statement(method,key,n,incident=None):
        extra=f",'{incident}'::uuid" if incident is not None else ""
        return f"SELECT guardian_prime_api.{method}('{key}','{rec(n)}'::uuid{extra})"

    def activate(self,n,key=None,role=A):
        v=self.command(role,"activate_red",key or f"ACT{n}",n)
        self.assertEqual(v["code"],"RED_ACTIVATED")
        return v

    def counts(self,n,project="PROJECT-A"):
        predicates=f"project_id='{project}' AND record_id='{rec(n)}'::uuid"
        return self.sql(ADMIN,f"""SELECT
        (SELECT status FROM guardian_prime.compliance_record WHERE {predicates})||'|'||
        (SELECT count(*) FROM guardian_prime.red_incident WHERE {predicates} AND released_at IS NULL)||'|'||
        (SELECT count(*) FROM guardian_prime.red_incident WHERE {predicates})||'|'||
        (SELECT count(*) FROM guardian_prime.legal_hold WHERE {predicates})||'|'||
        (SELECT count(*) FROM guardian_prime.status_transition_audit WHERE {predicates})""")

    def test_01_activate_replay_and_independent_release(self):
        first=self.activate(1)
        self.assertEqual(self.command(A,"activate_red","ACT1",1),first)
        self.assertEqual(self.counts(1),"RED|1|1|0|1")
        released=self.command(RELEASE,"release_red","REL1",1,first["incident_id"])
        self.assertEqual(released["code"],"RED_RELEASED")
        self.assertEqual(self.command(RELEASE,"release_red","REL1",1,first["incident_id"]),released)
        self.assertEqual(self.counts(1),"CLEAR|0|1|0|2")
        self.assertEqual(self.sql(ADMIN,f"SELECT activated_by||'|'||released_by FROM guardian_prime.red_incident WHERE project_id='PROJECT-A' AND record_id='{rec(1)}'"),"ACTOR-A|ACTOR-RELEASE")

    def test_02_hold_blocks_release_and_denial_replays(self):
        first=self.activate(2)
        hold=self.command(A,"place_hold","HOLD2",2)
        self.assertEqual(hold["code"],"HOLD_PLACED")
        self.assertEqual(self.command(A,"place_hold","HOLD2",2),hold)
        denied=self.command(RELEASE,"release_red","REL2",2,first["incident_id"])
        self.assertEqual(denied,{"code":"RED_RELEASE_HELD"})
        self.assertEqual(self.command(RELEASE,"release_red","REL2",2,first["incident_id"]),denied)
        self.assertEqual(self.counts(2),"RED|1|1|1|2")
        self.assertEqual(self.sql(ADMIN,"SELECT state FROM guardian_prime.command_idempotency WHERE operation='RELEASE_RED' AND command_id='REL2'"),"DENIED")

    def test_03_same_actor_different_login(self):
        first=self.activate(3)
        self.sql(ADMIN,"UPDATE guardian_prime_identity.principal_binding SET actor_id='ACTOR-A' WHERE role_name='gp_id_test_release'")
        try:
            self.assertEqual(self.command(RELEASE,"release_red","SELF3",3,first["incident_id"]),{"code":"RED_INDEPENDENT_ACTOR_REQUIRED"})
            self.assertEqual(self.counts(3),"RED|1|1|0|1")
        finally:
            self.sql(ADMIN,"UPDATE guardian_prime_identity.principal_binding SET actor_id='ACTOR-RELEASE' WHERE role_name='gp_id_test_release'")
        self.assertEqual(self.command(RELEASE,"release_red","REL3",3,first["incident_id"])["code"],"RED_RELEASED")

    def test_04_role_and_per_record_permissions(self):
        for role,sql in [
            (A2,self.statement("activate_red","NOA2",4)),
            (B,self.statement("activate_red","NOB",4)),
            (A,self.statement("activate_red","NO16",16)),
            (RELEASE,self.statement("activate_red","NOREL",4)),
            (A,self.statement("release_red","NORUNTIME",4,rec(4))),
            (RELEASE,self.statement("place_hold","NOHOLD",4))]:
            self.deny(role,sql)
        self.assertEqual(self.counts(4),"CLEAR|0|0|0|0")
        # Same record ID in another tenant is independent.
        self.activate(14,"B-ACT14",B)
        self.assertEqual(self.counts(14,"PROJECT-B"),"RED|1|1|0|1")
        self.assertEqual(self.counts(14),"CLEAR|0|0|0|0")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.command_idempotency WHERE command_id IN ('NOA2','NOB','NO16','NOREL','NORUNTIME','NOHOLD')"),"0")

    def test_05_computed_hash_and_stale_incident(self):
        first=self.activate(5)
        self.assertEqual(self.command(A,"activate_red","ACT5",6),{"code":"IDEMPOTENCY_HASH_MISMATCH"})
        self.assertEqual(self.counts(6),"CLEAR|0|0|0|0")
        self.assertEqual(self.command(RELEASE,"release_red","REL5",5,first["incident_id"])["code"],"RED_RELEASED")
        second=self.activate(5,"ACT5NEW")
        self.assertNotEqual(first["incident_id"],second["incident_id"])
        self.assertEqual(self.command(RELEASE,"release_red","REL5",5,second["incident_id"]),{"code":"IDEMPOTENCY_HASH_MISMATCH"})
        self.assertEqual(self.command(RELEASE,"release_red","STALE5",5,first["incident_id"]),{"code":"RED_INCIDENT_NOT_CURRENT"})
        self.assertEqual(self.counts(5),"RED|1|2|0|3")

    def test_06_rollback_atomicity(self):
        self.sql(A,"BEGIN; "+self.statement("activate_red","RB7",7)+"; ROLLBACK")
        self.assertEqual(self.counts(7),"CLEAR|0|0|0|0")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.command_idempotency WHERE command_id='RB7'"),"0")
        first=self.activate(7,"RB7")
        self.sql(RELEASE,"BEGIN; "+self.statement("release_red","RBR7",7,first["incident_id"])+"; ROLLBACK")
        self.assertEqual(self.counts(7),"RED|1|1|0|1")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.command_idempotency WHERE command_id='RBR7'"),"0")
        self.assertEqual(self.command(RELEASE,"release_red","RBR7",7,first["incident_id"])["code"],"RED_RELEASED")
        self.assertEqual(self.counts(7),"CLEAR|0|1|0|2")

    def test_07_no_raw_or_direct_access(self):
        for role in (A,RELEASE):
            for sql in ("SELECT * FROM guardian_prime.red_incident",
                        "UPDATE guardian_prime.compliance_record SET status='CLEAR'",
                        "DELETE FROM guardian_prime.legal_hold",
                        "TRUNCATE guardian_prime.status_transition_audit",
                        "UPDATE guardian_prime.record_permission SET can_release=true",
                        "SELECT guardian_prime_api.red_control('ACTIVATE_RED','RAW',NULL,NULL)",
                        "SELECT guardian_prime_api.claim_command('ACTIVATE_RED','RAW','forged')"):
                self.deny(role,sql)
        # Verify column-level grants as well as table grants.
        for role in ("gp_function_owner","gp_runtime","gp_red_release","gp_outbox_worker"):
            for priv in ("UPDATE","DELETE","TRUNCATE"):
                self.assertEqual(self.sql(ADMIN,f"SELECT has_table_privilege('{role}','guardian_prime.status_transition_audit','{priv}')"),"f")
            self.assertEqual(self.sql(ADMIN,f"SELECT has_any_column_privilege('{role}','guardian_prime.status_transition_audit','UPDATE')"),"f")
        for role in ("gp_runtime","gp_red_release","gp_outbox_worker"):
            for table in ("compliance_record","red_incident","legal_hold","record_permission"):
                self.assertEqual(self.sql(ADMIN,f"SELECT has_any_column_privilege('{role}','guardian_prime.{table}','INSERT,UPDATE')"),"f")
                self.assertEqual(self.sql(ADMIN,f"SELECT has_table_privilege('{role}','guardian_prime.{table}','DELETE,TRUNCATE')"),"f")

    def test_08_revoked_permission_denies_even_replay(self):
        self.activate(8)
        self.sql(ADMIN,f"UPDATE guardian_prime.record_permission SET can_activate=false WHERE project_id='PROJECT-A' AND actor_id='ACTOR-A' AND record_id='{rec(8)}'")
        try:
            self.deny(A,self.statement("activate_red","ACT8",8),message="GP_RECORD_ACCESS_DENIED")
        finally:
            self.sql(ADMIN,f"UPDATE guardian_prime.record_permission SET can_activate=true WHERE project_id='PROJECT-A' AND actor_id='ACTOR-A' AND record_id='{rec(8)}'")
        self.assertEqual(self.counts(8),"RED|1|1|0|1")

    def test_09_invalid_arguments_and_spoof(self):
        self.deny(A,"SELECT guardian_prime_api.activate_red('NULL',NULL)","22023","GP_RED_INVALID_ARGUMENT")
        self.deny(A,"SELECT guardian_prime_api.activate_red('', '"+rec(9)+"')","22023")
        self.deny(RELEASE,"SELECT guardian_prime_api.release_red('NULLREL','"+rec(9)+"',NULL)","22023")
        result=self.sql(A,"BEGIN; CREATE TEMP TABLE record_permission(can_activate boolean); INSERT INTO record_permission VALUES(true); SET LOCAL search_path=pg_temp,public; SET LOCAL app.actor_id='ACTOR-RELEASE'; "+self.statement("activate_red","SPOOF9",9)+"; ROLLBACK")
        self.assertEqual(json.loads(result)["code"],"RED_ACTIVATED")
        self.assertEqual(self.counts(9),"CLEAR|0|0|0|0")

    def test_10_catalog_and_unique_active(self):
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='guardian_prime' AND c.relname IN ('compliance_record','record_permission','red_incident','legal_hold','status_transition_audit') AND c.relrowsecurity AND c.relforcerowsecurity"),"5")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_roles r ON r.oid=p.proowner WHERE n.nspname='guardian_prime_api' AND p.proname IN ('red_control','activate_red','release_red','place_hold') AND p.prosecdef AND r.rolname='gp_function_owner' AND 'search_path=pg_catalog, guardian_prime, pg_temp'=ANY(p.proconfig) AND NOT EXISTS(SELECT 1 FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE a.grantee=0 AND a.privilege_type='EXECUTE')"),"4")
        self.activate(10)
        self.deny(ADMIN,f"INSERT INTO guardian_prime.red_incident(project_id,record_id,activated_by) VALUES('PROJECT-A','{rec(10)}','ACTOR-A2')","23505","ux_one_active_red_per_record")
        self.assertEqual(self.counts(10),"RED|1|1|0|1")

    def wait(self,sql,expected,timeout=8):
        deadline=time.monotonic()+timeout
        while time.monotonic()<deadline:
            if self.sql(ADMIN,sql)==expected:return
            time.sleep(.05)
        self.fail("Observed lock/state missing: "+sql)

    @staticmethod
    def psql_args(role):
        return ["psql","-X","-Atq","-w","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose",
                "-h",identity.HOST,"-p","5432","-d","guardian_prime_test","-U",role]

    def concurrent(self,label,sql_a,sql_b,role_b,rollback=False):
        tag=f"gp_red_{os.environ['GP_TEST_RUN_ID']}_{label}"
        a,b=tag+"_a",tag+"_b"
        self.assertLessEqual(max(len(a),len(b)),63)
        first=subprocess.Popen(self.psql_args(A),stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=dict(os.environ,PGAPPNAME=a))
        second=None
        try:
            first.stdin.write("BEGIN;\n"+sql_a+";\n");first.stdin.flush()
            self.wait(f"SELECT count(*) FROM pg_stat_activity WHERE application_name='{a}' AND state='idle in transaction'","1")
            second=subprocess.Popen(self.psql_args(role_b)+["-c",sql_b],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=dict(os.environ,PGAPPNAME=b))
            self.wait(f"SELECT EXISTS(SELECT 1 FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE a.application_name='{a}' AND b.application_name='{b}')","t")
            first.stdin.write("ROLLBACK;\n" if rollback else "COMMIT;\n");first.stdin.close();first.stdin=None
            oa,ea=first.communicate(timeout=12);ob,eb=second.communicate(timeout=12)
            self.assertEqual(first.returncode,0,ea);self.assertEqual(second.returncode,0,eb)
            return json.loads(oa.strip()),json.loads(ob.strip())
        finally:
            for p in (first,second):
                if p is not None and p.poll() is None:
                    p.terminate()
                    try:p.communicate(timeout=4)
                    except subprocess.TimeoutExpired:p.kill();p.communicate(timeout=4)
            self.wait(f"SELECT count(*) FROM pg_stat_activity WHERE application_name IN ('{a}','{b}')","0")

    def test_11_concurrent_activation_distinct_commands(self):
        first,second=self.concurrent("a11",self.statement("activate_red","WIN11",11),self.statement("activate_red","LOSE11",11),A)
        self.assertEqual(first["code"],"RED_ACTIVATED")
        self.assertEqual(second,{"code":"RED_ALREADY_ACTIVE"})
        self.assertEqual(self.counts(11),"RED|1|1|0|1")

    def test_12_concurrent_hold_wins_against_release(self):
        active=self.activate(12)
        first,second=self.concurrent("h12",self.statement("place_hold","HOLD12",12),self.statement("release_red","REL12",12,active["incident_id"]),RELEASE)
        self.assertEqual(first["code"],"HOLD_PLACED")
        self.assertEqual(second,{"code":"RED_RELEASE_HELD"})
        self.assertEqual(self.counts(12),"RED|1|1|1|2")

    def test_13_concurrent_hold_rolls_back_release_succeeds(self):
        active=self.activate(13)
        first,second=self.concurrent("h13",self.statement("place_hold","HOLD13",13),self.statement("release_red","REL13",13,active["incident_id"]),RELEASE,rollback=True)
        self.assertEqual(first["code"],"HOLD_PLACED")
        self.assertEqual(second["code"],"RED_RELEASED")
        self.assertEqual(self.counts(13),"CLEAR|0|1|0|2")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.command_idempotency WHERE command_id='HOLD13'"),"0")

if __name__=="__main__":
    unittest.main(verbosity=2)
