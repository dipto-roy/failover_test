# P3 review (NestJS reference app)

Independent code review of the P3 diff. Result: 0 critical, 0 high, 4 medium, 8 low. All medium and the cheap lows are fixed.

| # | Sev | Finding | Resolution |
|---|---|---|---|
| 1 | Medium | `@PrimaryGeneratedColumn('uuid')` makes TypeORM run `CREATE EXTENSION uuid-ossp` at boot as the least-privilege `app` role | `installExtensions: false`; asserted in unit test |
| 2 | Medium | 30 s budget checked only after a failed attempt; a hung attempt (5 s connect, 35 s query) could overshoot to ~65 s | Each attempt capped by the remaining budget (`withTimeout`, floor 1 s); test with a hung attempt |
| 3 | Medium | Business exceptions (409 idempotency mismatch) counted in `db_tx_failures_total` | `HttpException` no longer counted; tested |
| 4 | Medium | Budget-exhaustion test nearly vacuous | Deterministic clock/jitter: exactly 3 attempts, sleeps `[199, 399]`; `DEFAULT_TX_BUDGET_MS` asserted |
| 5 | Low | Spec §6.2 `poolErrorHandler` missing | Added; logs error code only |
| 6 | Low | Readiness log printed raw driver message | Logs code + error type only |
| 9 | Low | `NODE_IMAGE:?` broke P1/P2 compose for old `.env` files | Default `node:26.12-alpine` |

## Found while testing (not in review)
- `/metrics` returned `text/html`: Nest's default for string bodies. Now sets the Prometheus content type.
- `ConfigModule.forRoot` validates `process.env` at import time, so e2e tests must set env before importing `AppModule` (`test/support/boot-app.ts`).
- Jest `testTimeout` in a project block does not apply to hooks; moved to `setupFilesAfterEnv`.
- Host ports 3000 and 3010 are commonly taken: default `API_PORT=3290`.

## Deferred (tracked)
- #7 `release()` masking errors; replica reads are not retried (spec limits retries to `TransactionRunner`) → revisit in P6 chaos results.
- #8 container hardening (`read_only`, `cap_drop`, limits), `migrate` restart policy → P7.
- #10 pin base image by digest, `--ignore-scripts` → P7.
- #11 numeric DTO parsing accepts `1e3`; unbounded `offset` → low risk for a reference app.
- #12 verify-p3 tail-latency assertion is deliberately strict (measured slowest 20–24 s).
