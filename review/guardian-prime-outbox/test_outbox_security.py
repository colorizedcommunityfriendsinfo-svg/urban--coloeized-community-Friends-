"""Only real isolated PostgreSQL 16. No external network or delivery side effect."""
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
A,B,ADMIN,RELEASE=identity.A,identity.B,identity.ADMIN,identity.RELEASE
WA,WA2,WB="gp_id_test_worker_a","gp_id_test_worker_a2","gp_id_test_worker_b"

def rec(n): return f"00000000-0000-4000-8000-{n:012d}"

class OutboxSecurity(unittest.TestCase):
    @classmethod
    def setUpClass(cls): identity.verify_cluster()

    def sql(self,role,sql):
        r=identity.query(role,sql)
        self.assertEqual(r.returncode,0,r.stderr)
        return r.stdout.strip()

    def js(self,role,sql): return json.loads(self.sql(role,sql))

    def deny(self,role,sql,state="42501"):
        r=identity.query(role,sql)
        self.assertNotEqual(r.returncode,0,sql)
        self.assertRegex(r.stderr,rf"\b{state}\b")

    def activate(self,n,key,role=A):
        return self.js(role,f"SELECT guardian_prime_api.activate_red('{key}','{rec(n)}')")

    def claim(self,role=WA,seconds=60):
        return self.js(role,f"SELECT guardian_prime_api.claim_outbox_event({seconds})")

    def ack(self,event,role=WA):
        return self.js(role,f"SELECT guardian_prime_api.ack_outbox_event('{event['event_id']}','{event['lease_token']}')")

    def verify_ack(self,event,role=WA):
        expect={"code":"ACKED","event_id":event["event_id"]}
        self.assertEqual(self.ack(event,role),expect)
        self.assertEqual(self.ack(event,role),expect)

    def count(self,n,project="PROJECT-A"):
        return self.sql(ADMIN,f"SELECT count(*) FROM guardian_prime.outbox_event WHERE project_id='{project}' AND record_id='{rec(n)}'")

    def test_01_atomic_enqueue_replay_and_rollback(self):
        self.assertEqual(self.claim(),{"code":"EMPTY"})
        r=self.activate(101,"OUT-A101")
        self.assertEqual(r["code"],"RED_ACTIVATED")
        self.assertEqual(self.activate(101,"OUT-A101"),r)
        self.assertEqual(self.activate(101,"OUT-OTHER101"),{"code":"RED_ALREADY_ACTIVE"})
        self.assertEqual(self.count(101),"1")
        self.sql(A,f"BEGIN; SELECT guardian_prime_api.activate_red('OUT-RB102','{rec(102)}'); ROLLBACK")
        self.assertEqual(self.count(102),"0")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM guardian_prime.command_idempotency WHERE command_id='OUT-RB102'"),"0")
        e=self.claim()
        self.assertEqual(e["payload"]["record_id"],rec(101))
        self.assertEqual(e["payload"]["event_type"],"RED_ACTIVATED")
        self.assertEqual(e["payload"]["incident_id"],r["incident_id"])
        self.verify_ack(e)
        self.assertEqual(self.claim(),{"code":"EMPTY"})

    def test_02_tenant_visibility_and_capability(self):
        self.activate(101,"OUT-B101",B)
        self.assertEqual(self.claim(WA),{"code":"EMPTY"})
        e=self.claim(WB)
        self.assertEqual(e["payload"]["record_id"],rec(101))
        self.assertEqual(self.ack(e,WA),{"code":"ACK_DENIED"})
        self.verify_ack(e,WB)

    def test_03_expired_lease_and_token_replacement(self):
        self.activate(103,"OUT-A103")
        first=self.claim(WA,1)
        self.assertEqual(first["code"],"LEASED")
        self.assertEqual(self.ack(first,WA2),{"code":"ACK_DENIED"})
        # Poll database time without mutating the delivery lease.
        deadline=time.monotonic()+5
        while self.sql(ADMIN,f"SELECT lease_until<=clock_timestamp() FROM guardian_prime.outbox_event WHERE event_id='{first['event_id']}'")!="t":
            if time.monotonic()>deadline:self.fail("Lease did not expire")
            time.sleep(.05)
        self.assertEqual(self.ack(first),{"code":"ACK_DENIED"})
        second=self.claim(WA2)
        self.assertEqual(first["event_id"],second["event_id"])
        self.assertNotEqual(first["lease_token"],second["lease_token"])
        self.assertEqual(second["attempt_count"],2)
        self.assertEqual(self.ack(first),{"code":"ACK_DENIED"})
        self.verify_ack(second,WA2)

    def test_04_hold_denial_has_no_delivery_event(self):
        a=self.activate(104,"OUT-A104")
        h=self.js(A,f"SELECT guardian_prime_api.place_hold('OUT-H104','{rec(104)}')")
        self.assertEqual(h["code"],"HOLD_PLACED")
        denied=self.js(RELEASE,f"SELECT guardian_prime_api.release_red('OUT-R104','{rec(104)}','{a['incident_id']}')")
        self.assertEqual(denied,{"code":"RED_RELEASE_HELD"})
        self.assertEqual(self.count(104),"2")
        events=[self.claim(),self.claim()]
        self.assertEqual({e["payload"]["event_type"] for e in events},{"RED_ACTIVATED","HOLD_PLACED"})
        for e in events:self.verify_ack(e)

    def test_05_concurrent_workers_skip_locked(self):
        self.activate(105,"OUT-A105")
        self.activate(106,"OUT-A106")
        name=f"gp_ob_{os.environ['GP_TEST_RUN_ID']}_claim"
        self.assertLessEqual(len(name),63)
        args=["psql","-X","-Atq","-w","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose","-h",identity.HOST,
              "-p","5432","-d","guardian_prime_test","-U",WA]
        p=subprocess.Popen(args,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=dict(os.environ,PGAPPNAME=name))
        try:
            p.stdin.write("BEGIN;\nSELECT guardian_prime_api.claim_outbox_event(60);\n");p.stdin.flush()
            deadline=time.monotonic()+7
            while self.sql(ADMIN,f"SELECT count(*) FROM pg_stat_activity WHERE application_name='{name}' AND state='idle in transaction'")!="1":
                if time.monotonic()>deadline:self.fail("First claim did not lock")
                time.sleep(.05)
            # Second must complete while first remains in transaction.
            second=self.claim(WA2)
            self.assertEqual(second["code"],"LEASED")
            self.assertEqual(self.sql(ADMIN,f"SELECT count(*) FROM pg_stat_activity WHERE application_name='{name}' AND state='idle in transaction'"),"1")
            p.stdin.write("COMMIT;\n");p.stdin.close();p.stdin=None
            out,err=p.communicate(timeout=12); self.assertEqual(p.returncode,0,err)
            first=json.loads(out.strip())
            self.assertEqual({first["payload"]["record_id"],second["payload"]["record_id"]},{rec(105),rec(106)})
            self.assertNotEqual(first["event_id"],second["event_id"])
            self.verify_ack(first);self.verify_ack(second,WA2)
        finally:
            if p.poll() is None:
                p.terminate()
                try:p.communicate(timeout=4)
                except subprocess.TimeoutExpired:p.kill();p.communicate(timeout=4)

    def test_06_claim_and_ack_rollback(self):
        self.activate(107,"OUT-A107")
        prior=self.js(WA,"BEGIN; SELECT guardian_prime_api.claim_outbox_event(60); ROLLBACK")
        e=self.claim()
        self.assertEqual(e["event_id"],prior["event_id"])
        self.assertNotEqual(e["lease_token"],prior["lease_token"])
        self.assertEqual(e["attempt_count"],1)
        self.js(WA,f"BEGIN; SELECT guardian_prime_api.ack_outbox_event('{e['event_id']}','{e['lease_token']}'); ROLLBACK")
        self.assertEqual(self.sql(ADMIN,f"SELECT state FROM guardian_prime.outbox_event WHERE event_id='{e['event_id']}'"),"LEASED")
        self.verify_ack(e)

    def test_07_acl_and_catalog(self):
        self.deny(A,"SELECT guardian_prime_api.claim_outbox_event(60)")
        self.deny(RELEASE,"SELECT guardian_prime_api.claim_outbox_event(60)")
        for sql in ("SELECT * FROM guardian_prime.outbox_event","UPDATE guardian_prime.outbox_event SET state='ACKED'",
                    "DELETE FROM guardian_prime.outbox_event","TRUNCATE guardian_prime.outbox_event",
                    f"SELECT guardian_prime_api.activate_red('WORKER','{rec(108)}')",
                    "UPDATE guardian_prime.compliance_record SET status='CLEAR'",
                    "SELECT guardian_prime_api.enqueue_status_event()"):
            self.deny(WA,sql)
        self.assertEqual(self.sql(ADMIN,"SELECT relrowsecurity AND relforcerowsecurity FROM pg_class WHERE oid='guardian_prime.outbox_event'::regclass"),"t")
        self.assertEqual(self.sql(ADMIN,"SELECT has_table_privilege('gp_function_owner','guardian_prime.outbox_event','DELETE,TRUNCATE')"),"f")
        self.assertEqual(self.sql(ADMIN,"SELECT has_column_privilege('gp_function_owner','guardian_prime.outbox_event','payload','UPDATE')"),"f")
        self.assertEqual(self.sql(ADMIN,"SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='guardian_prime_api' AND p.proname IN ('enqueue_status_event','claim_outbox_event','ack_outbox_event') AND p.prosecdef AND p.proowner=(SELECT oid FROM pg_roles WHERE rolname='gp_function_owner') AND 'search_path=pg_catalog, guardian_prime, pg_temp'=ANY(p.proconfig) AND NOT EXISTS(SELECT 1 FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE a.grantee=0 AND a.privilege_type='EXECUTE')"),"3")

    def test_08_invalid_and_revocation(self):
        for val in ("NULL","0","301"):self.deny(WA,f"SELECT guardian_prime_api.claim_outbox_event({val})","22023")
        self.deny(WA,"SELECT guardian_prime_api.ack_outbox_event(NULL,NULL)","22023")
        self.deny(WA,"BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT guardian_prime_api.claim_outbox_event(60); COMMIT","0A000")
        self.sql(ADMIN,"UPDATE guardian_prime_identity.principal_binding SET enabled=false WHERE role_name='gp_id_test_worker_a'")
        try:self.deny(WA,"SELECT guardian_prime_api.claim_outbox_event(60)")
        finally:self.sql(ADMIN,"UPDATE guardian_prime_identity.principal_binding SET enabled=true WHERE role_name='gp_id_test_worker_a'")
        self.assertEqual(self.claim(),{"code":"EMPTY"})

if __name__=="__main__":unittest.main(verbosity=2)
