#!/usr/bin/env bash
# Integration tests for ldr_table_check.sql against the official
# cockroachdb/cockroach Docker image. Used by CI on every pull request; runs
# the same way locally:
#
#   tests/run.sh                                  # default image
#   IMAGE=cockroachdb/cockroach:latest-v26.4 tests/run.sh
#   UPDATE_GOLDEN=1 tests/run.sh                  # rewrite tests/expected/*
#
# Requires Docker (or Podman with a docker alias) and python3.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${IMAGE:-cockroachdb/cockroach:v26.4.2}"
export PORT="${PORT:-26431}" HTTP_PORT="${HTTP_PORT:-8431}"
export CRDB_CONTAINER="${CRDB_CONTAINER:-ldr-table-check-test}"
export COCKROACH_BIN="$ROOT/tests/cockroach-in-docker.sh"
SQL="$COCKROACH_BIN sql --insecure --host=localhost:$PORT"
GOLDEN="$ROOT/tests/expected/ldr_limitations_full.tsv"

failures=0
pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" | sed 's/^/        /'; failures=$((failures+1)); }
section() { printf '\n== %s\n' "$1"; }

cleanup() { docker rm -f "$CRDB_CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT

section "Start $IMAGE"
cleanup
# Bypass the image entrypoint (it requires port 26257): the demo's external
# connection dials localhost:$PORT from inside the server, so the port must be
# the same inside and outside the container.
docker run -d --name "$CRDB_CONTAINER" \
  -p "$PORT:$PORT" -p "$HTTP_PORT:$HTTP_PORT" \
  -v "$ROOT:$ROOT:ro" \
  --entrypoint /cockroach/cockroach \
  "$IMAGE" start-single-node --insecure \
  --listen-addr=":$PORT" --advertise-addr="localhost:$PORT" --http-addr=":$HTTP_PORT" \
  --locality=region=us-east1 >/dev/null || { echo "could not start container"; exit 1; }
for _ in $(seq 1 60); do $SQL -e "SELECT 1" >/dev/null 2>&1 && break; sleep 1; done
$SQL -e "SELECT 1" >/dev/null 2>&1 || { echo "cluster did not become ready"; docker logs "$CRDB_CONTAINER" | tail -20; exit 1; }
echo "  $($SQL --format=tsv -e 'SELECT version()' | tail -1 | cut -d' ' -f1-3)"

section "Set up demo databases (demo/up.sh)"
if out=$("$ROOT/demo/up.sh" 2>&1); then pass "demo/up.sh"; else fail "demo/up.sh" "$out"; exit 1; fi
tables=$($SQL -d ldrcheck --format=tsv -e "SELECT count(*) FROM [SHOW TABLES] WHERE type='table'" | tail -1)
if [[ "$tables" == 36 ]]; then pass "36 test tables created"; else fail "expected 36 test tables, got $tables"; fi

section "Install"
if out=$($SQL -d ldrcheck -f "$ROOT/ldr_table_check.sql" 2>&1); then pass "script re-runs cleanly (replaces views)"; else fail "re-running the script" "$out"; fi
for v in ldr_limitations ldr_limitations_full; do
  if $SQL -d ldrcheck -e "SELECT count(*) FROM $v" >/dev/null 2>&1; then pass "view $v queryable"; else fail "view $v queryable"; fi
done

section "Results (golden file)"
actual=$($SQL -d ldrcheck --format=tsv -e "SELECT * FROM ldr_limitations_full ORDER BY schema_name, table_name, limitation, detail, blocks_transactional, blocks_immediate")
if [[ "${UPDATE_GOLDEN:-0}" == 1 ]]; then
  printf '%s\n' "$actual" > "$GOLDEN"; pass "golden file updated: ${GOLDEN#"$ROOT"/}"
elif diff_out=$(diff <(cat "$GOLDEN") <(printf '%s\n' "$actual")); then
  pass "ldr_limitations_full matches ${GOLDEN#"$ROOT"/} ($(($(wc -l < "$GOLDEN") - 1)) rows)"
else
  fail "ldr_limitations_full differs from golden file (< expected, > actual)" "$diff_out"
fi
extra=$($SQL -d ldrcheck --format=tsv -e "
  (SELECT table_name, limitation FROM ldr_limitations_full WHERE limitation <> 'multiple column families'
   EXCEPT ALL SELECT table_name, limitation FROM ldr_limitations)
  UNION ALL
  (SELECT table_name, limitation FROM ldr_limitations
   EXCEPT ALL SELECT table_name, limitation FROM ldr_limitations_full)" | tail -n +2)
if [[ -z "$extra" ]]; then pass "ldr_limitations = ldr_limitations_full minus column families"; else fail "fast and full views disagree" "$extra"; fi

section "Documented queries (README.md and script header)"
sleep 10  # AS OF SYSTEM TIME follower_read_timestamp() needs the views to be a few seconds old
n=0
while IFS= read -r -d '' q; do
  n=$((n+1)); first=$(printf '%s' "$q" | grep -v '^\s*--' | head -1 | cut -c1-70)
  # </dev/null: docker exec -i would otherwise consume the rest of the query list.
  if out=$($SQL -d ldrcheck -e "$q" 2>&1 </dev/null); then pass "query: $first"; else fail "query: $first" "$out"; fi
done < <(python3 "$ROOT/tests/extract_queries.py" "$ROOT/README.md" "$ROOT/ldr_table_check.sql")
if [[ $n -gt 0 ]]; then pass "$n documented queries found"; else fail "no documented queries found"; fi

section "Least privilege: non-admin user with SELECT on the tables"
$SQL -d ldrcheck -e "CREATE USER IF NOT EXISTS ldr_checker;
  GRANT SELECT ON ALL TABLES IN SCHEMA public TO ldr_checker;" >/dev/null 2>&1
admin_rows=$($SQL -d ldrcheck --format=tsv -e "SELECT count(*) FROM ldr_limitations_full" | tail -1)
user_rows=$($SQL -d ldrcheck --format=tsv --user=ldr_checker -e "SELECT count(*) FROM ldr_limitations_full" 2>&1 | tail -1)
if [[ "$user_rows" == "$admin_rows" ]]; then pass "non-admin user sees all $admin_rows rows"
else fail "non-admin user saw '$user_rows' rows, admin saw $admin_rows"; fi

section "Predictions vs real LDR (demo/verify.sh)"
if out=$("$ROOT/demo/verify.sh" 2>&1); then pass "$(tail -1 <<<"$out")"; else fail "demo/verify.sh" "$(grep -E 'MISMATCH|checked' <<<"$out")"; fi

section "Summary"
if [[ $failures -eq 0 ]]; then echo "  all tests passed ($IMAGE)"; else echo "  $failures test(s) failed ($IMAGE)"; fi
[[ $failures -eq 0 ]]
