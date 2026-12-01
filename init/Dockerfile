# The schema scripts shipped with Zabbix need bash and curl.
# The Alpine-based Zabbix server image has bash but no curl, so add it here.
ARG ZABBIX_VERSION=8.0-alpine-latest
FROM zabbix/zabbix-server-pgsql:${ZABBIX_VERSION}
USER root
RUN apk add --no-cache curl
COPY init-clickhouse.sh /init-clickhouse.sh
ENTRYPOINT ["/bin/bash", "/init-clickhouse.sh"]
