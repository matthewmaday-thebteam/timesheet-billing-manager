#!/usr/bin/env bash
# =============================================================================
# ClickUp removed-members fix test runner (migrations 141-142).
# LOCAL THROWAWAY DATABASES ONLY.
# =============================================================================
# Usage:
#   PGHOST=localhost PGPORT=55432 PGUSER=postgres \
#   SCHEMA_TEMPLATE=bl_schema supabase/tests/clickup-cleanup/run.sh [test-file-glob]
#
#   SCHEMA_TEMPLATE  database holding the CURRENT prod schema (no data; 134-140
#                    already applied in prod) + billing-lock/stubs.sql. Build it
#                    with ../billing-lock/build-template.sh.
#   Refuses to run against a non-local host.
#
# Steps: (1) apply + re-apply (idempotent) + rollback round-trip (pg_dump -s
# diff empty) + 142 rollback refuses while a carryover row exceeds 744 h,
# (2) every t*.sql in its own database cloned from a migrated template.
# Reuses ../billing-lock/{stubs.sql,lib/assert.sql,fixtures/}; fixtures/settings.sql
# re-seeds the billing_settings row that 134 inserted (data, not schema).
# Exit status is non-zero if anything fails.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BL="$HERE/../billing-lock"
MIGRATIONS=("$ROOT"/migrations/141_*.sql "$ROOT"/migrations/142_*.sql)
ROLLBACKS=("$ROOT"/rollbacks/142_*_rollback.sql "$ROOT"/rollbacks/141_*_rollback.sql)
SCHEMA_TEMPLATE="${SCHEMA_TEMPLATE:-bl_schema}"
FILTER="${1:-}"

case "${PGHOST:-}" in
  localhost|127.0.0.1|/*) ;;
  *) echo "Refusing to run: PGHOST must be a local throwaway server (got '${PGHOST:-unset}')" >&2; exit 2 ;;
esac

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
PSQL=(psql -X -q -v ON_ERROR_STOP=1)
PASS=0; FAIL=0; FAILED=()

say() { printf '%s\n' "$*"; }
fresh_db() { dropdb --if-exists "$1" >/dev/null 2>&1; createdb -T "$2" "$1"; }
apply_files() { local db=$1 f; shift; for f in "$@"; do "${PSQL[@]}" -d "$db" -f "$f" 2>&1 | grep -E 'ERROR|FATAL' && return 1; done; return 0; }
seed_base() {
  "${PSQL[@]}" -d "$1" -f "$BL/fixtures/base.sql" >/dev/null &&
  "${PSQL[@]}" -d "$1" -f "$HERE/fixtures/settings.sql" >/dev/null
}
record() { if [ "$1" -eq 0 ]; then PASS=$((PASS+1)); say "PASS  $2"; else FAIL=$((FAIL+1)); FAILED+=("$2"); say "FAIL  $2"; fi; }
run_test() {
  local db=$1 file=$2 out
  out=$("${PSQL[@]}" -d "$db" -f "$file" 2>&1); local rc=$?
  local n; n=$(grep -c 'ok - ' <<<"$out")
  if [ $rc -ne 0 ]; then say "$out" | grep -E 'FAIL|ERROR|CONTEXT' | head -8; fi
  record $rc "$(basename "$file") ($n assertions)"
}

# --- (1) idempotency + rollback round-trip ----------------------------------
fresh_db cu_rt "$SCHEMA_TEMPLATE" && seed_base cu_rt
pg_dump -s -d cu_rt > "$WORK"/before.sql
apply_files cu_rt "${MIGRATIONS[@]}"; record $? "migrations 141-142 apply"
apply_files cu_rt "${MIGRATIONS[@]}"; record $? "migrations 141-142 re-apply (idempotent)"
apply_files cu_rt "${ROLLBACKS[@]}"; record $? "rollbacks 142-141 apply"
pg_dump -s -d cu_rt > "$WORK"/after.sql
diff -u <(grep -Ev '^\\(un)?restrict ' "$WORK"/before.sql) <(grep -Ev '^\\(un)?restrict ' "$WORK"/after.sql) > "$WORK"/schema.diff || head -40 "$WORK"/schema.diff
[ ! -s "$WORK"/schema.diff ]; record $? "rollback restores the exact pre-migration schema (pg_dump -s diff empty)"
# 142's rollback must refuse (and change nothing) while a row exceeds 744 h.
apply_files cu_rt "${MIGRATIONS[@]}" >/dev/null
"${PSQL[@]}" -d cu_rt -c "INSERT INTO project_carryover_hours (project_id, carryover_month, source_month, carryover_hours, actual_hours_worked, maximum_applied)
  VALUES ('a93b6d26-89b3-4a04-b13e-dd07b838928c', '2027-12-01', '2027-11-01', 762.20, 1922.20, 1160)" >/dev/null
if "${PSQL[@]}" -d cu_rt -f "$ROOT"/rollbacks/142_*_rollback.sql >"$WORK"/rb142.out 2>&1; then rb=1; else grep -q 'Cannot restore the 744 h carryover cap' "$WORK"/rb142.out; rb=$?; fi
record $rb "142 rollback refuses while a carryover row exceeds 744 h"
"${PSQL[@]}" -d cu_rt -Atc "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'chk_carryover_reasonable'" | grep -q '10000'
record $? "refused 142 rollback leaves the 10000 h constraint in place"
dropdb cu_rt

# --- (2) synthetic tests ------------------------------------------------------
fresh_db cu_migrated "$SCHEMA_TEMPLATE" && seed_base cu_migrated && apply_files cu_migrated "${MIGRATIONS[@]}"
for f in "$HERE"/t$FILTER*.sql; do
  [ -e "$f" ] && [[ "$(basename "$f")" =~ ^t[0-9] ]] || continue
  fresh_db cu_case cu_migrated
  run_test cu_case "$f"
  dropdb cu_case
done
dropdb cu_migrated

say "----"
say "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ] || { printf '  - %s\n' "${FAILED[@]}"; exit 1; }
