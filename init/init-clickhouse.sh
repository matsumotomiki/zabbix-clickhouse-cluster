#!/bin/bash
# One-shot setup of the Zabbix history schema on the ClickHouse cluster.
# Safe to run again: it does nothing when the tables already exist.
set -euo pipefail

CLUSTER=zabbix_cluster
CH_URL=http://ch1:8123
SCRIPTS=/usr/share/doc/zabbix-server-postgresql/clickhouse

admin() {
	curl -sS --fail-with-body -u "default:${CLICKHOUSE_ADMIN_PASSWORD}" "$CH_URL" --data-binary "$1"
}

echo "Waiting for all nodes of cluster '$CLUSTER'..."
until admin "SELECT count() FROM clusterAllReplicas('$CLUSTER', system.one)" > /dev/null 2>&1; do
	sleep 2
done

# The zabbix database is created by every node at startup (see clickhouse/startup.xml).
# It uses the Replicated engine: table definitions are stored in Keeper, so a node added
# later gets all tables (with the same UUIDs) without any manual step.
missing=$(admin "SELECT count() FROM system.clusters WHERE cluster = '$CLUSTER'
	AND host_name NOT IN (SELECT hostName() FROM clusterAllReplicas('$CLUSTER', system.databases) WHERE name = 'zabbix')")
if [ "$missing" != "0" ]; then
	echo "ERROR: the zabbix database is missing on $missing node(s); check clickhouse/startup.xml." >&2
	exit 1
fi

echo "Creating user..."
# Users and grants live in Keeper (see clickhouse/access.xml), so no ON CLUSTER here.
# ignore_on_cluster_for_replicated_database lets the Zabbix schema scripts, which use
# ON CLUSTER, run against a Replicated database.
admin "CREATE USER IF NOT EXISTS zabbix IDENTIFIED WITH sha256_password BY '${ZABBIX_CH_PASSWORD}'
	SETTINGS ignore_on_cluster_for_replicated_database = 1" > /dev/null
admin "GRANT
	CREATE, ALTER, DROP, INSERT, SELECT, UPDATE, OPTIMIZE ON zabbix.*,
	TABLE ENGINE ON Distributed,
	CLUSTER ON *.*
	TO zabbix" > /dev/null

if [ "$(admin "SELECT count() FROM system.tables WHERE database = 'zabbix' AND name = 'history'")" != "0" ]; then
	echo "History tables already exist, nothing to do."
	exit 0
fi

echo "Creating history tables (TTL ${HISTORY_TTL_SECONDS}s, partition ${HISTORY_PARTITION})..."
"$SCRIPTS/history_all.sh" \
	--server "$CH_URL" \
	--db zabbix --user zabbix --password "${ZABBIX_CH_PASSWORD}" \
	--engine "ReplicatedMergeTree()" \
	--cluster "$CLUSTER" \
	--ttl "${HISTORY_TTL_SECONDS}" \
	--partition "${HISTORY_PARTITION}"

# history_all.sh does not fail on ClickHouse errors, so check the result:
# every node must have 6 local tables and 6 Distributed tables.
bad=$(admin "SELECT count() FROM (
	SELECT hostName() AS host, count() AS tables
	FROM clusterAllReplicas('$CLUSTER', system.tables)
	WHERE database = 'zabbix'
	GROUP BY host
	HAVING tables != 12)")
nodes=$(admin "SELECT uniqExact(hostName()) FROM clusterAllReplicas('$CLUSTER', system.tables) WHERE database = 'zabbix'")
total=$(admin "SELECT count() FROM system.clusters WHERE cluster = '$CLUSTER'")

if [ "$bad" != "0" ] || [ "$nodes" != "$total" ]; then
	echo "ERROR: history tables were not created on every node." >&2
	exit 1
fi

echo "Done: history tables created on $nodes nodes."
