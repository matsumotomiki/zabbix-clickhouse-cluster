#!/bin/bash
# Adds ch5 (replica of shard 1) and ch6 + ch7 (new shard 3) to the running cluster.
# Run from the repository root:  ./examples/add-nodes/add-nodes.sh
#
# Users and table definitions are shared through Keeper, so the only SQL needed
# on a new node is one CREATE DATABASE statement.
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

echo "== 2/4 Create the database on the new nodes (same Keeper path as the existing nodes)"
for node in "${NEW_NODES[@]}"; do
	client "$node" -q "CREATE DATABASE IF NOT EXISTS zabbix
		ENGINE = Replicated('/clickhouse/databases/zabbix', '{shard}', '{replica}')"
	until [ "$(client "$node" -q "SELECT count() FROM system.tables WHERE database = 'zabbix'")" = "12" ]; do
		sleep 1
	done
	users=$(client "$node" -q "SELECT count() FROM system.users WHERE name = 'zabbix'")
	echo "   $node: 12 tables, zabbix user visible: $users"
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
