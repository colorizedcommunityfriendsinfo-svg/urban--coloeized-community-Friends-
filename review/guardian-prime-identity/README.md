# Guardian Prime identity foundation — exact review candidate

**Status:** Review only. Author-approved architecture for isolated development, not an approved migration baseline. No runtime changes, no production authentication, and no production SQL manifest. Pinned development branch base: `38c3faf8abfe27491818b6394460ecb944262edf`.

## Files and boundary

- `001_identity_foundation.sql` is the proposed foundation migration, deliberately OUTSIDE `migrations/guardian-prime`. It creates restricted NOLOGIN roles, a protected OID/name-bound login registry, and session-principal context accessors. It expects a fresh cluster; role conflicts intentionally stop application.
- `010_identity_test_fixture.sql` creates test-only logins, fixture schemas and one FORCE RLS table. It proves a candidate security model, not idempotency, transition, release, or audit APIs. It never belongs in application migrations.
- `run_identity_review.sh` verifies hashes of the three previously approved provisioning/cleanup/cluster guard scripts, requires PostgreSQL 16 and an explicit run ID, and provisions a new private peer-only socket cluster with an `-id` suffix. It adds peer mappings only to that cluster, checks both mapping-rule catalogs and real login access, runs the integration suite, and always stops its own cluster. Never reset an existing cluster or connect to production.
- `test_identity_security.py` contains 11 executable integration test methods with multiple assertions. Each role uses its own psql process and the authenticated PostgreSQL session principal. One isolated OS runner is intentionally mapped to multiple fixture logins; this validates distinct database sessions and role boundaries, **not** production issuance or proof that separate human users are authenticated.
- `test_review_offline.py` contains 9 mock-based cluster-guard unit tests; these do not execute SQL.
- The proposed CI diff adds an offline test to the existing guards and a single independent candidate-only isolated cluster step after PostgreSQL package installation, before the existing migration gate. It does not change or bypass the current migration gate. A candidate failure stops CI. A candidate pass does not unblock the missing audited baseline.

## Run on a PostgreSQL 16 equipped runner after review approval

From the repository root (with the exact proposed patch applied):

```bash
python3 review/guardian-prime-identity/test_review_offline.py
# Use a fresh, private scratch parent (owned by you), new explicit ID, and no production credentials.
RUNNER_TEMP="$(mktemp -d)" GP_TEST_RUN_ID="identity-review-001" \
  bash review/guardian-prime-identity/run_identity_review.sh
```

The previously approved isolation helpers require PostgreSQL16, client tools, pg_prove, pgTAP and dblink. The review runner fails before provisioning if a required program is missing. The tests intentionally leave the stopped cluster directory for evidence; no reuse and no destructive removal. Use a new run ID each time. If reviewing from an unpacked packet rather than applying the patch, set GP_REPO_ROOT to the pinned checkout containing the approved helpers.

## Security rationale and limitations

A single login is bound to one project and actor; the bound stable lookup uses the authenticated `session_user` rather than mutable runtime GUCs or `current_user`. Identity owner is distinct from schema and function owners. The principal is denied when absent, disabled, renamed or recreated (OID/name mismatch), privileged, unexpectedly role-associated, or holding direct membership admin authority. Credentials, role administration and principal lifecycle are trusted administrator responsibilities, not application inputs. Role OID reuse is a residual lifecycle concern; deprovision/delete retired bindings and revoke authorities through a controlled administrative path. No immediate revocation claim for already-running transactions; design session termination/transaction handling before production.

Forced RLS checks project on SELECT and project plus actor on INSERT when executed under the restricted definer. API fixture deliberately issues malicious caller-provided project and actor values to test policy checks. Every future business API must resolve trusted context explicitly even if a query returns no rows. Access is project-scoped for reads in this fixture, not an endorsement of universal business-record visibility. Test groups have narrowly granted fixture permissions; gp_red_release in this fixture cannot write the runtime probe, but **independent RED release is not implemented**. Later release must establish a distinct authorized actor, immutable audit, legal-hold/approval prerequisites and reviewed data objects. Do not mistake capability-group separation for independent human authorization.

PostgreSQL 16 references consulted:
- https://www.postgresql.org/docs/16/auth-peer.html — peer authentication and maps.
- https://www.postgresql.org/docs/16/functions-info.html — role membership versus inherited and SET privileges.
- https://www.postgresql.org/docs/16/view-pg-ident-file-mappings.html — parsed mapping file and error column.

## Review checklist

| Stage | Current evidence |
|---|---|
| Exact candidate and tests written | Complete, pending review |
| Bash syntax and Python compile | Checked |
| Mock cluster guards | 9/9 local |
| Original provision and manifest guard tests | 38/38 local |
| Missing-dependency fail-closed preflight | Exit 69, no cluster created |
| SQL parsing/execution on PG16 | Not run in this workspace: no PostgreSQL binaries |
| Actual peer-auth RLS and escalation tests | 11 test methods pending isolated CI |
| Business tables, idempotency, concurrency, RED-release, audit immutability | Not implemented by this foundation |
| Audited ordered migrations/SHA256SUMS | Absent; existing gate remains red |

Before production: validate with PostgreSQL 16, resolve any findings, review all role memberships, role lifecycle and issuer/broker design, choose authenticated application architecture, reconcile historical business schema/command IDs and independent release, then run complete concurrency/behavioral CI. Only after complete reviewed SQL exists should the separately audited migration manifest be created. No production database or account, no public API, and no deployment are authorized here.
