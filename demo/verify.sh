#!/usr/bin/env bash
# Check the views against real LDR: for every table in the demo database, try
# CREATE LOGICAL REPLICATION STREAM in immediate and transactional mode and
# compare the outcome with ldr_limitations_full's prediction.
#
#   demo/up.sh && demo/verify.sh
#
# Expects the demo cluster from demo/up.sh (databases ldrcheck and
# ldrcheck_dst, external connection 'self'). Every stream it creates is
# cancelled again, along with its source-side history-retention job, and the
# dead-letter-queue tables are dropped. Exit code 1 if any prediction is wrong.
set -uo pipefail
COCKROACH_BIN="${COCKROACH_BIN:-cockroach}"
PORT="${PORT:-26411}"
SQL="$COCKROACH_BIN sql --insecure --host=localhost:$PORT"

REPL_JOBS="job_type IN ('LOGICAL REPLICATION', 'REPLICATION STREAM PRODUCER')"
count_jobs() {  # $1 = SQL list of statuses
  $SQL --format=tsv -e "SELECT count(*) FROM [SHOW JOBS] WHERE $REPL_JOBS AND status IN $1" | tail -1
}

TABLES=$($SQL -d ldrcheck --format=tsv -e "SELECT table_name FROM [SHOW TABLES] WHERE type='table' ORDER BY 1" | tail -n +2)
mismatches=0; pairs=0
printf "%-16s %-13s %-7s %-7s %s\n" TABLE MODE VIEW ACTUAL RESULT
for tb in $TABLES; do
  for mode in immediate transactional; do
    n=$($SQL -d ldrcheck --format=tsv -e "SELECT count(*) FROM ldr_limitations_full WHERE table_name='$tb' AND blocks_$mode" | tail -1)
    predicted=$([[ "$n" -gt 0 ]] && echo reject || echo accept)
    opts="MODE='$mode'"
    [[ $mode == transactional ]] && opts="$opts, CURSOR='now', ON_CONSTRAINT_CONFLICT='dlq', DLQ=dlq.x"
    out=$($SQL -d ldrcheck_dst --format=tsv -e "CREATE LOGICAL REPLICATION STREAM FROM TABLE ldrcheck.public.$tb ON 'external://self' INTO TABLE ldrcheck_dst.public.$tb WITH $opts" 2>&1)
    if grep -q ERROR <<<"$out"; then
      actual=reject; msg=$(grep -m1 ERROR <<<"$out" | cut -c8-110)
    else
      actual=accept; msg=""
      $SQL -e "CANCEL JOB $(tail -1 <<<"$out")" >/dev/null 2>&1
    fi
    pairs=$((pairs+1))
    if [[ $predicted == "$actual" ]]; then result=ok; else result=MISMATCH; mismatches=$((mismatches+1)); fi
    printf "%-16s %-13s %-7s %-7s %-8s %s\n" "$tb" "$mode" "$predicted" "$actual" "$result" "$msg"
  done
done

# Clean up: cancel every replication job this run left behind (streams and
# their source-side history-retention jobs), wait until none is still running,
# then drop the dead-letter-queue tables.
LIVE="('running', 'pending', 'paused', 'pause-requested')"
for _ in $(seq 1 90); do
  $SQL -e "CANCEL JOBS (SELECT job_id FROM [SHOW JOBS] WHERE $REPL_JOBS AND status IN $LIVE)" >/dev/null 2>&1
  [[ "$(count_jobs "$LIVE")" == 0 ]] && break
  sleep 2
done
$SQL -d ldrcheck_dst -e "DROP TABLE IF EXISTS dlq.x_entries, dlq.x_descriptors" >/dev/null 2>&1
still_live=$(count_jobs "$LIVE")
finishing=$(count_jobs "('cancel-requested', 'reverting')")
echo
echo "cleanup: $still_live replication jobs still running, $finishing finishing cancellation in the background"

echo "$pairs table/mode pairs checked, $mismatches mismatches"
[[ $mismatches -eq 0 ]]
