#!/usr/bin/env bash
# REVIEW ONLY. Creates and destroys its own peer-only PostgreSQL test cluster.
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${GP_REPO_ROOT:-$HERE/../..}" && pwd)"
# Reuse exact, previously approved safety helpers; abort on any mismatch.
(
  cd "$ROOT"
  sha256sum -c --strict <<'HASH'
78e586018fbfde6c1729534e92ee2a9d1ea0767e44ad88f79ea13896d6e018e8  scripts/provision-test-db.sh
ba49863a6aa078ff4fc45fb16bb7bba13ae6754dfe6505a0214362d879e1df3f  scripts/cleanup-test-db.sh
0ff640a6e0a28e5a5c7c7a03723a9c85ced1b9f9786c922ea066c6545583cfe5  scripts/lib/isolated-test-db.sh
HASH
)
: "${RUNNER_TEMP:?new private scratch parent required}"
: "${GP_TEST_RUN_ID:?explicit run ID required}"
export GP_TEST_RUN_ID="${GP_TEST_RUN_ID}-id"
source "$ROOT/scripts/lib/isolated-test-db.sh"
[[ "$(id -un)" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]] || { echo 'Unsupported peer OS username' >&2; exit 64; }
for command in initdb pg_ctl psql createdb pg_prove python3; do
  command -v "$command" >/dev/null || { echo "Missing test dependency: $command" >&2; exit 69; }
done
[[ "$(psql --version)" =~ PostgreSQL\)\ 16\. ]] || { echo 'PostgreSQL 16 required' >&2; exit 69; }
# Never attach to, modify or clean a pre-existing cluster.
[[ ! -e "$GP_TEST_CLUSTER_ROOT" && ! -L "$GP_TEST_CLUSTER_ROOT" ]] || exit 64
bash "$ROOT/scripts/provision-test-db.sh"
cleanup() {
  local status=$?
  trap - EXIT
  GP_MIGRATIONS_APPLIED=false bash "$ROOT/scripts/cleanup-test-db.sh" || status=1
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
verify_test_cluster
[[ "$(psql -XAt -v ON_ERROR_STOP=1 -d "$TEST_DB" -c "SHOW listen_addresses")" == "" ]] || exit 64
# No production SQL or registry contents are read, no passwords generated.
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$HERE/001_identity_foundation.sql"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$HERE/010_identity_test_fixture.sql"
# Distinct database-authenticated fixture sessions through an explicit peer
# map. One OS test user may select fixture logins ONLY on this ephemeral,
# 0700-socket cluster; this is NOT production credential issuance proof.
verify_test_cluster
data="$GP_TEST_CLUSTER_ROOT/data"
roles=(gp_id_test_a gp_id_test_b gp_id_test_same_project gp_id_test_unmapped gp_id_test_disabled gp_id_test_recreated gp_id_test_renamed gp_id_test_release gp_id_test_worker_a gp_id_test_worker_a2 gp_id_test_worker_b)
umask 077
ident="$(mktemp "$data/pg_ident.review.XXXXXX")"
hba="$(mktemp "$data/pg_hba.review.XXXXXX")"
for role in "${roles[@]}"; do printf 'gp_identity_review %s %s\n' "$(id -un)" "$role" >> "$ident"; done
joined="$(IFS=,; echo "${roles[*]}")"
{ printf 'local guardian_prime_test %s peer map=gp_identity_review\n' "$joined"; cat "$data/pg_hba.conf"; } > "$hba"
mv -- "$ident" "$data/pg_ident.conf"
mv -- "$hba" "$data/pg_hba.conf"
pg_ctl -D "$data" reload
# Reject parse errors; the real connection tests themselves confirm reload.
[[ "$(psql -XAt -v ON_ERROR_STOP=1 -d "$TEST_DB" -c "SELECT count(*) FROM pg_catalog.pg_hba_file_rules WHERE error IS NOT NULL")" == 0 ]] || exit 64
[[ "$(psql -XAt -v ON_ERROR_STOP=1 -d "$TEST_DB" -c "SELECT count(*) FROM pg_catalog.pg_ident_file_mappings WHERE error IS NOT NULL")" == 0 ]] || exit 64
verify_test_cluster
# Wait a bounded time for the SIGHUP reload to affect new peer connections.
peer_ready=false
for attempt in 1 2 3 4 5; do
  if [[ "$(psql -XAtqw -v ON_ERROR_STOP=1 -h "$PGHOST" -p "$PGPORT" -d "$TEST_DB" -U gp_id_test_a -c "SELECT session_user" 2>/dev/null)" == gp_id_test_a ]]; then
    peer_ready=true
    break
  fi
  sleep 1
done
[[ "$peer_ready" == true ]] || { echo 'Fixture peer authentication not ready' >&2; exit 69; }
python3 "$HERE/test_identity_security.py"
echo 'REVIEW_IDENTITY_SECURITY=PASSED; FULL_MIGRATION_NOT_CERTIFIED'
# The identity candidate passed before the command layer begins. Reuse this
# exact isolated peer-only cluster; no second provisioning or active migration.
verify_test_cluster
IDEM="$HERE/../guardian-prime-idempotency"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$IDEM/020_idempotency_candidate.sql"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$IDEM/030_idempotency_fixture.sql"
python3 "$IDEM/test_idempotency_security.py"
echo 'REVIEW_IDEMPOTENCY_SECURITY=PASSED; FULL_MIGRATION_NOT_CERTIFIED'
# New review-only business control candidate. Same verified private cluster.
verify_test_cluster
RED="$HERE/../guardian-prime-red"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$RED/040_red_candidate.sql"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$RED/050_red_fixture.sql"
python3 "$RED/test_red_security.py"
echo 'REVIEW_RED_SECURITY=PASSED; FULL_MIGRATION_NOT_CERTIFIED'

# Proposed outbox, after RED suite; existing private cluster only.
verify_test_cluster
OUTBOX="$HERE/../guardian-prime-outbox"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$OUTBOX/060_outbox_candidate.sql"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$OUTBOX/070_outbox_fixture.sql"
python3 "$OUTBOX/test_outbox_security.py"
echo 'REVIEW_OUTBOX_SECURITY=PASSED; FULL_MIGRATION_NOT_CERTIFIED'
# Proposed reserved publication decision layer. No external publication or execution.
verify_test_cluster
APPROVAL="$HERE/../guardian-prime-approval"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$APPROVAL/080_approval_candidate.sql"
psql -X --single-transaction -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$APPROVAL/090_approval_fixture.sql"
python3 "$APPROVAL/test_approval_security.py"
echo 'REVIEW_APPROVAL_SECURITY=PASSED; FULL_MIGRATION_NOT_CERTIFIED'
