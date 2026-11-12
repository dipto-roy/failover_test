# Delivery progress

Source of truth for phase scope: `docs/specs/2026-11-13-postgres-ha-design.md` §13.
A phase is marked done only after: implemented → tests pass → review done (findings in `docs/reviews/`).

| Phase | Deliverable | Implemented | Tested | Reviewed | Status |
|---|---|---|---|---|---|
| P1 | etcd x3 + Patroni x3 | [x] | [x] 43/43 (`scripts/verify-p1.sh`) | [x] `docs/reviews/P1-review.md` | **done** |
| P2 | PgBouncer x3 + HAProxy | [x] | [x] 54/54 (`scripts/verify-p2.sh`) | [x] `docs/reviews/P2-review.md` | **done** |
| P3 | NestJS reference app | [ ] | [ ] | [ ] | pending |
| P4 | pgBackRest + PITR | [ ] | [ ] | [ ] | pending |
| P5 | Monitoring + alerts | [ ] | [ ] | [ ] | pending |
| P6 | Chaos suite | [ ] | [ ] | [ ] | pending |
| P7 | Prod kit + runbooks | [ ] | [ ] | [ ] | pending |
