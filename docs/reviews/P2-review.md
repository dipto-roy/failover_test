# P2 review (PgBouncer x3 + HAProxy)

Independent code review of the P2 diff. Result: 0 critical, 0 high, 3 medium, 6 low. All medium and the actionable lows are fixed.

| # | Sev | Finding | Resolution |
|---|---|---|---|
| M1 | Medium | Negative assertions (`! cmd`) passed on any failure | Now assert the specific error (auth failed, `read-only transaction`, connection error) |
| M2 | Medium | "Acks before and after kill" unchecked; weak RPO proof | Acks carry timestamps; require >=10 before kill and >=10 more than 2 s after; RPO compares all acked ids |
| M3 | Medium | Health listener had no read timeout or connection cap | `max-children=16` and `timeout 4` per connection |
| L1 | Low | Health-check budget (~2 s) equalled `timeout check` | `timeout check 3s` |
| L2 | Low | Replica spread relied on sequential leastconn ties | 8 concurrent sessions; asserted from HAProxy `stot` |
| L3 | Low | `migrator` could log in through the pooler | `get_auth` resolves only `app`; tests assert rejection on :5000/:5001 |
| L4 | Low | Pool size could be 0 | Entrypoint requires `>= 1` for max clients and pool size. Package pins left unpinned (Alpine 3.22 pinned) |
| L5 | Low | Stats/metrics unauthenticated | Loopback publish only; add auth/ACL in P7 |
| L6 | Low | Spec deviation | Spec section 5.1/5.2 updated |

## Found during implementation (not by the review)
- HAProxy `agent-check` ignores connect failures, so a dead pooler stayed UP. Replaced by an HTTP health endpoint on the pooler (spec updated).
- `check()` in `scripts/lib/common.sh` aborted the script when a failing check printed no output. Fixed.

## Deferred
- TLS pooler-to-PostgreSQL and client-side (P7); stats auth (P7); secrets in env vars (P7).
