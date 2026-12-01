-- Prints the CREATE TABLE statements of the zabbix database including the table UUIDs.
-- Replicas find each other through the Keeper path /clickhouse/tables/{uuid}/{shard},
-- so a new node must create its tables with the same UUIDs as the existing nodes.
-- Local tables come first, Distributed tables last.
SELECT replaceRegexpOne(
         create_table_query,
         '^CREATE TABLE (\\S+)',
         concat('CREATE TABLE \\1 UUID \'', toString(uuid), '\'')
       ) || ';'
FROM system.tables
WHERE database = 'zabbix'
ORDER BY engine = 'Distributed', name
FORMAT TSVRaw
