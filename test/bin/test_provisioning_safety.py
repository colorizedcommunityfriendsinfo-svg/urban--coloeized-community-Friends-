"""Offline guard tests; these do not claim to exercise PostgreSQL or pgTAP."""
import os
from pathlib import Path
import subprocess
import shutil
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

    def create_cluster_marker(self):
        cluster = Path(self.tmp.name) / 'gp-db-guard-1'
        cluster.mkdir()
        (cluster / 'run-id').write_text('guard-1\n')
        self.env['FAKE_DB_IDENTITY'] = f'{cluster}/data|test|guardian_prime_test'
        self.env['MOCK_LOG'] = str(Path(self.tmp.name) / 'mock.log')
        return cluster

    def run_mocked(self, script):
        # Exported functions keep these tests offline even on runners where
        # PostgreSQL 16's absolute bin directory exists.
        command = r"""
psql() {
  printf 'psql|%s|%s|%s|%s|%s\n' "$PGHOST" "$TEST_DB" "${PGHOSTADDR-unset}" "${PGSERVICE-unset}" "$*" >> "$MOCK_LOG"
  case "$*" in
    *current_setting*data_directory*) printf '%s\n' "$FAKE_DB_IDENTITY";;
    *-f*060_database_invariants.sql*)
      if [[ -n "${GP_TEST_RUN_ID:-}" ]]; then return 0; fi
      echo 'FATAL: GP_TEST_RUN_ID is not available to GATE-08' >&2; return 1;;
    *-c*) printf 'test\n';;
    *) cat >> "$MOCK_LOG";;
  esac
}
pg_prove() {
  printf 'pg_prove|%s|%s\n' "$PGHOST" "$*" >> "$MOCK_LOG"
}
export -f psql pg_prove
exec bash "$1"
"""
        return subprocess.run(['bash', '-c', command, 'mock', str(script)],
                              env=self.env, text=True, capture_output=True, timeout=10)

    def test_concurrency_cleanup_inherits_default_database(self):
        self.create_cluster_marker()
        fixture = Path(self.tmp.name) / 'fixture'
        bin_dir = fixture / 'test/bin'
        sql_dir = fixture / 'test/sql'
        bin_dir.mkdir(parents=True)
        sql_dir.mkdir()
        lib = fixture / 'scripts/lib'
        lib.mkdir(parents=True)
        shutil.copyfile(ROOT / 'scripts/lib/isolated-test-db.sh', lib / 'isolated-test-db.sh')
        wrapper = bin_dir / 'run_ps_sg_006y_concurrency.sh'
        wrapper.write_bytes((ROOT / 'test/bin' / wrapper.name).read_bytes())
        (sql_dir / 'ps_sg_006y_idempotency_concurrency.sql').touch()
        cleanup_log = fixture / 'cleanup.log'
        (bin_dir / 'cleanup_run.sh').write_text(
            'set -eu\nprintf "%s\\n" "${TEST_DB:?}" >> "$CLEANUP_LOG"\n')
        self.env.pop('TEST_DB', None)
        self.env['CLEANUP_LOG'] = str(cleanup_log)
        result = self.run_mocked(wrapper)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(cleanup_log.read_text().splitlines(),
                         ['guardian_prime_test', 'guardian_prime_test'])

    def test_direct_wrappers_reject_missing_cluster_without_connection(self):
        self.env.update(MOCK_LOG=str(Path(self.tmp.name) / 'mock.log'),
                        FAKE_DB_IDENTITY='test')
        for script in ('run_guardian_prime_db_gate.sh', 'run_ps_sg_006y_concurrency.sh',
                       'cleanup_run.sh', 'test_gate08_missing_run_id.sh'):
            with self.subTest(script=script):
                result = self.run_mocked(ROOT / 'test/bin' / script)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(Path(self.env['MOCK_LOG']).exists())

    def test_direct_wrappers_reject_wrong_server_identity(self):
        self.create_cluster_marker()
        for identity in ('test', '/other/data|test|guardian_prime_test',
                         self.env['FAKE_DB_IDENTITY'].replace('|test|', '|production|'),
                         self.env['FAKE_DB_IDENTITY'].replace('guardian_prime_test', 'other')):
            self.env['FAKE_DB_IDENTITY'] = identity
            for script in ('run_guardian_prime_db_gate.sh', 'run_ps_sg_006y_concurrency.sh',
                           'cleanup_run.sh', 'test_gate08_missing_run_id.sh'):
                with self.subTest(identity=identity, script=script):
                    log = Path(self.env['MOCK_LOG'])
                    log.unlink(missing_ok=True)
                    result = self.run_mocked(ROOT / 'test/bin' / script)
                    self.assertNotEqual(result.returncode, 0)
                    lines = log.read_text().splitlines()
                    self.assertEqual(len(lines), 1)
                    self.assertIn('data_directory', lines[0])

    def test_cleanup_replaces_external_connection_settings_and_checks_identity(self):
        cluster = self.create_cluster_marker()
        self.env.update(TEST_DB='postgresql://production.invalid/app',
                        PGHOST='production.invalid', PGHOSTADDR='192.0.2.1',
                        PGSERVICE='production', PSQL='/unexpected-database-access')
        result = self.run_mocked(ROOT / 'test/bin/cleanup_run.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        log = Path(self.env['MOCK_LOG']).read_text()
        self.assertEqual(log.count(f'psql|{cluster}/socket|guardian_prime_test|unset|unset|'), 2)
        self.assertIn("cleanup_concurrency_sessions(:'run_id')", log)
        self.assertIn("cleanup_idempotency_concurrency(:'run_id')", log)
        self.assertNotIn('production.invalid', log)

    def test_negative_gate_verifies_cluster_before_removing_id(self):
        self.create_cluster_marker()
        result = self.run_mocked(ROOT / 'test/bin/test_gate08_missing_run_id.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('GUARDIAN_PRIME_GATE08_NEGATIVE_TEST=PASSED', result.stdout)
        log = Path(self.env['MOCK_LOG']).read_text().splitlines()
        self.assertEqual(len(log), 2)
        self.assertIn('data_directory', log[0])
        self.assertIn('060_database_invariants.sql', log[1])

    def test_missing_run_id_does_not_fall_back_to_github_or_local(self):
        self.env.pop('GP_TEST_RUN_ID')
        self.env['GITHUB_RUN_ID'] = 'fallback'
        self.env.update(MOCK_LOG=str(Path(self.tmp.name) / 'mock.log'),
                        FAKE_DB_IDENTITY='test')
        for script in ('run_guardian_prime_db_gate.sh', 'run_ps_sg_006y_concurrency.sh',
                       'cleanup_run.sh', 'test_gate08_missing_run_id.sh'):
            with self.subTest(script=script):
                result = self.run_mocked(ROOT / 'test/bin' / script)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(Path(self.env['MOCK_LOG']).exists())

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
