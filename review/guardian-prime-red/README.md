# Guardian Prime RED/hold/audit foundation — isolated review candidate

**Not an audited migration or production deployment.** Pinned development base
`911eb46dbd08114f0d417e96cbf600bb1c52c1c5`. Historical source recovered approval drafts,
but not authoritative definitions for compliance records, RED incidents, legal holds or
complete status-transition audit. The following is a deliberately narrow *new* state
machine for owner and engineering review, not a claim to reproduce the historical
business contract. The existing full migration prerequisite remains mandatory.

## Proposed behavior

- A record starts CLEAR. A specifically permitted runtime actor activates RED; at most
  one active incident per project and record. Release needs the separate database
  release capability, per-record permission, a different bound actor from activation,
  the exact current incident UUID, and no hold. Same actor using another login fails.
- A permitted runtime actor may place a non-expiring workflow hold. A hold blocks
  release, not activation. No hold-clear/expire/delete command is provided; a future
  authority and evidence model must be reviewed before implementing any removal.
  This control is not a legal determination. If release wins a race before hold
  placement, subsequent placement holds the CLEAR record; it does not retroactively
  invalidate a committed release. No generic status transition is exposed.
- The authenticated session identity and explicit project/record/actor grant are
  required even on replay. Missing, foreign or unauthorized target has the same
  access-denied response. Runtime cannot pass actor/project, raw operation, hash,
  or terminal result. SHA-256 computed inside the wrapper from versioned canonical
  JSON array of operation, record UUID and expected incident UUID. Old incident IDs
  cannot release new incidents. Successful exact replay returns same JSON; hash
  mismatch returns only a code. Expected business denials persist in the command
  result; access and unexpected failures roll back and do not create command entries.
- Claim command first, then lock a single record row. Activation, release and hold
  operations serialize on it. Business mutations, INSERT-only status audit, and
  command terminal result commit or roll back together. Audit links to one command
  and includes actor, project, record, transition and affected incident/hold.
- Tenant-qualified foreign keys, forced RLS, partial unique index, pinned definer
  search paths, explicit wrapper and table privileges. Audit immutability is scoped
  to runtime/release/worker/function-owner (not administrator or schema DDL owner).
  Protected permissions are seeded only by isolated fixture administrator; actual
  authority assignment and role issuance/revocation remain unresolved.
- Review fixture peer logins share one test-runner OS account, not proof of independent
  human identity. Authorization rechecked after row lock; transaction-level revocation,
  lock ordering across multiple operations in one caller transaction, denial audit
  retention, outbox, approval workflows and immutable external evidence still require
  dedicated review. No production permission management API or multi-record wrapper.

## Verification plan

040 candidate / 050 fixture / thirteen methods run only in the existing private
PG16 review runner, after actual identity and idempotency suites. Three tests use
separate connections and observe pg_blocking_pids before commit/rollback:
competing activation, hold commits before release, hold rolls back before release.
Other cases cover same actor via another login, per-record/tenant/capability denial,
revoked access even on replay, forged input and temp search path, exact replay,
computed digest mismatch, stale incident, no direct raw/API grants, audit ACL,
forced RLS and one active incident uniqueness, rollback of all effects.
No PostgreSQL binary was available locally. Do not count these thirteen methods
as passed until actual CI logs are inspected. The candidate does not implement full
GATE04/GATE08, generic transition_status, hold removal, approvals, outbox, production
identity, or audited migration ordering. No migrations directory or SHA256SUMS
created; no production deployment, publishing or billing change.

## Review before commit

Approve the exact five-file patch digest in the packet receipt. Target development
branch only; verify expected parent SHA and exactly five changed files. Execute
one normal push-triggered isolated CI run. Inspect logs and cleanup; do not bypass
mandatory migration failure. If failures are verified, isolate and correct in a
new reviewed diff. Independently review the proposed state and authority semantics
before adoption as a real application migration.
