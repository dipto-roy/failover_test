# PostgreSQL High Availability — Design Spec

- **Date:** 2026-11-13
- **Status:** Draft — awaiting review
- **Scope:** Self-hosted PostgreSQL HA cluster on Docker with automatic failover, automatic recovery of the failed primary, HAProxy routing, connection pooling, backups/PITR, monitoring, and a NestJS + TypeORM reference integration. Built and proven first as a local testbed, then deployed to 3 VMs.

---

## 1. Goals and success criteria

| Goal | Measurable criterion |
|---|---|
| Automatic failover | Primary crash → new primary serving writes within **RTO ≤ 30 s** (typical 15–25 s) |
| No data loss for acknowledged writes | Every write that returned HTTP 2xx exists after failover (**RPO = 0** while ≥ 1 replica is healthy) |
| Automatic recovery | Failed primary, when it returns, rejoins as a replica via `pg_rewind` with no manual step |
| No split-brain | At no point do two nodes accept writes that are reachable by clients |
| Low replica lag | Replicas with replay lag > 1 MB are removed from the read pool automatically; lag is alerted |
| Planned maintenance | `patronictl switchover` completes in seconds with zero lost writes |
| Recoverable from human error | Point-in-time restore to any moment inside the retention window, verified by a drill |
| Observable | Every failover, lag spike, sync-standby loss, archive failure and backup staleness raises an alert |

## 2. Decisions

| Topic | Decision | Reason |
|---|---|---|
| Production infra | 3 VMs, Docker Compose per VM; cloud provider not yet chosen | Real HA needs independent hosts; design stays cloud-agnostic |
| HA orchestrator | Patroni + etcd (3 members) | Industry standard; leader lock in a quorum DCS prevents split-brain; built-in `pg_rewind` rejoin and REST health endpoints |
| Replication durability | Quorum synchronous (`synchronous_mode: quorum`, 1 of 2 replicas) | RPO ≈ 0 with one round-trip latency; one slow replica cannot block commits |
| Read/write split | TypeORM `replication` (writes → primary, reads → lag-aware replicas) | Offloads reads; critical read-after-write paths read the primary explicitly |
| HAProxy placement | Sidecar on each app host (app connects to `127.0.0.1`) | No VIP needed (keepalived VIPs do not work on most public clouds); no shared SPOF |
| Connection pooling | PgBouncer on each DB node, transaction mode | Caps server connections per node regardless of app instance count |
| Backup | pgBackRest, dedicated repo container/host; repo on a Docker volume or host disk path (`BACKUP_PATH`) | Single WAL archive keeps the chain intact across failovers; offsite `repo2` (S3) can be added later via env |
| Image | Custom Dockerfile: official `postgres:17` + Patroni (pip, pinned) + pgBackRest (PGDG apt, pinned) | Full control and exact version pinning; follows Patroni's own Docker example |
| PostgreSQL version | 17.x | Mature, fully supported by Patroni/pgBackRest/PgBouncer/exporters |

**Target versions** (exact patch versions are pinned during implementation after checking current releases): PostgreSQL 17.x, Patroni 4.x, etcd 3.5.x/3.6.x, HAProxy 3.x LTS, PgBouncer ≥ 1.21, pgBackRest 2.5x, NestJS 11, TypeORM 0.3.x, Node.js current Active LTS.

## 3. Architecture

```
                         App host (x N)
   ┌───────────────────────────────────────────────────────────┐
   │  api (NestJS + TypeORM)                                    │
   │     │ :5000 write     │ :5001 read     │ :5002 direct       │
   │  haproxy (sidecar, binds 127.0.0.1)                        │
   └─────┬─────────────────┬────────────────┬──────────────────┘
         │  checks: pgN:8008 (/primary, /replica?lag=1MB)
         │          via pgbouncerN:8009 (pooler alive + Patroni role)
   ┌─────▼──────┐   ┌──────▼─────┐   ┌──────▼─────┐
   │ DB node 1  │   │ DB node 2  │   │ DB node 3  │
   │ pgbouncer1 │   │ pgbouncer2 │   │ pgbouncer3 │  :6432 (+ health :8009)
   │ pg1        │   │ pg2        │   │ pg3        │  PG :5432, Patroni :8008, pgBackRest :8432
   │ etcd1      │   │ etcd2      │   │ etcd3      │  :2379 client, :2380 peer
   └────────────┘   └────────────┘   └────────────┘
     WAL streaming: leader → replicas, synchronous_standby_names = ANY 1 (others)
     archive-push / archive-get (TLS) ──► backup (pgBackRest repo on BACKUP_PATH)
   Monitoring profile: prometheus, alertmanager, grafana, exporters
```

### 3.1 Components

| Component | Responsibility | Depends on |
|---|---|---|
| `etcd1..3` | Distributed config store; holds Patroni leader lock (TTL) and cluster state | — |
| `pg1..3` | PostgreSQL managed by Patroni; also runs `pgbackrest server` (TLS) for the repo host | etcd, backup |
| `pgbouncer1..3` | Transaction pooling in front of local PostgreSQL; HTTP health listener on :8009 (pooler alive AND local Patroni role) for HAProxy | pgN |
| `haproxy` | Routes write/read/direct ports using the pooler health endpoint (wraps Patroni REST) | pgN, pgbouncerN |
| `backup` | pgBackRest repository (TLS server) + scheduled backups (supercronic) | pg1..3 |
| `api` | NestJS reference app demonstrating the integration patterns | haproxy |
| `migrate` | One-off job running TypeORM migrations via `:5002` before `api` starts | haproxy |
| monitoring profile | Prometheus, Alertmanager, Grafana, postgres_exporter, pgbouncer_exporter | all |

In the local testbed all of these run in one Compose project on one Docker network. In production, each DB VM runs `etcdN + pgN + pgbouncerN`; each app host runs `api + haproxy`; `backup` runs on a separate disk or VM.

### 3.2 Ports

| Port | Where | Purpose |
|---|---|---|
| 5000 | haproxy | Primary via PgBouncer — app writes and transactions |
| 5001 | haproxy | Replicas via PgBouncer, lag ≤ 1 MB; falls back to primary when no replica is healthy |
| 5002 | haproxy | Primary PostgreSQL directly (bypasses PgBouncer) — migrations, admin, `LISTEN/NOTIFY` |
| 7000 | haproxy (127.0.0.1) | Stats page + `/metrics` |
| 6432 / 8009 | pgbouncerN | Pooler / HAProxy health |
| 5432 / 8008 / 8432 | pgN | PostgreSQL / Patroni REST / pgBackRest TLS server |
| 2379 / 2380 | etcdN | Client / peer |

## 4. Patroni and PostgreSQL configuration

### 4.1 Patroni (DCS section)

| Setting | Value | Why |
|---|---|---|
| `ttl` / `loop_wait` / `retry_timeout` | 20 / 5 / 5 | Faster failover than defaults (30/10/10); satisfies `loop_wait + 2 × retry_timeout ≤ ttl` so an isolated leader demotes before its lock expires |
| `synchronous_mode` | `quorum` | Quorum commit; Patroni only promotes a node guaranteed to hold all acknowledged commits |
| `synchronous_node_count` | 1 | `ANY 1 (other two)` |
| `synchronous_mode_strict` | false | If both replicas die, writes continue (RPO risk is alerted, availability preserved) |
| `maximum_lag_on_failover` | 1 MB | Never promote a far-behind replica |
| `use_pg_rewind` / `use_slots` | true / true | Automatic rejoin of old primary; WAL retained per replica |
| `failsafe_mode` | true | If etcd is unavailable but all Patroni members can see each other, the primary keeps running instead of demoting |
| `watchdog.mode` | `off` (testbed), `automatic` (prod) | Docker on a laptop cannot use `/dev/watchdog`; on VMs, load `softdog` and map the device |
| `create_replica_methods` | `[pgbackrest, basebackup]` | New/broken replicas restore from the backup repo instead of loading the primary |
| `restore_command` | `pgbackrest --stanza=main archive-get %f "%p"` | Replicas that fall behind streaming catch up from the archive |
| Bootstrap `initdb` | `encoding: UTF8`, `data-checksums` | Required for safe `pg_rewind`; detects corruption |
| Bootstrap roles | Created by a `post_bootstrap` script (Patroni 4 removed `bootstrap.users`) | See §9.1 |

Patroni REST API: GET health endpoints are open on the internal network (HAProxy needs them); unsafe endpoints (POST/PATCH/DELETE) require basic auth from secrets.

### 4.2 PostgreSQL parameters

| Parameter | Value | Purpose |
|---|---|---|
| `wal_level`, `hot_standby` | `replica`, `on` | Streaming replication with readable replicas |
| `max_wal_senders`, `max_replication_slots` | 10, 10 | Headroom for replicas + backup |
| `wal_compression` | `lz4` | Less WAL over the network → lower lag |
| `wal_receiver_status_interval` | `1s` | Faster feedback, more accurate lag |
| `hot_standby_feedback` | `on` | Prevents replica query cancellations (watch for primary bloat) |
| `max_standby_streaming_delay` | `30s` | Bound how long replay waits for replica queries |
| `wal_keep_size` / `max_slot_wal_keep_size` | `1GB` / `10GB` | A dead replica's slot cannot fill the primary's disk |
| `synchronous_commit` | `on` | Commit waits for WAL flush on the quorum replica |
| `archive_mode` / `archive_command` / `archive_timeout` | `on` / `pgbackrest --stanza=main archive-push %p` / `60s` | Continuous WAL archive for PITR |
| `password_encryption` | `scram-sha-256` | — |
| `log_min_duration_statement`, `log_lock_waits`, `log_checkpoints` | `500ms`, `on`, `on` | Operability |
| `tcp_keepalives_idle/interval/count` | `60/10/6` | Detect dead client connections |
| Memory (`shared_buffers`, `effective_cache_size`, `work_mem`) | Testbed: 256MB / 768MB / 4MB. Prod: 25% / 75% of RAM; `work_mem` sized from `max_connections` | — |
| `max_connections` | 200 | See pool budget §6.6 |

Container settings for `pgN`: `shm_size: 512mb`, `stop_grace_period: 60s` (lets Patroni stop cleanly and release the leader lock), `restart: unless-stopped`, named volume for `PGDATA`.

## 5. Routing: HAProxy and PgBouncer

### 5.1 HAProxy (sidecar)

```
defaults
  mode tcp
  timeout connect 4s
  timeout client 30m
  timeout server 30m
  timeout check 2s
  option tcpka
  default-server inter 2s fall 2 rise 2 on-marked-down shutdown-sessions

listen primary            # :5000
  option httpchk OPTIONS /primary
  http-check expect status 200
  server pg1 pgbouncer1:6432 check port 8009
  # pg2, pg3 identical

frontend fe_replicas      # :5001
  use_backend be_primary_ro if { nbsrv(be_replicas) eq 0 }
  default_backend be_replicas

backend be_replicas
  balance leastconn
  option httpchk OPTIONS /replica?lag=1MB
  http-check expect status 200
  server pg1 pgbouncer1:6432 check port 8009
  # pg2, pg3 identical

backend be_primary_ro     # read fallback when no replica is healthy
  option httpchk OPTIONS /primary
  http-check expect status 200
  # same server lines as `listen primary`

listen primary_direct     # :5002
  option httpchk OPTIONS /primary
  http-check expect status 200
  server pg1 pg1:5432 check port 8008
  # pg2, pg3 identical
```

- `on-marked-down shutdown-sessions` cuts connections to a demoted node immediately so clients reconnect to the new primary.
- **PgBouncer liveness gap:** Patroni's check alone would keep routing to a node whose PgBouncer is dead. HAProxy health-checks `pgbouncerN:8009` instead: `health.sh` answers 200 only if PgBouncer responds on its unix socket **and** the local Patroni returns 200 for the same path (`/primary`, `/replica?lag=1MB`). A stopped pooler (connect failure) or frozen PgBouncer (probe timeout) therefore marks the node DOWN. *Design change (P2):* the originally specified `agent-check` was dropped because HAProxy ignores agent connect failures (`agent_status=L4TOUT`, server stays UP); only an explicit `down` reply counts, so it cannot detect a dead pooler. `primary_direct` (:5002) still checks Patroni directly.
- Stats and Prometheus endpoint bound to `127.0.0.1:7000`.

### 5.2 PgBouncer (per DB node)

| Setting | Value |
|---|---|
| `pool_mode` | `transaction` |
| `auth_type` / `auth_user` / `auth_query` | `scram-sha-256` / `pgbouncer_auth` / `SELECT * FROM pgbouncer.get_auth($1)` (SECURITY DEFINER; resolves only the `app` role — `migrator` uses `:5002` directly) |
| `max_client_conn` | 1000 |
| `default_pool_size` / `min_pool_size` / `reserve_pool_size` | 25 / 5 / 5 |
| `server_check_query` | `select 1` |
| `max_prepared_statements` | 200 |
| Upstream | `pgN:5432` (testbed), `127.0.0.1:5432` (prod) |

Custom image `images/pgbouncer/` = Alpine + PgBouncer + `socat` health listener (`health.sh`).

**Transaction-mode constraints (enforced by convention + review):** no session `SET`, no session advisory locks (use `pg_advisory_xact_lock`), no `LISTEN` (use `:5002`), no client startup parameters such as `statement_timeout` (PgBouncer rejects or drops them — set timeouts at role level, §9.1).

## 6. NestJS + TypeORM integration (reference app in `api/`)

The `api/` app is a reference implementation with a demo `orders` resource. Its `database/` module is designed to be copied into the real application unchanged.

### 6.1 DataSource

```ts
TypeOrmModule.forRootAsync({
  inject: [ConfigService],
  useFactory: (cfg: ConfigService): TypeOrmModuleOptions => {
    const credentials = {
      username: cfg.getOrThrow('DB_USER'),
      password: cfg.getOrThrow('DB_PASSWORD'),
      database: cfg.getOrThrow('DB_NAME'),
    };
    return {
    type: 'postgres',
    replication: {
      master: { host: cfg.getOrThrow('DB_HOST'), port: cfg.getOrThrow('DB_WRITE_PORT'), ...credentials }, // 5000
      slaves: [{ host: cfg.getOrThrow('DB_HOST'), port: cfg.getOrThrow('DB_READ_PORT'), ...credentials }], // 5001
    },
    extra: {
      max: 15,
      connectionTimeoutMillis: 5000,
      idleTimeoutMillis: 30000,
      keepAlive: true,
      query_timeout: 35000,          // client-side guard; server-side timeout is role-level
      application_name: 'api',
    },
    synchronize: false,
    migrationsRun: false,
    autoLoadEntities: true,
    };
  },
});
```

- Reads outside a transaction go to the slave pool (`:5001`); transactions and writes go to master (`:5000`) — TypeORM default behaviour.
- Environment is validated at boot with a schema (`@nestjs/config` + Joi). Missing/invalid config fails startup with a clear message.

### 6.2 `database/` module

| File | Responsibility |
|---|---|
| `transient-error.ts` | Pure function `isTransient(err)`. Retryable: SQLSTATE `57P01`, `57P02`, `57P03`, class `08`, `25006` (write hit a demoted primary), `40001`, `40P01`; Node errors `ECONNRESET`, `ECONNREFUSED`, `EPIPE`, `ETIMEDOUT`; messages starting "Connection terminated" (covers "unexpectedly" and "due to connection timeout") and "timeout exceeded when trying to connect" (pg pool connect timeout during failover). The cause chain (`driverError`, `cause`) is unwrapped |
| `backoff.ts` | Pure function: exponential backoff with full jitter, base 200 ms, cap 3.2 s |
| `transaction-runner.service.ts` | `run(work, opts)` — runs `work(em)` inside `dataSource.transaction`; on transient error retries the **whole unit of work** until a 30 s budget (> RTO) is spent. Logs code + attempt; increments `db_tx_retries_total{code}` |
| `db-router.service.ts` | `primary()` / `replica()` — explicit query runners for read-after-write paths |
| `database.module.ts` | Wires DataSource, runner, router; registers `poolErrorHandler` logging |

### 6.3 Idempotency (commit ambiguity)

If the connection drops during `COMMIT`, the outcome is unknown. Blind retry can duplicate a write. Critical writes therefore carry a client-supplied `idempotency_key` with a `UNIQUE` constraint. On retry, a unique violation (`23505`) on that constraint is treated as success and the existing row is returned. Retries happen only in `TransactionRunner` — never as a global HTTP interceptor.

*Implementation (P3):* the insert is `INSERT ... ON CONFLICT (idempotency_key) DO NOTHING RETURNING ...`, followed by a `SELECT` by key when no row came back. This is the in-transaction form of "treat `23505` as success" (a raised `23505` would abort the transaction and block the follow-up read). A replay with a different payload returns **409**. `POST /orders` returns 201 on first write and 200 on an idempotent replay.

### 6.4 Read-after-write

Default reads use replicas. Endpoints that must see a just-committed write (e.g. "create order → show order") read through `DbRouter.primary()`. Sync quorum (`synchronous_commit=on`) guarantees WAL flush on a replica, not replay, so replica reads may still be milliseconds stale.

### 6.4a API surface (P3)

| Endpoint | Behaviour |
|---|---|
| `POST /orders` | Body `{idempotencyKey, customerId, amountCents}` (camelCase, whitelisted, unknown fields → 400). 201 created / 200 replay / 409 key reused with other payload |
| `GET /orders/:id` | Replica by default; `?consistency=strong` reads the primary |
| `GET /orders?limit&offset` | Newest first, `limit` 1–100; same `consistency` switch |
| `GET /health/live`, `/health/ready`, `/metrics` | As §6.5; readiness error bodies never include driver messages |

### 6.5 Migrations, health, shutdown

- The `migrate` and `api` services are in Compose profile `app` (`COMPOSE_PROFILES=app docker compose up -d --build`) so the database tier (P1/P2) stays self-contained and testable alone. `migrate` uses `restart: on-failure:5` to ride out a primary that is still being elected.
- Migrations run in a one-off `migrate` service as the `migrator` role through `:5002`; `api` starts only after `migrate` completes (`service_completed_successfully`). `CREATE INDEX CONCURRENTLY` migrations use `transaction: false`.
- `@nestjs/terminus`: `/health/live` (process only — used by Docker healthcheck so DB failover never restarts app containers) and `/health/ready` (`SELECT 1` on primary, 1 s timeout; replica loss does not fail readiness because reads fall back to the primary).
- `app.enableShutdownHooks()`; DataSource destroyed on shutdown.
- `/metrics` via `prom-client`: `db_tx_retries_total`, `db_tx_failures_total`, `db_tx_duration_seconds`.

### 6.6 Connection budget

```
per app instance       = master max 15 + slave max 15 = 30 client connections
app_instances × 30     ≤ PgBouncer max_client_conn (1000)      → ≤ 33 instances
PgBouncer server conns ≈ default_pool_size 25 + reserve 5 per (db, user) per node
PostgreSQL max_connections 200 = app pools + migrator + monitor + replication + headroom
```

## 7. Backup and PITR

- `backup` container runs `pgbackrest server` (TLS) and holds `repo1` at `/var/lib/pgbackrest`, mounted from `BACKUP_PATH` (host disk) or a named volume.
- Each `pgN` runs the pgBackRest client (`repo1-host=backup`, `repo1-host-type=tls`, `archive-async=y`, spool dir) and a `pgbackrest server` so the repo host can run backups against it.
- Repo host config lists `pg1-host..pg3-host`; pgBackRest identifies the current primary automatically. `backup-standby=prefer` copies data files from a standby to spare the primary and falls back to the primary if none is available (so a scheduled backup never fails because replicas are down). Note: `pgbackrest check` still needs every configured host reachable; backups do not.
- Schedule (supercronic in `backup`): full weekly (Sun 02:00), differential daily (Mon–Sat 02:00). `repo1-retention-full=2`.
- Repo encryption: `repo1-cipher-type=aes-256-cbc`, passphrase from secrets.
- Stanza created by an idempotent bootstrap (`init.sh`) run inside the `backup` container once a primary exists (retried until it succeeds): `stanza-create`, `check`, first full backup. (A separate one-shot compose service was dropped because `docker compose up --wait` treats an exited container as a failure.)
- pgBackRest requires TLS keys owned by the service user or root; a root `tls-init` one-shot copies `secrets/pgbackrest/<host>/` into per-host volumes with the right owner and mode 0600.
- Replica creation: Patroni `pgbackrest` method runs `pgbackrest --stanza=main --delta --type=standby restore` (`no_leader`, `keep_data`), falling back to `basebackup` (used for the very first replicas, before the repo has a backup). Patroni blanks `restore_command` on the primary; it applies on replicas.
- The PITR drill restores in a scratch container with no network, the repo mounted read-only and archiving disabled, so it can never write to the live repo.
- TLS certs for pgBackRest come from `scripts/gen-certs.sh` (local CA) into `secrets/` (gitignored).
- `repo2` (S3-compatible offsite) block is present but commented; enabling it is env-only.
- **PITR drill (`scripts/pitr-drill.sh`):**
  1. Insert marker rows and record the timestamp.
  2. Drop the table.
  3. Restore into a scratch container with `--type=time --target=<timestamp>`.
  4. Verify the marker rows exist and the row count matches.

## 8. Monitoring and alerting (`compose.monitoring.yml`, profile `monitoring`)

Scrape targets: Patroni `/metrics` (8008), postgres_exporter (per node, `monitor` role), pgbouncer_exporter (per node), HAProxy built-in exporter, etcd `/metrics`, `api` `/metrics`, pgbackrest_exporter (backup age/status), node_exporter (filesystem usage of the data and backup volumes). Grafana dashboards and datasources are provisioned from files. Alertmanager routes to its UI in the testbed; the production receiver (Slack/email) is added in P7.

Testbed endpoints (all on 127.0.0.1): Prometheus `:9090`, Alertmanager `:9093`, Grafana `:3300` (`admin` / `GRAFANA_ADMIN_PASSWORD`). Start with `docker compose -f docker-compose.yml -f compose.monitoring.yml --profile monitoring up -d --build`.

*Design notes (P5):*
- **PgBouncer metrics:** the exporter logs in as `monitor` over TCP, so PgBouncer has `stats_users = monitor` and a stored credential for it in `userlist.txt` (read-only `SHOW` commands only; `admin_users` stays socket-only).
- **Backup age:** `pgbackrest_exporter` runs in an image built on the backup image (same pgBackRest binary), with the repo mounted read-only. `BackupTooOld` uses the newest backup of any type.
- **Failover detection:** `PatroniFailover` watches the cluster timeline, which advances on every promotion.
- **`HAProxyBackendDown`** covers `primary`, `primary_direct` and `be_primary_ro`. `be_replicas` is excluded because it may be empty while reads fall back to the primary.
- **Added beyond the table:** `TargetDown` (a dead exporter would silently blind the alerts that depend on it; `api` and `etcd` excluded) and an Alertmanager inhibit rule (`PostgresNoPrimary` suppresses `HAProxyBackendDown` and `SyncStandbyMissing`).
- **Testbed scrape/eval interval is 5 s** so alerts react within seconds; production 15 s is sufficient.
- **Disk usage in the testbed:** all Docker volumes share one host filesystem, so every volume reports the same percentage. On VMs each volume is its own filesystem.

| Alert | Condition | Severity |
|---|---|---|
| `PostgresNoPrimary` | No member with role `primary` for 30 s | critical |
| `SyncStandbyMissing` | No synchronous/quorum standby for 1 m | critical |
| `WalArchiveFailing` | `pg_stat_archiver.failed_count` increased in 5 m | critical |
| `BackupTooOld` | Last successful backup > 26 h | critical |
| `EtcdMemberDown` | Any etcd member down for 1 m | critical |
| `PatroniFailover` | Leader changed | warning |
| `ReplicaLagHigh` | Replay lag > 10 MB or > 10 s for 2 m | warning |
| `ReplicationSlotWalHigh` | Retained WAL > 5 GB | warning |
| `DiskUsageHigh` | Data or backup volume > 80% | warning |
| `PgBouncerClientsWaiting` | `cl_waiting > 0` for 1 m | warning |
| `HAProxyBackendDown` | Backend has 0 healthy servers for 30 s | critical |

## 9. Security

### 9.1 Roles

| Role | Privileges | Notes |
|---|---|---|
| `postgres` | superuser | Patroni only; never used by apps |
| `replicator` | `REPLICATION` | Streaming replication |
| `rewind` | Execute on `pg_ls_dir`, `pg_stat_file`, `pg_read_binary_file` | Patroni `pg_rewind` |
| `app` | DML on app schema | `ALTER ROLE app SET statement_timeout='30s', lock_timeout='5s', idle_in_transaction_session_timeout='60s'` |
| `migrator` | DDL on app schema | Used only by `migrate` via `:5002` |
| `pgbouncer_auth` | Execute `pgbouncer.get_auth()` | PgBouncer `auth_query` |
| `monitor` | `pg_monitor` | Exporters |
| `backup` | As required by pgBackRest | Backups |

### 9.2 Secrets and network

- All credentials in `.env` (gitignored) with a committed `.env.example`; production uses Docker secrets/files. Nothing hardcoded; services validate required secrets at startup.
- `pg_hba`: `scram-sha-256` only, restricted to the internal subnet; `replicator` only from DB node addresses.
- TLS in production: PostgreSQL server, etcd peer and client, Patroni REST, PgBouncer client side, pgBackRest (TLS is always on for pgBackRest, including the testbed).
- Only HAProxy ports are exposed on app hosts; stats/Grafana bind to `127.0.0.1`.

## 10. Failure behaviour matrix

| Event | Expected behaviour |
|---|---|
| Primary container killed | Leader lock expires (≤ 20 s); quorum replica promoted; HAProxy flips within ~4 s; total ≤ 30 s. Old primary on return runs `pg_rewind` and rejoins as replica |
| PostgreSQL crashes, Patroni alive | Patroni restarts PostgreSQL locally; no failover if it recovers before TTL |
| Primary network-partitioned | Cannot renew lock → demotes itself (read-only) before lock expiry; majority side elects new primary; no overlap |
| Planned switchover | Patroni demotes and promotes in seconds; no acknowledged writes lost |
| One replica down | Reads use the other replica; quorum standby is the remaining replica |
| Both replicas down | Writes continue (non-strict); `SyncStandbyMissing` alert (RPO risk); reads fall back to primary |
| One etcd member down | No impact (2/3 quorum) |
| Two etcd members down | `failsafe_mode`: primary keeps running while it can reach all Patroni members; no failover possible; critical alert |
| PgBouncer on a node down | Agent reports `down`; HAProxy removes the node; Docker restarts PgBouncer |
| HAProxy sidecar down | Only that app host affected; Docker restarts it |
| Replica lag > 1 MB | Removed from `:5001` pool until it catches up (via streaming or `archive-get`) |
| Dead replica holding a slot | WAL retention capped by `max_slot_wal_keep_size`; alert before disk fills |
| Backup repo unreachable | `archive-async` spools locally; `WalArchiveFailing` alert; writes continue |

## 11. Testing strategy

### 11.1 Application (`api/`, coverage ≥ 80%)

- **Unit:** `isTransient` classification table, backoff bounds/jitter, retry budget, `DbRouter` selection, idempotency handling of `23505`.
- **Integration:** Testcontainers PostgreSQL — `TransactionRunner` retries on injected `pg_terminate_backend`, idempotent create under duplicate retry, migrations apply cleanly.
- **E2E:** Supertest against the running app for `orders` endpoints and health.

### 11.2 Chaos suite (`scripts/chaos/`)

- `loadgen.ts` sends continuous writes (unique idempotency key + sequence number) and reads, logging every result to JSONL.
- `verify.ts`:
  - **RPO:** every acknowledged key exists in the DB, checked via `:5002`.
  - **Duplicates:** zero duplicate rows.
  - **RTO:** the longest window of continuous write failures.
- `split-brain-watch.sh` polls `pg_is_in_recovery()` on every node via `docker exec` every 500 ms and flags any overlap of two writable nodes.
- Network faults are injected with an ephemeral `nicolaka/netshoot` container sharing the target's network namespace, so production images carry no `NET_ADMIN` or `tc` tooling.
- Each run writes a Markdown report to `scripts/chaos/reports/`.

| # | Scenario | Pass criteria |
|---|---|---|
| 1 | `docker kill` primary under load | RTO ≤ 30 s, 0 acked writes lost, 0 duplicates |
| 2 | `patronictl switchover` under load | RTO ≤ 5 s, 0 acked writes lost |
| 3 | Disconnect primary from network | Old primary read-only before new promotion; split-brain watch reports 0 overlap |
| 4a / 4b | Kill 1 etcd / kill 2 etcd | No impact / primary holds via failsafe, alert fires |
| 5 | Kill quorum replica during writes | Commits continue on remaining replica, 0 acked writes lost |
| 6 | Kill HAProxy; kill PgBouncer on primary | Auto restart; health check reroutes |
| 7 | 200 ms `netem` delay on one replica | Replica leaves `:5001` pool; returns after delay removed |
| 8 | Restart old primary after #1 | Rejoins as replica via `pg_rewind`, streaming within 60 s |
| 9 | PITR drill | Marker data restored exactly |

## 12. Repository layout

```
docker-compose.yml            # etcd, pg, pgbouncer, haproxy, backup, migrate, api
compose.monitoring.yml        # prometheus, alertmanager, grafana, exporters (profile: monitoring)
.env.example
images/
  patroni/                    # Dockerfile, entrypoint.sh, patroni.yml template, post_bootstrap.sh
  pgbouncer/                  # Dockerfile, pgbouncer.ini template, health.sh
  backup/                     # Dockerfile, crontab
config/
  haproxy/haproxy.cfg
  pgbackrest/                 # client + repo configs
  prometheus/ alertmanager/ grafana/
api/                          # NestJS reference app
  src/config/ src/database/ src/health/ src/metrics/ src/orders/
scripts/
  gen-certs.sh  pitr-drill.sh
  chaos/                      # scenario scripts, loadgen.ts, verify.ts, split-brain-watch.sh, reports/
deploy/
  db-node/compose.yml         # production: per DB VM (etcdN + pgN + pgbouncerN)
  app-host/compose.yml        # production: api + haproxy
  backup-host/compose.yml
docs/
  specs/  runbooks/           # failover, switchover, restore, add/replace node, minor & major upgrade, cert rotation
```

## 13. Delivery phases

| Phase | Deliverable | Done when |
|---|---|---|
| P1 | etcd ×3 + Patroni ×3 (custom image, roles via post_bootstrap) | `patronictl list`: 1 leader, 2 replicas, `ANY 1` quorum over both; kill leader → new leader; old leader rejoins |
| P2 | PgBouncer ×3 + HAProxy | `:5000` hits primary, `:5001` hits replicas, `:5002` direct; flips on failover; dead/frozen pooler is routed around |
| P3 | NestJS reference app | Unit + integration + e2e green, coverage ≥ 80% |
| P4 | pgBackRest repo, schedule, `create_replica_methods`, PITR drill | Backup succeeds; PITR drill passes; replica rebuild from repo works |
| P5 | Monitoring + alerts | Dashboards load; failover and lag alerts fire during a manual test |
| P6 | Chaos suite | All scenarios in §11.2 pass with reports |
| P7 | Production deployment kit + runbooks | `deploy/` compose files, TLS everywhere, watchdog, runbooks reviewed |

## 14. Production deployment notes

- 3 DB VMs in the same region, separate hosts/AZs, inter-node RTT < 2 ms (sync commit latency depends on it).
- Use `network_mode: host` for `etcd`, `pg`, `pgbouncer` on VMs to avoid NAT/advertised-address issues; firewall restricts ports to cluster members and app hosts.
- `chrony` on every VM, SSD-backed volume dedicated to `PGDATA`.
- Load `softdog`, map `/dev/watchdog` into `pgN`, set Patroni `watchdog.mode: automatic` (move to `required` after validation).
- App hosts run `deploy/app-host/compose.yml`; HAProxy lists the 3 DB VM IPs.
- Backup repo on a separate disk or VM; enabling offsite `repo2` is strongly recommended.

## 15. Out of scope

Kubernetes/operators, multi-region DR (`standby_cluster`), logical replication/CDC, Citus/sharding, automated major-version upgrades (documented as a runbook only).

## 16. Risks and accepted trade-offs

| Risk | Mitigation / status |
|---|---|
| Backup repo on local disk/volume: a host or disk loss destroys DB and backups together | **Accepted for now by owner.** Production must use a separate disk/VM; `repo2` S3 ready to enable |
| `hot_standby_feedback` can bloat the primary if replica queries run long | Role-level `statement_timeout`; bloat and long-query monitoring |
| Sync commit adds one network round-trip per commit | Same-region VMs, quorum mode (fastest replica acknowledges) |
| `failsafe_mode` keeps primary up during etcd outage but blocks failover | Critical etcd alerts; runbook for etcd recovery |
| PgBouncer transaction-mode feature limits | Conventions in §5.2; `:5002` for session features |
| Replica reads may be milliseconds stale | `DbRouter.primary()` for read-after-write paths |
| Laptop testbed cannot use watchdog or separate hosts | Validated in P7 on VMs |
