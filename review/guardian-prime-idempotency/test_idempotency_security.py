"""Review-only integration suite; real PostgreSQL, never public/production."""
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

class IdempotencySecurity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        identity.verify_cluster()

    def sql(self,role,sql):
        r=identity.query(role,sql)
        self.assertEqual(r.returncode,0,r.stderr)
        return r.stdout.strip()

    def json(self,role,sql):
        return json.loads(self.sql(role,sql))

    def deny(self,role,sql,state,message=None):
        r=identity.query(role,sql)
        self.assertNotEqual(r.returncode,0,sql)
        self.assertRegex(r.stderr,rf"\b{state}\b")
        if message:self.assertIn(message,r.stderr)

    def execute(self,role,key,h="HASH-A",outcome="COMPLETED"):
        return self.json(role,f"SELECT gp_id_fixture_api.idem_execute('TEST','{key}','{h}','{outcome}')")

    def result(self,role,key,h="HASH-A"):
        return self.json(role,f"SELECT gp_id_fixture_api.idem_result('TEST','{key}','{h}')")

    def counts(self,key,project="PROJECT-A"):
        return self.sql(ADMIN,f"""SELECT
            (SELECT count(*) FROM guardian_prime.command_idempotency WHERE command_id='{key}' AND project_id='{project}')||'|'||
            (SELECT count(*) FROM gp_id_fixture.command_effect WHERE command_id='{key}' AND project_id='{project}')""")

    def test_01_exact_replay_and_mismatch(self):
        new=self.execute(A,"BASIC")
        self.assertEqual(new["disposition"],"NEW")
        persisted=self.result(A,"BASIC")
        self.assertEqual(persisted["state"],"COMPLETED")
        self.assertEqual(persisted["result_payload"],{"allowed":True})
        self.assertEqual(self.execute(A,"BASIC"),persisted)
        mismatch=self.execute(A,"BASIC","HASH-B")
        self.assertEqual(mismatch["disposition"],"HASH_MISMATCH")
        for key in ("idempotency_id","state","result_payload"):self.assertIsNone(mismatch[key])
        self.assertEqual(self.result(A,"BASIC","HASH-B"),mismatch)
        self.assertEqual(self.counts("BASIC"),"1|1")
        self.assertEqual(self.sql(ADMIN,"SELECT replay_count FROM guardian_prime.command_idempotency WHERE command_id='BASIC'"),"1")

    def test_02_null_blank_and_unknown_result(self):
        for inp in ("NULL","''","'   '"):
            with self.subTest(inp=inp):
                self.deny(A,f"SELECT gp_id_fixture_api.idem_result('TEST','UNCLAIMED',{inp})","22023","INVALID_IDEMPOTENCY_ARGUMENTS")
                self.deny(A,f"SELECT gp_id_fixture_api.idem_claim('TEST','UNCLAIMED',{inp})","22023","INVALID_IDEMPOTENCY_ARGUMENTS")
        self.assertEqual(self.result(A,"UNCLAIMED")["disposition"],"NEW")
        self.assertEqual(self.counts("UNCLAIMED"),"0|0")

    def test_03_rollback_and_unexpected_failure(self):
        self.sql(A,"BEGIN; SELECT gp_id_fixture_api.idem_execute('TEST','ROLLBACK','HASH-A'); ROLLBACK")
        self.assertEqual(self.counts("ROLLBACK"),"0|0")
        self.assertEqual(self.execute(A,"ROLLBACK")["disposition"],"NEW")
        self.assertEqual(self.counts("ROLLBACK"),"1|1")
        self.deny(A,"SELECT gp_id_fixture_api.idem_execute('TEST','UNEXPECTED','HASH-A','BOGUS')","P0001","FIXTURE_UNEXPECTED_FAILURE")
        self.assertEqual(self.counts("UNEXPECTED"),"0|0")

    def test_04_unfinished_commit_denied(self):
        self.deny(A,"SELECT gp_id_fixture_api.idem_claim('TEST','UNFINISHED','HASH-A')","55000","GP_COMMAND_UNFINISHED")
        self.assertEqual(self.counts("UNFINISHED"),"0|0")
        self.assertEqual(self.execute(A,"UNFINISHED")["disposition"],"NEW")

    def test_05_actor_and_tenant_boundaries(self):
        uid=self.execute(A,"TENANT")["idempotency_id"]
        self.assertEqual(self.result(B,"TENANT")["disposition"],"NEW")
        self.assertEqual(self.execute(B,"TENANT","HASH-B")["disposition"],"NEW")
        self.assertEqual(self.result(B,"TENANT","HASH-B")["result_payload"],{"allowed":True})
        self.assertEqual(self.counts("TENANT","PROJECT-A"),"1|1")
        self.assertEqual(self.counts("TENANT","PROJECT-B"),"1|1")
        self.deny(A2,"SELECT gp_id_fixture_api.idem_result('TEST','TENANT','HASH-A')","42501","GP_COMMAND_ACCESS_DENIED")
        self.deny(A2,"SELECT gp_id_fixture_api.idem_execute('TEST','TENANT','HASH-A')","42501","GP_COMMAND_ACCESS_DENIED")
        self.deny(A2,f"SELECT gp_id_fixture_api.idem_complete_again('{uid}')","55000","GP_COMMAND_INVALID_STATE")
        self.deny(B,f"SELECT gp_id_fixture_api.idem_complete_again('{uid}')","55000","GP_COMMAND_INVALID_STATE")

    def test_06_denied_and_failed_terminal(self):
        for key,state in (("DENIAL","DENIED"),("FAILURE","FAILED")):
            self.assertEqual(self.execute(A,key,outcome=state)["disposition"],"NEW")
            res=self.result(A,key)
            self.assertEqual(res["state"],state)
            self.assertEqual(res["result_payload"],{"allowed":False})
            self.assertEqual(self.execute(A,key),res)
            self.assertEqual(self.counts(key),"1|0")

    def test_07_privileges_and_immutable_result(self):
        result=self.execute(A,"IMMUTABLE")
        uid=result["idempotency_id"]
        self.deny(A,f"SELECT gp_id_fixture_api.idem_complete_again('{uid}')","55000","GP_COMMAND_INVALID_STATE")
        self.deny(A,f"SELECT gp_id_fixture_api.idem_mutate_terminal('{uid}')","55000","GP_COMMAND_TERMINAL_IMMUTABLE")
        self.assertEqual(self.result(A,"IMMUTABLE")["result_code"],"READY")
        self.deny(A,"SELECT * FROM guardian_prime.command_idempotency","42501")
        self.deny(A,"SELECT guardian_prime_api.claim_command('TEST','RAW','HASH-A')","42501")
        self.deny(RELEASE,"SELECT gp_id_fixture_api.idem_execute('TEST','RAW','HASH-A')","42501")
        self.assertEqual(self.sql(ADMIN,"SELECT relrowsecurity AND relforcerowsecurity FROM pg_catalog.pg_class WHERE oid='guardian_prime.command_idempotency'::regclass"),"t")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace CROSS JOIN LATERAL pg_catalog.aclexplode(COALESCE(p.proacl,pg_catalog.acldefault('f',p.proowner))) a WHERE n.nspname='guardian_prime_api' AND a.grantee=0 AND a.privilege_type='EXECUTE'"),"0")

    def test_08_isolation_and_target_changes(self):
        self.deny(A,"BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT gp_id_fixture_api.idem_execute('TEST','ISOLATION','HASH-A'); COMMIT","0A000","GP_COMMAND_READ_COMMITTED_REQUIRED")
        self.assertEqual(self.counts("ISOLATION"),"0|0")
        self.sql(A,"BEGIN; SELECT gp_id_fixture_api.idem_complete_again((gp_id_fixture_api.idem_claim('TEST','TARGET','HASH-A','TYPE','ONE')->>'idempotency_id')::uuid); COMMIT")
        mismatch=self.json(A,"SELECT gp_id_fixture_api.idem_claim('TEST','TARGET','HASH-A','TYPE','TWO')")
        self.assertEqual(mismatch["disposition"],"HASH_MISMATCH")
        self.assertIsNone(mismatch["result_payload"])

    def psql_args(self):
        return ["psql","-X","-Atq","-w","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose",
                "-h",identity.HOST,"-p","5432","-d","guardian_prime_test","-U",A]

    def wait(self,sql,expected,timeout=8):
        until=time.monotonic()+timeout
        while time.monotonic()<until:
            if self.sql(ADMIN,sql)==expected:return
            time.sleep(.05)
        self.fail("Required database state not observed: "+sql)

    def concurrent(self,key,second_hash,rollback):
        # The run-scoped labels are bounded to PostgreSQL's 63-byte name.
        run=os.environ["GP_TEST_RUN_ID"]
        name_a=f"gp_idem_{run}_{key.lower()}_a"
        name_b=f"gp_idem_{run}_{key.lower()}_b"
        self.assertLessEqual(max(len(name_a),len(name_b)),63)
        def env(name):return dict(os.environ,PGAPPNAME=name)
        sql_a=f"SELECT gp_id_fixture_api.idem_execute('TEST','{key}','HASH-A');"
        sql_b=f"SELECT gp_id_fixture_api.idem_execute('TEST','{key}','{second_hash}');"
        first=subprocess.Popen(self.psql_args(),stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE,text=True,env=env(name_a))
        second=None
        try:
            first.stdin.write("BEGIN;\n"+sql_a+"\n");first.stdin.flush()
            self.wait(f"SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE application_name='{name_a}' AND state='idle in transaction'","1")
            second=subprocess.Popen(self.psql_args()+["-c",sql_b],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=env(name_b))
            self.wait(f"SELECT EXISTS(SELECT 1 FROM pg_catalog.pg_stat_activity b JOIN pg_catalog.pg_stat_activity a ON a.pid=ANY(pg_catalog.pg_blocking_pids(b.pid)) WHERE a.application_name='{name_a}' AND b.application_name='{name_b}')","t")
            # Release the observed blocking lock, not an assumed sleep window.
            first.stdin.write("ROLLBACK;\n" if rollback else "COMMIT;\n")
            first.stdin.close();first.stdin=None
            out_a,err_a=first.communicate(timeout=12)
            self.assertEqual(first.returncode,0,err_a)
            out_b,err_b=second.communicate(timeout=12)
            self.assertEqual(second.returncode,0,err_b)
            self.assertEqual(json.loads(out_a.strip())["disposition"],"NEW")
            result=json.loads(out_b.strip())
            expected="NEW" if rollback else ("REPLAY" if second_hash=="HASH-A" else "HASH_MISMATCH")
            self.assertEqual(result["disposition"],expected)
            self.assertEqual(self.counts(key),"1|1")
            if expected=="HASH_MISMATCH":self.assertIsNone(result["result_payload"])
            self.assertEqual(self.result(A,key,second_hash if rollback else "HASH-A")["result_payload"],{"allowed":True})
        finally:
            for child in (second,first):
                if child is not None and child.poll() is None:
                    child.terminate()
                    try:child.communicate(timeout=4)
                    except subprocess.TimeoutExpired:
                        child.kill();child.communicate(timeout=4)
            self.wait(f"SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE application_name IN ('{name_a}','{name_b}')","0")

    def test_09_concurrent_same_hash(self):
        self.concurrent("C1","HASH-A",False)

    def test_10_concurrent_mismatch(self):
        self.concurrent("C2","HASH-B",False)

    def test_11_concurrent_rollback_waiter(self):
        self.concurrent("C3","HASH-B",True)

if __name__=="__main__":
    unittest.main(verbosity=2)
