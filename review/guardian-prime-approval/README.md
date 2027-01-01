# Guardian Prime reserved approval authority — isolated review candidate

Pinned parent `08d90d93625365e372cc06e3d6c5db70c24d94b9`.
Historical recovery 2026-10-28 (SHA256
`6ab2df30151193c901fe466a70fa368938d33b080e090bb3383121208aa91c24`)
contains multiple approval schema drafts, not an audited migration set. In
particular lines 8481–8554 describe request/decision types and reserved
actions, and 11353–11428 describe scoped time-bounded assignments,
database-derived authority and separate execution checks. This is a narrow
new review implementation inspired by those documented requirements,
**not** a full reproduction of the historical contract.

## Proposed minimum semantics

- Only one explicitly reserved action, PUBLICATION_RELEASE. An eligible
  authenticated runtime requester must have a tenant/record/actor grant.
  A request binds exact lowercase SHA-256 package digest, action, record,
  requester and expiry. Neither amount thresholds nor caller role labels
  confer authority. Explicitly granted duplicate package requests are
  denied rather than silently reusing someone else's decision; future
  supersession/reissue policy requires review, even for expired packages.
- Decision requires a presently active, effective, unexpired per-record
  authority assignment for the actual authenticated actor, verified before
  claim/replay and after the request lock. A distinguishable actor must
  decide; alternate login for the same actor does not count. Exact digest
  and pending/unexpired request required. No client-supplied authority level,
  actor or project. Authoritative assignment provenance is not proven by
  a freeform appointment_reference; production issuance/verification is
  deliberately unimplemented. Both wrappers use gp_runtime with distinct
  data-level grants (not a new database capability).
- Commands claim idempotency first, then record lock for new requests,
  request row lock for decisions. Successful terminal decision and
  insert-only decision receipt commit atomically. Idempotency replay
  returns prior receipt only to the current authorized bound actor; replay
  is not a live eligibility verdict. Expected denials persist in command
  ledger; unauthorized/errors rollback. Expired pending requests cannot
  be decided; explicit expiry/supersession/withdrawal transitions are not
  provided. No request/decision text or credentials are sent externally.
- Forced RLS, tenant-qualified FKs, function owner least privilege,
  pinned definer path, immutable request identity and terminal decision,
  no raw grants. Trusted admin/DDL owners remain trusted; future actor
  lifecycle, revocation during already-running transactions, request
  authority assignment lifecycle, multiple actors/quorums and conflicts
  across multi-operation transactions require independent review.
- Decision receipt always includes execution_authorized=false. There is
  **no actual publication, contract or legal authority, financial
  commitment, RED release/hold removal integration, execution check API,
  external delivery, outbox trigger, or production authorization.**
  Earlier RED APIs are unchanged and do not consume these approval
  decisions; this does not close reserved-matter execution risk. No full
  approval matrix, amount/currency limits, governance appointment documents,
  supersession, execution attempts, legal hold release or full regression
  certification is claimed.

## Verification and approval

Ten new methods prepared for PostgreSQL 16: request replay and digest/
duplicate checks; independent approval/denial and no execution; alternate
login same actor; tenant/record/capability denial; request/assignment
expiry; revoked assignment even on replay; rollback; concurrent decisions
with observed blocking before winner commits; ACL/RLS/catalog and no
outbox/business effect; invalid inputs. Private fixture only, using
existing authenticated peer logins. No production identity or human review
proof. Local PostgreSQL absent; actual new SQL not executed. Existing
47 offline checks, syntax, patch apply/byte validation run. Exact five-file
patch must be explicitly approved before remote commit; only the existing
isolated development CI; mandatory audited migration gate remains intact.
