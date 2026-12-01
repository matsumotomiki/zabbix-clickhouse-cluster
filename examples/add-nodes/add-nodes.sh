#!/bin/bash
# Adds ch5 (replica of shard 1) and ch6 + ch7 (new shard 3) to the running cluster.
# Run from the repository root:  ./examples/add-nodes/add-nodes.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

set -a; . ./.env; set +a

DC=(docker compose -f docker-compose.yml -f examples/add-nodes/docker-compose.add-nodes.yml)
NEW_NODES=(ch5 ch6 ch7)

client() { # client <node> [clickhouse-client args...]
	local node=$1; shift
	"${DC[@]}" exec -T "$node" clickhouse-client --password "$CLICKHOUSE_ADMIN_PASSWORD" "$@"
}

echo "== 1/4 Start the new nodes (they already know the expanded cluster layout)"
"${DC[@]}" up -d --wait "${NEW_NODES[@]}"

echo "== 2/4 Create database, user and tables on the new nodes"
# history_all.sh cannot be used here: it fails when tables exist and would not reuse the UUIDs.
ddl=$(client ch1 < examples/add-nodes/export-ddl-with-uuid.sql)
for node in "${NEW_NODES[@]}"; do
	client "$node" -q "CREATE DATABASE IF NOT EXISTS zabbix"
	client "$node" -q "CREATE USER IF NOT EXISTS zabbix IDENTIFIED WITH sha256_password BY '${ZABBIX_CH_PASSWORD}'"
	client "$node" -q "GRANT CREATE, ALTER, DROP, INSERT, SELECT, UPDATE, OPTIMIZE ON zabbix.*, TABLE ENGINE ON Distributed, CLUSTER ON *.* TO zabbix"
	if [ "$(client "$node" -q "SELECT count() FROM system.tables WHERE database = 'zabbix'")" = "0" ]; then
		client "$node" --multiquery <<< "$ddl"
	fi
	echo "   $node: $(client "$node" -q "SELECT count() FROM system.tables WHERE database = 'zabbix'") tables"
done

echo "== 3/4 Tell the existing nodes about the new layout (ClickHouse reloads it without a restart)"
# cp overwrites the file in place, so the containers that mount it see the change.
cp examples/add-nodes/cluster-expanded.xml clickhouse/cluster.xml
until [ "$(client ch1 -q "SELECT count() FROM system.clusters WHERE cluster = 'zabbix_cluster'")" = "7" ]; do
	sleep 2
done

echo "== 4/4 Add the new nodes to the load balancer"
cp examples/add-nodes/haproxy-expanded.cfg haproxy/haproxy.cfg
"${DC[@]}" kill -s HUP ch-lb

echo
echo "Cluster layout now:"
client ch1 -q "SELECT shard_num, groupArray(host_name) AS nodes FROM system.clusters WHERE cluster = 'zabbix_cluster' GROUP BY shard_num ORDER BY shard_num FORMAT PrettyCompactMonoBlock"
