# pgbackrest_exporter needs the same pgbackrest binary as the repo host (it shells out to `pgbackrest info`),
# so build on the backup image and copy in only the exporter binary.
ARG POSTGRES_VERSION=17.11
ARG PGBACKREST_EXPORTER_IMAGE=woblerr/pgbackrest_exporter:v0.25.0
FROM ${PGBACKREST_EXPORTER_IMAGE} AS exporter

FROM pgha/backup:${POSTGRES_VERSION}
COPY --from=exporter /etc/pgbackrest/pgbackrest_exporter /usr/local/bin/pgbackrest_exporter
USER postgres
EXPOSE 9854
# Replaces the inherited repo-host healthcheck (server-ping): this container runs no pgBackRest server.
HEALTHCHECK --interval=10s --timeout=5s --start-period=10s --retries=6 \
  CMD curl -fsS -o /dev/null http://127.0.0.1:9854/metrics || exit 1
ENTRYPOINT ["/usr/local/bin/pgbackrest_exporter", "--web.listen-address=:9854", "--collect.interval=30", "--backrest.stanza-include=main"]
