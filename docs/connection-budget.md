# PostgreSQL connection budget

Status: approved
Date: 2026-12-30 (amends the 2026-10-13 approval from 80 to 100 connections, covering three application services)
Owner: `pf-db`
Consumers: `pf-svc-reference`, `pf-svc-income`, `pf-svc-user`

## Decision

The PF ecosystem reserves an approved PostgreSQL connection budget of **100
connections** for the three Cloud Run application services (`pf-svc-reference`,
`pf-svc-income` and `pf-svc-user`), the CI `migrate` job, operators, and
operational headroom.

Application services must use explicit pool limits. The approved target is:

| Service | Cloud Run max instances | Pool upper bound per instance | Steady-state upper bound |
|---|---:|---:|---:|
| `pf-svc-reference` | 2 | 5 | 10 |
| `pf-svc-income` | 2 | 5 | 10 |
| `pf-svc-user` | 2 | 5 | 10 |

The pool upper bound is `pool_size + max_overflow`; the target configuration is
`pool_size=5` and `max_overflow=0`. Library defaults must not be used as an
implicit connection contract.

## Rollout reservation

Capacity approval must account for two revisions during a rollout:

```text
application connections:
  3 services × 2 revisions × 2 instances × 5 connections = 60

CI migrate job reservation: 5
operator reservation:      5
operational headroom:     20
--------------------------------
approved total:            90 used / 100 budget
remaining margin:          10
```

The headroom of 20 counts the identity-outbox job (at most 2 connections: one
run plus one overlapping run; the job opens one session per run and disposes
its engine).

The overlap factor of `2` is the approved conservative rollout assumption. A
release that needs more than two simultaneously connected revisions requires a
new capacity decision before deployment.

## Runtime requirements

Consuming services must:

- create one shared engine per process (`pf-svc-user`, PR 42);
- configure `pool_size=5` and `max_overflow=0` explicitly;
- preserve `pool_pre_ping=True`;
- use `pool_recycle=300` unless a later evidence-based decision changes it;
- avoid creating additional unbounded database engines or pools;
- include the calculated upper bound in release evidence.

An explicit `pool_timeout` (draft: 10 s) and a 503 mapping in `pf-svc-user` are
deferred (owner decision, 2026-12-30). Reason: the exhaustion path needs more
than 5 database requests in flight per instance, not realistic for one user
today; the observed latency was connection setup, not pool wait. Reopen on: the
first sqlalchemy `TimeoutError` or `QueuePool limit` line in `pf-svc-user` logs,
a 502 on the introspection path, a second active user, or a client with
parallel calls.

The CI `migrate` job (GitHub Actions, `Apply migrations & seed database`) must
remain on-demand and reserve no more than five concurrent database connections
under its approved configuration. Operator activity must
preserve the five-connection operator reservation.

## Release gate

Before a Cloud Run release, calculate:

```text
fleet_connections =
  services × revisions × max_instances × pool_upper_bound
  + migration_reservation
  + operator_reservation
  + headroom
```

The release is allowed only when:

```text
fleet_connections <= 100
```

The budget must also stay at or below 25 percent of `max_connections` (or of the
pooler limit if a service URL uses the pooler).

If max instances, pool limits, revision overlap, migration concurrency, or
headroom change, this decision must be reviewed by `pf-db` before deployment.

## Provider evidence

HISTORICAL (2026-10-13, against the former budget of 80). A Neon inspection
supplied by the `pf-db` owners on 2026-10-13 reported:

```text
max_connections = 901
active_connections = 12
```

The active-session value came from:

```sql
SELECT count(*) AS active_connections FROM pg_stat_activity;
```

HISTORICAL: this snapshot represented approximately `1.33%` of the configured
provider ceiling and `12` of the then PF reservation of `80`, leaving `68`
connections of that reservation unused at the observation time. These figures
no longer describe the current budget of 100. A single snapshot is not a
traffic baseline and must not be used to increase service pool or Cloud Run
limits without trend evidence.

Owner's reading, not verified by an agent (no host, secret or connection
string recorded):

```text
FU5a reading supplied by the owner on 2026-12-30 (Neon SQL editor and gcloud):
max_connections = 901; superuser_reserved_connections = 4;
pg_stat_activity by usename at a single moment: cloud_admin 7, background
processes (null) 4, neondb_owner 1 (operator SQL editor session), no PF
application role connected; Cloud Run: pf-svc-user containerConcurrency 10,
maxScale 2; pf-svc-reference and pf-svc-income containerConcurrency 80,
maxScale 2; minScale not set on any (default 0).
```

`max_connections` equals the 2026-10-13 snapshot. 100 is 11.1 percent of 901
(11.15 percent of the 897 connections left after the superuser reservation) and
90 used is 10.0 percent, within the owner's 25 percent rule (225). A single
snapshot is not a traffic baseline.

PENDING VERIFICATION:

- The Neon compute size and autoscaling range have NOT been read. The figure
  100 stays within the 25 percent rule only if the autoscaling maximum gives at
  least 400 connections (100 is 25 percent of 400; the tech-lead recollection is
  that this is roughly 1 CU or more): unverified.
- Pooler use per service URL has NOT been read.
- The identity-outbox job schedule has NOT been read.

This document approves the connection-budget model; it does not itself change
Cloud Run settings or service code. Consumers must adopt the explicit pool
configuration and provide validation evidence before shared
workflow defaults or capacity limits are changed.
