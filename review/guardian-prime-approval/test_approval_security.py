"""Isolated PostgreSQL 16 only. Review decisions, never actual publication."""
import hashlib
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
A,A2,B,ADMIN,RELEASE=identity.A,identity.A2,identity.B,identity.ADMIN,identity.RELEASE

def rec(n): return f"00000000-0000-4000-8000-{n:012d}"
def digest(s): return hashlib.sha256(s.encode()).hexdigest()

class ApprovalSecurity(unittest.TestCase):
    @classmethod
    def setUpClass(cls): identity.verify_cluster()

    def sql(self,role,sql):
        r=identity.query(role,sql)
        self.assertEqual(r.returncode,0,r.stderr)
        return r.stdout.strip()

    def js(self,role,sql):return json.loads(self.sql(role,sql))

    def deny(self,role,sql,state="42501"):
        r=identity.query(role,sql)
        self.assertNotEqual(r.returncode,0,sql)
        self.assertRegex(r.stderr,rf"\b{state}\b")

    @staticmethod
    def request_sql(n,key,h,seconds=86400):
        return f"SELECT guardian_prime_api.request_publication_approval('{key}','{rec(n)}','{h}',{seconds})"

    @staticmethod
    def decide_sql(req,key,h,decision="APPROVED"):
        return f"SELECT guardian_prime_api.decide_publication_approval('{key}','{req}','{h}','{decision}')"

    def request(self,n,key,h=None,seconds=86400,role=A):
        return self.js(role,self.request_sql(n,key,h or digest(key),seconds))

    def decide(self,r,key,decision="APPROVED",role=A2,h=None):
        return self.js(role,self.decide_sql(r["request_id"],key,h or r["package_digest"],decision))

    def count(self,n,project="PROJECT-A"):
        where=f"project_id='{project}' AND record_id='{rec(n)}'"
        return self.sql(ADMIN,f"SELECT (SELECT count(*) FROM guardian_prime.approval_request WHERE {where})||'|'||(SELECT count(*) FROM guardian_prime.approval_decision_record WHERE {where})")

    def test_01_request_replay_package_binding(self):
        r=self.request(201,"REQ201")
        self.assertEqual(r["code"],"APPROVAL_REQUESTED")
        self.assertEqual(self.request(201,"REQ201"),r)
        self.assertEqual(self.request(201,"REQ201",digest("wrong")),{"code":"IDEMPOTENCY_HASH_MISMATCH"})
        self.assertEqual(self.request(201,"REQ201DUP",r["package_digest"]),{"code":"APPROVAL_REQUEST_EXISTS"})
        self.assertEqual(self.count(201),"1|0")

    def test_02_independent_decisions_no_execution(self):
        r=self.request(202,"REQ202")
        self.assertEqual(self.decide(r,"WRONG202",h=digest("changed")),{"code":"APPROVAL_PACKAGE_MISMATCH"})
        result=self.decide(r,"DEC202")
        self.assertEqual(result,{"code":"APPROVAL_DECISION_RECORDED","request_id":r["request_id"],"decision":"APPROVED","package_digest":r["package_digest"],"execution_authorized":False})
        self.assertEqual(self.decide(r,"DEC202"),result)
        self.assertEqual(self.decide(r,"DEC202","DENIED"),{"code":"IDEMPOTENCY_HASH_MISMATCH"})
        self.assertEqual(self.decide(r,"OTHER202","DENIED"),{"code":"APPROVAL_ALREADY_DECIDED"})
        self.assertEqual(self.count(202),"1|1")
        self.assertEqual(self.sql(ADMIN,f"SELECT actor_id||'|'||appointment_reference FROM guardian_prime.approval_decision_record WHERE request_id='{r['request_id']}'"),"ACTOR-A2|FIXTURE-APPOINTMENT")
        r2=self.request(212,"REQ212")
        result2=self.decide(r2,"DEC212","DENIED")
        self.assertEqual(result2["decision"],"DENIED")
        self.assertFalse(result2["execution_authorized"])
        self.assertEqual(self.count(212),"1|1")

    def test_03_independence_same_actor_other_login(self):
        r=self.request(203,"REQ203")
        self.sql(ADMIN,"UPDATE guardian_prime_identity.principal_binding SET actor_id='ACTOR-A' WHERE role_name='gp_id_test_same_project'")
        try:
            self.assertEqual(self.decide(r,"SELF203"),{"code":"APPROVAL_INDEPENDENT_ACTOR_REQUIRED"})
            self.assertEqual(self.count(203),"1|0")
        finally:
            self.sql(ADMIN,"UPDATE guardian_prime_identity.principal_binding SET actor_id='ACTOR-A2' WHERE role_name='gp_id_test_same_project'")
        self.assertEqual(self.decide(r,"DEC203")["decision"],"APPROVED")

    def test_04_role_record_tenant_separation(self):
        self.deny(A2,self.request_sql(204,"NOA2",digest("no")))
        self.deny(B,self.request_sql(204,"NOB",digest("no")))
        self.deny(RELEASE,self.request_sql(204,"NOREL",digest("no")))
        r=self.request(204,"REQ204")
        self.deny(B,self.decide_sql(r["request_id"],"NOBDEC",r["package_digest"]))
        self.deny(A,self.decide_sql(r["request_id"],"NOADEC",r["package_digest"]))
        self.deny("gp_id_test_worker_a",self.decide_sql(r["request_id"],"NOWORK",r["package_digest"]))
        rb=self.request(201,"REQB201",role=B)
        self.deny(A2,self.decide_sql(rb["request_id"],"CROSS",rb["package_digest"]))
        self.assertEqual(self.count(201,"PROJECT-B"),"1|0")
        self.assertEqual(self.count(204),"1|0")

    def test_05_expiry_and_inactive_authority(self):
        r=self.request(205,"REQ205",seconds=1)
        deadline=time.monotonic()+5
        while self.sql(ADMIN,f"SELECT expires_at<=clock_timestamp() FROM guardian_prime.approval_request WHERE request_id='{r['request_id']}'")!="t":
            if time.monotonic()>deadline:self.fail("Expiry not observed")
            time.sleep(.05)
        self.assertEqual(self.decide(r,"EXP205"),{"code":"APPROVAL_EXPIRED"})
        self.assertEqual(self.count(205),"1|0")
        r2=self.request(206,"REQ206")
        set_clause=f" WHERE project_id='PROJECT-A' AND record_id='{rec(206)}' AND actor_id='ACTOR-A2'"
        self.sql(ADMIN,"UPDATE guardian_prime.approval_authority_assignment SET effective_at=clock_timestamp()+interval '1 hour'"+set_clause)
        try:self.deny(A2,self.decide_sql(r2["request_id"],"FUTURE206",r2["package_digest"]))
        finally:self.sql(ADMIN,"UPDATE guardian_prime.approval_authority_assignment SET effective_at=clock_timestamp()-interval '1 hour'"+set_clause)
        self.sql(ADMIN,"UPDATE guardian_prime.approval_authority_assignment SET expires_at=clock_timestamp()-interval '1 second'"+set_clause)
        try:self.deny(A2,self.decide_sql(r2["request_id"],"EXPASS206",r2["package_digest"]))
        finally:self.sql(ADMIN,"UPDATE guardian_prime.approval_authority_assignment SET expires_at=NULL"+set_clause)
        self.assertEqual(self.count(206),"1|0")

    def test_06_revoked_authority_denies_replay(self):
        r=self.request(207,"REQ207")
        d=self.decide(r,"DEC207")
        self.assertEqual(d["decision"],"APPROVED")
        where=f" WHERE project_id='PROJECT-A' AND record_id='{rec(207)}' AND actor_id='ACTOR-A2'"
        self.sql(ADMIN,"UPDATE guardian_prime.approval_authority_assignment SET active=false"+where)
        try:self.deny(A2,self.decide_sql(r["request_id"],"DEC207",r["package_digest"]))
        finally:self.sql(ADMIN,"UPDATE guardian_prime.approval_authority_assignment SET active=true"+where)
        self.assertEqual(self.count(207),"1|1")

    def test_07_rollback_and_command_atomicity(self):
        self.sql(A,"BEGIN; "+self.request_sql(208,"REQ208",digest("REQ208"))+"; ROLLBACK")
        self.assertEqual(self.count(208),"0|0")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.command_idempotency WHERE command_id='REQ208'"),"0")
        r=self.request(208,"REQ208")
        self.sql(A2,"BEGIN; "+self.decide_sql(r["request_id"],"DEC208",r["package_digest"])+"; ROLLBACK")
        self.assertEqual(self.count(208),"1|0")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.command_idempotency WHERE command_id='DEC208'"),"0")
        self.assertEqual(self.decide(r,"DEC208")["decision"],"APPROVED")

    def test_08_concurrent_decisions_single_winner(self):
        r=self.request(209,"REQ209")
        name=f"gp_ap_{os.environ['GP_TEST_RUN_ID']}_a"
        other=f"gp_ap_{os.environ['GP_TEST_RUN_ID']}_b"
        self.assertLessEqual(len(name),63);self.assertLessEqual(len(other),63)
        args=["psql","-X","-Atq","-w","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose","-h",identity.HOST,"-p","5432","-d","guardian_prime_test","-U",A2]
        first=subprocess.Popen(args,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=dict(os.environ,PGAPPNAME=name))
        second=None
        def wait(sql,expected):
            deadline=time.monotonic()+7
            while self.sql(ADMIN,sql)!=expected:
                if time.monotonic()>deadline:self.fail("Expected observed contention missing")
                time.sleep(.05)
        try:
            first.stdin.write("BEGIN;\n"+self.decide_sql(r["request_id"],"WIN209",r["package_digest"])+";\n");first.stdin.flush()
            wait(f"SELECT count(*) FROM pg_stat_activity WHERE application_name='{name}' AND state='idle in transaction'","1")
            second=subprocess.Popen(args+["-c",self.decide_sql(r["request_id"],"LOSE209",r["package_digest"],"DENIED")],
                                   stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=dict(os.environ,PGAPPNAME=other))
            wait(f"SELECT EXISTS(SELECT 1 FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE a.application_name='{name}' AND b.application_name='{other}')","t")
            first.stdin.write("COMMIT;\n");first.stdin.close();first.stdin=None
            oa,ea=first.communicate(timeout=12);ob,eb=second.communicate(timeout=12)
            self.assertEqual(first.returncode,0,ea);self.assertEqual(second.returncode,0,eb)
            self.assertEqual(json.loads(oa)["decision"],"APPROVED")
            self.assertEqual(json.loads(ob),{"code":"APPROVAL_ALREADY_DECIDED"})
            self.assertEqual(self.count(209),"1|1")
        finally:
            for p in (second,first):
                if p is not None and p.poll() is None:
                    p.terminate()
                    try:p.communicate(timeout=4)
                    except subprocess.TimeoutExpired:p.kill();p.communicate(timeout=4)

    def test_09_catalog_direct_privileges_no_delivery(self):
        for role in (A,A2,RELEASE,"gp_id_test_worker_a"):
            for sql in ("SELECT * FROM guardian_prime.approval_request","INSERT INTO guardian_prime.approval_request_grant VALUES('PROJECT-A','"+rec(210)+"','ACTOR-A')",
                        "UPDATE guardian_prime.approval_authority_assignment SET active=true","UPDATE guardian_prime.approval_request SET status='APPROVED'",
                        "DELETE FROM guardian_prime.approval_decision_record","TRUNCATE guardian_prime.approval_decision_record"):
                self.deny(role,sql)
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='guardian_prime' AND c.relname IN ('approval_request_grant','approval_authority_assignment','approval_request','approval_decision_record') AND c.relrowsecurity AND c.relforcerowsecurity"),"4")
        self.assertEqual(self.sql(ADMIN,"SELECT has_table_privilege('gp_function_owner','guardian_prime.approval_decision_record','UPDATE,DELETE,TRUNCATE')"),"f")
        self.assertEqual(self.sql(ADMIN,"SELECT has_any_column_privilege('gp_function_owner','guardian_prime.approval_decision_record','UPDATE')"),"f")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='guardian_prime_api' AND p.proname IN ('request_publication_approval','decide_publication_approval') AND p.prosecdef AND p.proowner=(SELECT oid FROM pg_roles WHERE rolname='gp_function_owner') AND 'search_path=pg_catalog, guardian_prime, pg_temp'=ANY(p.proconfig) AND NOT EXISTS(SELECT 1 FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE a.grantee=0 AND a.privilege_type='EXECUTE')"),"2")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.outbox_event WHERE record_id::text>='00000000-0000-4000-8000-000000000201'"),"0")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.compliance_record WHERE record_id::text>='00000000-0000-4000-8000-000000000201' AND status<>'CLEAR'"),"0")

    def test_10_bad_inputs(self):
        self.deny(A,self.request_sql(210,"BAD", "not-a-digest"),"22023")
        self.deny(A,self.request_sql(210,"BAD", digest("bad"),0),"22023")
        self.deny(A2,"SELECT guardian_prime_api.decide_publication_approval('BAD',NULL,NULL,'APPROVED')","22023")
        self.assertEqual(self.count(210),"0|0")

if __name__=="__main__":unittest.main(verbosity=2)
