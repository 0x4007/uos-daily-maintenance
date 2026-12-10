#!/usr/bin/env bash
# Unit tests for validate_final_status in lib.sh. No network, no inference.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LIB="$HERE/../lib.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/uos-daily-status-test.XXXXXX")"
trap 'rm -rf -- "$TMP"' EXIT
export UOS_DAILY_STATE="$TMP/state"
mkdir -p "$TMP/state"
# shellcheck source=../lib.sh
source "$LIB"

classify() {
  local name=$1 content=$2 expected_rc=$3 expected_status=$4
  local run_dir="$TMP/$name"
  mkdir -p "$run_dir"
  printf '%s' "$content" > "$run_dir/final-message.md"
  printf '{"status":"served","attempt_count":1}\n' > "$run_dir/agent.json"
  set +e
  validate_final_status "$run_dir" > "$TMP/$name.out" 2>&1
  local rc=$?
  set -e
  [ "$rc" -eq "$expected_rc" ] || { echo "FAIL $name: rc=$rc expected $expected_rc" >&2; cat "$TMP/$name.out" >&2; exit 1; }
  local got
  got="$(jq -r '.final_status // "complete"' "$run_dir/agent.json")"
  [ "$got" = "$expected_status" ] || { echo "FAIL $name: final_status=$got expected $expected_status" >&2; exit 1; }
  echo "PASS $name rc=$rc final_status=$got"
}

classify complete "STATUS: complete
Open items remain: ten records stuck, PR #480 unmerged. Still broken: backup CI.

**Fixed**
- something
" 0 complete

classify degraded-valid-workers "STATUS: degraded
DEGRADED-REASON: workers: worker start failed twice with exit 1
" 75 degraded

classify degraded-valid-access "STATUS: degraded
DEGRADED-REASON: access: gh auth status returned HTTP 401
" 75 degraded

classify degraded-valid-time "STATUS: degraded
DEGRADED-REASON: time: triage did not finish before the 7200s deadline
" 75 degraded

classify degraded-no-reason "STATUS: degraded
Nothing is failing now, but the prevention is only an open PR.
" 0 complete-warning

classify degraded-bad-category "STATUS: degraded
DEGRADED-REASON: paperwork: unsupported category
" 0 complete-warning

classify degraded-missing-detail "STATUS: degraded
DEGRADED-REASON: workers:
" 0 complete-warning

classify complete-ignores-unavailable-wording "STATUS: complete
Workers were unavailable for two jobs; I did those two checks myself and reported them.
" 0 complete

set +e
mkdir -p "$TMP/no-status"
printf 'No status line here.\n' > "$TMP/no-status/final-message.md"
printf '{"status":"served"}\n' > "$TMP/no-status/agent.json"
validate_final_status "$TMP/no-status" >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 75 ] || { echo "FAIL no-status: rc=$rc expected 75" >&2; exit 1; }
echo "PASS no-status rc=75"

set +e
mkdir -p "$TMP/empty"
: > "$TMP/empty/final-message.md"
validate_final_status "$TMP/empty" >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 75 ] || { echo "FAIL empty: rc=$rc expected 75" >&2; exit 1; }
echo "PASS empty rc=75"

printf 'status-classifier tests: PASS\n'
