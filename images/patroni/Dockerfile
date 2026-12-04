ARG POSTGRES_VERSION=17.11
FROM postgres:${POSTGRES_VERSION}

ARG PATRONI_VERSION=4.1.5
ARG PSYCOPG_VERSION=3.3.9
ARG PGBACKREST_VERSION=2.60.1-1.pgdg13+1

RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-venv gettext-base curl procps "pgbackrest=${PGBACKREST_VERSION}" \
 && rm -rf /var/lib/apt/lists/* \
 && python3 -m venv /opt/patroni/venv \
 && /opt/patroni/venv/bin/pip install --no-cache-dir \
      "patroni[etcd3]==${PATRONI_VERSION}" "psycopg[binary]==${PSYCOPG_VERSION}" \
 && ln -s /opt/patroni/venv/bin/patroni /usr/local/bin/patroni \
 && ln -s /opt/patroni/venv/bin/patronictl /usr/local/bin/patronictl \
 && install -d -o postgres -g postgres -m 0750 /etc/patroni \
 && install -d -o postgres -g postgres -m 0750 /var/log/pgbackrest /var/spool/pgbackrest /etc/pgbackrest

COPY --chmod=0755 entrypoint.sh post_bootstrap.sh /opt/patroni/
COPY --chmod=0644 patroni.yml.tpl /opt/patroni/patroni.yml.tpl

USER postgres
EXPOSE 5432 8008 8432
HEALTHCHECK --interval=5s --timeout=3s --start-period=30s --retries=12 \
  CMD curl -fsS http://127.0.0.1:8008/health || exit 1
ENTRYPOINT ["/opt/patroni/entrypoint.sh"]
