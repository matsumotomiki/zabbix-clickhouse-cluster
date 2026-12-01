-- NOT needed with this repository's setup: the zabbix database uses the Replicated engine,
-- so a new node gets all tables (with the same UUIDs) from a single CREATE DATABASE statement.
--
-- Kept as a reference for clusters whose zabbix database was created the regular way
-- (as in the Zabbix documentation). There, a new node must create every table by hand
-- with the same UUID as on the existing nodes, because replicas find each other through
-- the Keeper path /clickhouse/tables/{uuid}/{shard}. This query prints those CREATE TABLE
-- statements, local tables first and Distributed tables last.
SELECT replaceRegexpOne(
         create_table_query,
         '^CREATE TABLE (\\S+)',
         concat('CREATE TABLE \\1 UUID \'', toString(uuid), '\'')
       ) || ';'
FROM system.tables
WHERE database = 'zabbix'
ORDER BY engine = 'Distributed', name
FORMAT TSVRaw
