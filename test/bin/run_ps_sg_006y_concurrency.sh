#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[[ "${GP_TEST_RUN_ID:-}" =~ ^[A-Za-z0-9._-]{1,40}$ ]] || exit 64
export GP_TEST_RUN_ID
source "$ROOT/scripts/lib/isolated-test-db.sh"
verify_test_cluster || exit 64
PG_PROVE=pg_prove
cleanup() {
  local prior=$? result=0
  trap - EXIT
  set +e
  bash "$ROOT/test/bin/cleanup_run.sh" || result=1
  if (( prior == 0 && result != 0 )); then prior=1; fi
  exit "$prior"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
test -f "$ROOT/test/sql/ps_sg_006y_idempotency_concurrency.sql" || { echo "Concurrency test missing; fail closed" >&2; exit 66; }
bash "$ROOT/test/bin/cleanup_run.sh"
"$PG_PROVE" --dbname "$TEST_DB" "$ROOT/test/sql/ps_sg_006y_idempotency_concurrency.sql"
