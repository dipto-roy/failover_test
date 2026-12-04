scope: "${PATRONI_SCOPE}"
name: "${PATRONI_NAME}"
namespace: /service

restapi:
  listen: 0.0.0.0:8008
  connect_address: "${PATRONI_NAME}:8008"
  # GET health endpoints stay open for HAProxy; unsafe methods need these credentials.
  authentication:
    username: patroni
    password: "${PATRONI_API_PASSWORD}"

ctl:
  insecure: true

etcd3:
  hosts: "${DCS_ETCD3_HOSTS}"

# NOTE: bootstrap.dcs is applied once at cluster creation; later changes need `patronictl edit-config`.
bootstrap:
  dcs:
    ttl: 20
    loop_wait: 5
    retry_timeout: 5
    maximum_lag_on_failover: 1048576
    synchronous_mode: quorum
    synchronous_node_count: 1
    synchronous_mode_strict: false
    failsafe_mode: true
    postgresql:
      use_pg_rewind: true
      use_slots: true
      parameters:
        wal_level: replica
        hot_standby: "on"
        max_wal_senders: 10
        max_replication_slots: 10
        wal_compression: lz4
        wal_receiver_status_interval: 1s
        hot_standby_feedback: "on"
        max_standby_streaming_delay: 30s
        wal_keep_size: 1GB
        max_slot_wal_keep_size: 10GB
        synchronous_commit: "on"
        archive_mode: "on"
        archive_command: "pgbackrest --stanza=main archive-push %p"
        archive_timeout: 60s
        restore_command: 'pgbackrest --stanza=main archive-get %f "%p"'
        password_encryption: scram-sha-256
        log_min_duration_statement: 500ms
        log_lock_waits: "on"
        log_checkpoints: "on"
        tcp_keepalives_idle: 60
        tcp_keepalives_interval: 10
        tcp_keepalives_count: 6
        shared_buffers: ${PG_SHARED_BUFFERS}
        effective_cache_size: ${PG_EFFECTIVE_CACHE_SIZE}
        work_mem: ${PG_WORK_MEM}
        max_connections: ${PG_MAX_CONNECTIONS}
  initdb:
    - encoding: UTF8
    - data-checksums
  post_bootstrap: /opt/patroni/post_bootstrap.sh

postgresql:
  listen: 0.0.0.0:5432
  connect_address: "${PATRONI_NAME}:5432"
  data_dir: /var/lib/postgresql/data/pgdata
  bin_dir: /usr/lib/postgresql/${PG_MAJOR}/bin
  authentication:
    superuser:
      username: postgres
      password: "${POSTGRES_SUPERUSER_PASSWORD}"
    replication:
      username: replicator
      password: "${REPLICATION_PASSWORD}"
    rewind:
      username: rewind
      password: "${REWIND_PASSWORD}"
  pg_hba:
    - local all postgres peer
    - local all all scram-sha-256
    - host all all 127.0.0.1/32 scram-sha-256
    - host replication replicator 127.0.0.1/32 scram-sha-256
${PATRONI_REPLICATION_HBA}    - host all app,migrator,monitor,pgbouncer_auth ${PATRONI_SUBNET} scram-sha-256
  # Rebuild from the backup repo first (no load on the primary); fall back to basebackup,
  # which is also what bootstraps the very first replicas before the repo has a backup.
  create_replica_methods:
    - pgbackrest
    - basebackup
  pgbackrest:
    command: pgbackrest --stanza=main --delta --type=standby restore
    keep_data: true
    no_leader: true
    no_params: true
  basebackup:
    max-rate: 100M
    checkpoint: fast

watchdog:
  mode: ${PATRONI_WATCHDOG_MODE}

tags:
  nofailover: false
  noloadbalance: false
  clonefrom: false
  nosync: false
