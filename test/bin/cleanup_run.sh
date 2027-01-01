#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[[ "${GP_TEST_RUN_ID:-}" =~ ^[A-Za-z0-9._-]{1,40}$ ]] || exit 64
source "$ROOT/scripts/lib/isolated-test-db.sh"
verify_test_cluster || exit 64
PSQL=psql
# stdin enables psql quoting/interpolation; -c would send :'run_id' literally.
# Separate requests commit session cleanup before row cleanup begins.
"$PSQL" -X -v ON_ERROR_STOP=1 -d "$TEST_DB" -v run_id="$GP_TEST_RUN_ID" <<'SQL'
SELECT guardian_prime_test.cleanup_concurrency_sessions(:'run_id');
SELECT guardian_prime_test.cleanup_idempotency_concurrency(:'run_id');
SQL
