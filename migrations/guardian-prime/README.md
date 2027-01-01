# Audited Guardian Prime migration prerequisite

No deployable migration baseline exists on this branch. Provisioning creates
only a fresh PostgreSQL 16 database and pgTAP/dblink extensions. It does not
construct application tables from test expectations.

Before the full gate can run, commit reviewed, ordered SQL files here with a
`SHA256SUMS` manifest (one lowercase SHA-256, two spaces, and a filename per line).
Names must be `NNN_lowercase_name.sql`. Manifest order is execution order.
The three-digit numbers must be unique and strictly increasing. Each nonempty
SQL file in this directory must appear exactly once. Use lowercase hashes,
exactly two ASCII spaces, LF line endings, and a final LF. Symlink manifests
and SQL files are rejected. Offline inventory tests do not execute SQL or
validate application behavior.
Checksums detect accidental changes; they do not constitute a security audit.
Review the SQL and record its source/reviewer before adding the manifest.
Migrations must support one transaction, have no psql shell/meta-command escapes,
and must not commit independently or connect to another database.

The reviewed baseline must define Guardian Prime schemas, idempotency types and
tables, claim/result APIs, trusted project/actor context, role ownership and grants,
forced tenant RLS policies, pinned SECURITY DEFINER search paths, and test-only
run-scoped cleanup functions. Cleanup must verify test environment, terminate only
this database's exact run-prefix sessions, and delete only the reserved test
project's exact run-prefix rows. Avoid LIKE wildcard prefix matching.

The branch includes the basic, rollback, and result-retrieval idempotency
suites in `test/sql/010_idempotency_basic.sql`,
`test/sql/020_idempotency_rollback.sql`, and
`test/sql/030_idempotency_retrieval.sql`. CI still needs
`test/sql/ps_sg_006y_idempotency_concurrency.sql`. Review these suites against
the exact migration baseline and run them on an isolated PostgreSQL cluster.

GATE-04 checks effective privileges, and GATE-08 checks database catalog
invariants. GATE-05 covers cross-project result handling through internal
APIs. Behavioral audit immutability, RED-release authorization, and tenant
isolation through trusted runtime identity still need PostgreSQL verification.
Guardian Prime can automatically activate an established RED stop. Release
requires independent authorization.

Concurrency connections must explicitly target the private socket in PGHOST,
port PGPORT and database TEST_DB. The cluster has no TCP listener. Peer auth
identifies the OS runner; the privileged harness must exercise runtime boundaries
with reviewed roles, not infer safety from a privileged session's successful query.
Do not enable trust, grant runtime superuser/BYPASSRLS, or relax production controls.

Run IDs must be 1-40 ASCII letters, digits, dots, underscores, or hyphens.
The 21-byte `gp_pgtap_concurrency_` prefix, run ID, and two-byte `_a`/`_b`
suffix must fit PostgreSQL's standard 63-byte application_name limit so that
session cleanup and its assertions compare the complete identity. Future
session suffixes must preserve this bound. Reviewed cleanup SQL must enforce
the same run-ID limit; the missing SQL is not supplied by this guard change.
