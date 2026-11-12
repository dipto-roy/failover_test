ARG ALPINE_VERSION=3.22
FROM alpine:${ALPINE_VERSION}

ARG PGBOUNCER_VERSION=1.24.0-r0
RUN apk add --no-cache \
      "pgbouncer=${PGBOUNCER_VERSION}" postgresql17-client socat curl gettext-envsubst \
 && addgroup -S pgbouncer && adduser -S -G pgbouncer -h /var/empty -s /sbin/nologin pgbouncer \
 && install -d -o pgbouncer -g pgbouncer -m 0750 /etc/pgbouncer \
 && install -d -o pgbouncer -g pgbouncer -m 0755 /run/pgbouncer \
 && rm -f /etc/pgbouncer/pgbouncer.ini /etc/pgbouncer/userlist.txt

COPY --chmod=0755 entrypoint.sh health.sh /opt/pgbouncer/
COPY --chmod=0644 pgbouncer.ini.tpl /opt/pgbouncer/pgbouncer.ini.tpl

USER pgbouncer
EXPOSE 6432 8009
# Healthy only when the pooler accepts connections AND the health listener is up.
HEALTHCHECK --interval=5s --timeout=3s --start-period=5s --retries=6 \
  CMD pg_isready -q -h /run/pgbouncer -p 6432 -d pgbouncer -U pgbouncer -t 2 && nc -z 127.0.0.1 8009
ENTRYPOINT ["/opt/pgbouncer/entrypoint.sh"]
