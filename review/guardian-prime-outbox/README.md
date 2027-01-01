# Guardian Prime transactional outbox — isolated review candidate

Pinned development parent `530deaf4ea2df8a17553313f7b03dd5a7e6f6993`.
Proposed new queue semantics, NOT recovered legacy DDL or audited application
migration. Historical drafts reference outbox writes but do not provide a
complete authoritative schema/delivery contract.

## Scope

- Successful protected status audit insert enqueues exactly one immutable event
  in the same transaction; the unique audit reference and existing command
  idempotency prevent a replay from generating duplicates. A rollback removes
  both. Expected business denial creates no event.
- Only new audit inserts after candidate installation enqueue; no historical
  backfill, no event replay of past sources, no external side effect. The event
  contains versioned minimal structured IDs, event code and transition; no
  free-form text, recipient, URL, or delivery destination.
- Forced RLS uses the verified database session's project; worker login to
  gp_outbox_worker exclusively can execute claim/ack wrappers. Runtime/release
  cannot call them. No worker raw table privileges, compliance DML or raw
  command primitives. Function owner has only select/insert and column-scoped
  update, no delete/truncate or payload rewrite. Database administrators and
  DDL owner remain trusted.
- One claim selects one pending or expired event with FOR UPDATE SKIP LOCKED,
  issues a new lease token for 1–300 seconds, increments attempt count, and
  returns only that event from the worker's own project. Worker must commit
  lease transaction before delivery and acknowledge in a later transaction.
  Lost claims recover after expiry. Ack requires exact event/token and bound
  actor; stale, foreign, expired and wrong-actor requests get same redacted
  denial. Exact ack replay has no further effect. Database clock is authority.
- At-least-once delivery semantics only: a real destination must use stable
  event_id deduplication and verify acceptance before ack. No external delivery
  adapter or proof, no automatic outbound send, no strict FIFO with SKIP
  LOCKED, no dead-letter/retry cap/backoff, no arbitrary deletion/retention,
  no external delivery guarantee, no production credentials. Authorizing a
  worker for one tenant is a proposed capability to read that tenant's minimal
  events; finer topic authorization and actual worker provisioning require
  review. Long-lived transactions and lease expiry/renewal, revocation during
  delivery, poison events, outbox historical recovery, approval workflows and
  full business audit semantics remain unresolved.

## Verification and approval

Eight NEW real PostgreSQL 16 integration methods: atomic enqueue/replay and
rollback, tenant isolation, stale/expired lease/other-worker token denial,
hold denial creates no event, simultaneous worker SKIP LOCKED (second must
return while first transaction is open), claim and acknowledgment rollback,
least privilege/pinned definer/forced RLS, invalid arguments/isolation and
revoked identity. Fixture adds three explicitly mapped test-only peers
inside the existing isolated cluster. The test user is the same OS account,
not proven independent production worker authentication.

No local PostgreSQL binary was available. Only offline tests, shell/Python
syntax, exact patch apply/byte verification were run. NEW SQL and tests
not executed yet. No active migration file or SHA256SUMS generated and no
production worker or deployment. Full mandatory migration block stays intact.
Review and explicitly approve the exact five-file patch digest before
committing only to designated development branch, then inspect one isolated
CI run, including all prior suites and required cleanup.
