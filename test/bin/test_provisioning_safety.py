"""Offline guard tests; these do not claim to exercise PostgreSQL or pgTAP."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ProvisioningSafety(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.env = dict(os.environ, RUNNER_TEMP=self.tmp.name, GP_TEST_RUN_ID='guard-1')

    def run_script(self, script):
        return subprocess.run(['bash', str(ROOT / script)], env=self.env,
                              text=True, capture_output=True)

    def test_no_cluster_cleanup_does_not_connect(self):
        result = self.run_script('scripts/cleanup-test-db.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('no isolated cluster', result.stdout)

    def test_missing_run_id_rejected(self):
        self.env.pop('GP_TEST_RUN_ID')
        self.assertNotEqual(self.run_script('scripts/cleanup-test-db.sh').returncode, 0)

    def test_path_traversal_rejected(self):
        self.env['GP_TEST_RUN_ID'] = '../other-run'
        self.assertNotEqual(self.run_script('scripts/cleanup-test-db.sh').returncode, 0)

    def test_maximum_session_safe_run_id_accepted(self):
        self.env['GP_TEST_RUN_ID'] = 'a' * 40
        result = self.run_script('scripts/cleanup-test-db.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('no isolated cluster', result.stdout)

    def test_oversized_run_ids_rejected_before_database_access(self):
        for size in (41, 80):
            for script in ('scripts/cleanup-test-db.sh', 'test/bin/cleanup_run.sh',
                           'test/bin/run_ps_sg_006y_concurrency.sh',
                           'test/bin/run_guardian_prime_db_gate.sh'):
                with self.subTest(size=size, script=script):
                    self.env['GP_TEST_RUN_ID'] = 'a' * size
                    # Any unexpected attempt to connect is made observable.
                    self.env['TEST_DB'] = 'guardian_prime_test'
                    self.env['PSQL'] = '/unexpected-database-access'
                    result = self.run_script(script)
                    expected = 1 if script.endswith('run_guardian_prime_db_gate.sh') else 64
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertNotIn('unexpected-database-access', result.stderr)

    def test_concurrency_cleanup_inherits_default_database(self):
        fixture = Path(self.tmp.name)
        bin_dir = fixture / 'test/bin'
        sql_dir = fixture / 'test/sql'
        bin_dir.mkdir(parents=True)
        sql_dir.mkdir()
        wrapper = bin_dir / 'run_ps_sg_006y_concurrency.sh'
        wrapper.write_bytes((ROOT / 'test/bin' / wrapper.name).read_bytes())
        (sql_dir / 'ps_sg_006y_idempotency_concurrency.sql').touch()

        cleanup_log = fixture / 'cleanup.log'
        (bin_dir / 'cleanup_run.sh').write_text(
            'set -eu\nprintf "%s\\n" "${TEST_DB:?}" >> "$CLEANUP_LOG"\n')
        psql = fixture / 'psql'
        psql.write_text('#!/bin/bash\nprintf "test\\n"\n')
        psql.chmod(0o700)
        self.env.pop('TEST_DB', None)
        self.env.update(PSQL=str(psql), PG_PROVE='/bin/true',
                        CLEANUP_LOG=str(cleanup_log))

        result = subprocess.run(['bash', str(wrapper)], env=self.env,
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(cleanup_log.read_text().splitlines(),
                         ['guardian_prime_test', 'guardian_prime_test'])

    def test_foreign_run_marker_rejected(self):
        cluster = Path(self.tmp.name) / 'gp-db-guard-1'
        cluster.mkdir()
        (cluster / 'run-id').write_text('other-run\n')
        self.assertNotEqual(self.run_script('scripts/cleanup-test-db.sh').returncode, 0)

    def test_symlink_cluster_rejected(self):
        (Path(self.tmp.name) / 'gp-db-guard-1').symlink_to(self.tmp.name)
        self.assertNotEqual(self.run_script('scripts/cleanup-test-db.sh').returncode, 0)

    def test_partial_initialization_does_not_query_helpers(self):
        cluster = Path(self.tmp.name) / 'gp-db-guard-1'
        cluster.mkdir()
        (cluster / 'run-id').write_text('guard-1\n')
        result = self.run_script('scripts/cleanup-test-db.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('migrations did not complete', result.stdout)

    def test_external_connection_settings_are_replaced(self):
        self.env.update(PGHOST='production.invalid', PGHOSTADDR='192.0.2.1',
                        PGSERVICE='production', PGOPTIONS='-c search_path=unsafe',
                        TEST_DB='postgresql://production.invalid/app')
        result = subprocess.run(['bash', '-c',
            'source scripts/lib/isolated-test-db.sh; '
            'printf "%s|%s|%s|%s|%s" "$PGHOST" "$TEST_DB" '
            '"${PGHOSTADDR-unset}" "${PGSERVICE-unset}" "${PGOPTIONS-unset}"'],
            cwd=ROOT, env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout,
            f'{self.tmp.name}/gp-db-guard-1/socket|guardian_prime_test|unset|unset|unset')


if __name__ == '__main__':
    unittest.main()
