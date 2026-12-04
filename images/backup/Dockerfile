# Repo host: pgBackRest TLS server + scheduled backups (supercronic).
# Built on the same PostgreSQL image as the DB nodes so pgBackRest and PG binaries match exactly
# (also used for the PITR drill's scratch restore).
ARG POSTGRES_VERSION=17.11
FROM postgres:${POSTGRES_VERSION}

ARG PGBACKREST_VERSION=2.60.1-1.pgdg13+1
ARG SUPERCRONIC_VERSION=v0.2.52
ARG SUPERCRONIC_SHA256_AMD64=e618162b8c48b42027460defcfebf68349011c99c65e263a9965623a035be48f
ARG SUPERCRONIC_SHA256_ARM64=24b5a952bd025cb4d49f900b9c68e3d7c525e155296b08457cb9bc6514be2a1d
ARG TARGETARCH

RUN apt-get update \
 && apt-get install -y --no-install-recommends "pgbackrest=${PGBACKREST_VERSION}" curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && case "${TARGETARCH:-$(dpkg --print-architecture)}" in \
      amd64) SHA="$SUPERCRONIC_SHA256_AMD64" ;; \
      arm64) SHA="$SUPERCRONIC_SHA256_ARM64" ;; \
      *) echo "unsupported arch" >&2; exit 1 ;; \
    esac \
 && curl -fsSL -o /usr/local/bin/supercronic \
      "https://github.com/aptible/supercronic/releases/download/${SUPERCRONIC_VERSION}/supercronic-linux-${TARGETARCH:-$(dpkg --print-architecture)}" \
 && echo "${SHA}  /usr/local/bin/supercronic" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/supercronic \
 && install -d -o postgres -g postgres -m 0750 /var/lib/pgbackrest /var/log/pgbackrest /etc/pgbackrest \
 && install -d -o postgres -g postgres -m 0700 /var/lib/pgbackrest-scratch

COPY --chmod=0755 entrypoint.sh init.sh /opt/backup/
COPY --chmod=0644 crontab /opt/backup/crontab

USER postgres
EXPOSE 8432
HEALTHCHECK --interval=10s --timeout=5s --start-period=10s --retries=6 \
  CMD pgbackrest server-ping --tls-server-address=127.0.0.1 || exit 1
ENTRYPOINT ["/opt/backup/entrypoint.sh"]
