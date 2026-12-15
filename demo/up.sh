#!/usr/bin/env bash
# Start a single-node insecure cluster with the LDR-limitation test tables and
# the ldr_limitations view installed.
#
#   demo/up.sh          # start (idempotent; reuses existing data)
#   demo/up.sh --reset  # wipe and rebuild
#   demo/down.sh [--wipe]
#
# Databases:
#   ldrcheck      test tables + ldr_limitations view
#   ldrcheck_dst  same tables, for trying real CREATE LOGICAL REPLICATION STREAM
#                 (external connection 'self' points at ldrcheck)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
COCKROACH_BIN="${COCKROACH_BIN:-cockroach}"
PORT="${PORT:-26411}"
HTTP_PORT="${HTTP_PORT:-8411}"
STORE="$HERE/data"
SQL="$COCKROACH_BIN sql --insecure --host=localhost:$PORT"

if [[ "${1:-}" == "--reset" ]]; then "$HERE/down.sh" --wipe || true; fi

if ! $SQL -e "SELECT 1" >/dev/null 2>&1; then
  $COCKROACH_BIN start-single-node --insecure \
    --listen-addr="localhost:$PORT" --http-addr="localhost:$HTTP_PORT" \
    --store="path=$STORE" --locality=region=us-east1 \
    --pid-file="$HERE/cockroach.pid" --background >/dev/null 2>&1
  until $SQL -e "SELECT 1" >/dev/null 2>&1; do sleep 1; done
fi

if [[ "$($SQL --format=tsv -e "SELECT count(*) FROM [SHOW DATABASES] WHERE database_name='ldrcheck'" | tail -1)" == "0" ]]; then
  $SQL -e "SET CLUSTER SETTING kv.rangefeed.enabled = true" >/dev/null
  for db in ldrcheck ldrcheck_dst; do
    $SQL -e "CREATE DATABASE $db PRIMARY REGION \"us-east1\"" >/dev/null
    $SQL -d "$db" -f "$HERE/fixtures.sql" >/dev/null 2>&1
  done
  $SQL -e "CREATE SCHEMA ldrcheck_dst.dlq;
           CREATE EXTERNAL CONNECTION self AS 'postgresql://root@localhost:$PORT/ldrcheck?sslmode=disable'" >/dev/null
fi
# Always (re)install the view so edits to the .sql file are picked up.
$SQL -d ldrcheck -f "$HERE/../ldr_table_check.sql" >/dev/null 2>&1

echo "Cluster up: $($SQL --format=tsv -e 'SELECT version()' | tail -1 | cut -d' ' -f1-3)"
echo "  tables in ldrcheck:  $($SQL --format=tsv -d ldrcheck -e "SELECT count(*) FROM [SHOW TABLES] WHERE type='table'" | tail -1)"
echo "  ldr_limitations rows: $($SQL --format=tsv -d ldrcheck -e 'SELECT count(*) FROM ldr_limitations' | tail -1)  (ldr_limitations_full: $($SQL --format=tsv -d ldrcheck -e 'SELECT count(*) FROM ldr_limitations_full' | tail -1))"
echo
echo "Connect:  $COCKROACH_BIN sql --insecure --host=localhost:$PORT -d ldrcheck"
echo "URL:      postgresql://root@localhost:$PORT/ldrcheck?sslmode=disable"
echo "DB Console: http://localhost:$HTTP_PORT"
