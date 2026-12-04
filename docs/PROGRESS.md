# Delivery progress

Source of truth for phase scope: `docs/specs/2026-11-13-postgres-ha-design.md` §13.
A phase is marked done only after: implemented → tests pass → review done (findings in `docs/reviews/`).

| Phase | Deliverable | Implemented | Tested | Reviewed | Status |
|---|---|---|---|---|---|
| P1 | etcd x3 + Patroni x3 | [x] | [x] 43/43 (`scripts/verify-p1.sh`) | [x] `docs/reviews/P1-review.md` | **done** |
| P2 | PgBouncer x3 + HAProxy | [x] | [x] 54/54 (`scripts/verify-p2.sh`) | [x] `docs/reviews/P2-review.md` | **done** |
| P3 | NestJS reference app | [x] | [x] 130 app tests, 99% coverage (`cd api && npm run test:all`); 29/29 cluster (`scripts/verify-p3.sh`) | [x] `docs/reviews/P3-review.md` | **done** |
| P4 | pgBackRest + PITR | [x] | [x] (`scripts/verify-p4.sh`, incl. 2 PITR drills; P1-P3 re-verified) | [x] `docs/reviews/P4-review.md` | **done** |
| P5 | Monitoring + alerts | [x] | [x] 56/56 (`scripts/verify-p5.sh`); 19 rule unit tests (`scripts/test-alert-rules.sh`) | [x] `docs/reviews/P5-review.md` | **done** |
| P6 | Chaos suite | [ ] | [ ] | [ ] | pending |
| P7 | Prod kit + runbooks | [ ] | [ ] | [ ] | pending |
