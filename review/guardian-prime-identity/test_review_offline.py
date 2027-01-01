"""Host-side guard tests only. Never evidence of a working SQL migration."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

HERE=Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location("id_security",HERE/"test_identity_security.py")
module=importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

class OfflineGuard(unittest.TestCase):
    def setUp(self):
        self.t=tempfile.TemporaryDirectory()
        self.addCleanup(self.t.cleanup)
        self.root=Path(self.t.name)/"gp-db-review-id"
        self.root.mkdir()
        (self.root/"run-id").write_text("review-id\n")
        self.env={"GP_TEST_RUN_ID":"review-id","TEST_DB":"guardian_prime_test",
                  "PGHOST":str(self.root/"socket")}
        self.addCleanup(patch.stopall)
        patch.dict(os.environ,self.env,clear=True).start()
        patch.object(module,"ROOT",self.root).start()
        patch.object(module,"HOST",str(self.root/"socket")).start()
        patch.object(module,"ADMIN",module.pwd.getpwuid(os.getuid()).pw_name).start()
        self.query=patch.object(module,"query").start()
        self.query.return_value=subprocess.CompletedProcess([],0,f"{self.root}/data|test|guardian_prime_test|\n","")

    def test_matching_cluster(self):
        module.verify_cluster()
        self.query.assert_called_once()

    def test_wrong_id_no_connection(self):
        os.environ["GP_TEST_RUN_ID"]="../bad"
        with self.assertRaises(RuntimeError): module.verify_cluster()
        self.query.assert_not_called()

    def test_foreign_marker_no_connection(self):
        (self.root/"run-id").write_text("other")
        with self.assertRaises(RuntimeError): module.verify_cluster()
        self.query.assert_not_called()

    def test_wrong_socket_no_connection(self):
        os.environ["PGHOST"]="/not/ours"
        with self.assertRaises(RuntimeError): module.verify_cluster()
        self.query.assert_not_called()

    def test_override_no_connection(self):
        for key in ("PGHOSTADDR","PGSERVICE","PGSERVICEFILE","PGOPTIONS","PGPASSWORD","PGPASSFILE"):
            with self.subTest(key=key):
                os.environ[key]="untrusted"
                with self.assertRaises(RuntimeError): module.verify_cluster()
                del os.environ[key]
        self.query.assert_not_called()

    def test_symlink_no_connection(self):
        alias=self.root.with_name("alias")
        alias.symlink_to(self.root,target_is_directory=True)
        with patch.object(module,"ROOT",alias):
            with self.assertRaises(RuntimeError): module.verify_cluster()
        self.query.assert_not_called()

    def test_wrong_server_blocks(self):
        self.query.return_value=subprocess.CompletedProcess([],0,"/other/data|test|guardian_prime_test|\n","")
        with self.assertRaises(RuntimeError): module.verify_cluster()
        self.query.assert_called_once()

    def test_missing_environment_blocks(self):
        self.query.return_value=subprocess.CompletedProcess([],0,f"{self.root}/data|production|guardian_prime_test|\n","")
        with self.assertRaises(RuntimeError): module.verify_cluster()

    def test_tcp_listener_blocks(self):
        self.query.return_value=subprocess.CompletedProcess([],0,f"{self.root}/data|test|guardian_prime_test|localhost\n","")
        with self.assertRaises(RuntimeError): module.verify_cluster()

if __name__=="__main__":
    unittest.main(verbosity=2)
