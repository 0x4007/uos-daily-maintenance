#!/usr/bin/env bash
# Stub tests for prompt deadlines, worker deadline clamping and timeout record.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$HERE/.." && pwd)"
SKILL_DIR="${INTELLIGENCE_ORCHESTRATOR_SKILL_DIR:-/home/codex/.codex/skills/intelligence-orchestrator}"
WORKER="$SKILL_DIR/scripts/worker"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/uos-daily-deadline-test.XXXXXX")"
trap 'rm -rf -- "$TMP"' EXIT
export UOS_DAILY_STATE="$TMP/state"
mkdir -p "$TMP/state" "$TMP/cwd"

cat > "$TMP/codex" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift; out="${1:-}" ;; esac
  shift
done
cat >/dev/null
printf '{"type":"turn.completed"}\n'
printf 'READY\n' > "$out"
SH
chmod +x "$TMP/codex"
printf 'Reply READY.\n' > "$TMP/assignment.md"

# 1. Prompt rendering substitutes the hard deadline and budget.
# shellcheck source=../lib.sh
source "$ROOT/lib.sh"
render_prompt ntfy-triage.md 10800 > "$TMP/prompt.md"
start_epoch="$RENDER_START_EPOCH"
deadline_epoch="$RENDER_DEADLINE_EPOCH"
print_run_deadline "$start_epoch" "$deadline_epoch" > "$TMP/header.md"
[ $((deadline_epoch - start_epoch)) -eq 10800 ]
grep -q 'You will be killed at the deadline. Plan against it.' "$TMP/prompt.md"
grep -q 'The hard deadline for this run is .* (UTC); the time budget from the start of the run is 180 minutes.' "$TMP/prompt.md"
! grep -q '{DEADLINE_UTC}' "$TMP/prompt.md"
! grep -q '{BUDGET_MINUTES}' "$TMP/prompt.md"
grep -q '^- Start time (UTC): ' "$TMP/header.md"
grep -q '^- Hard deadline (UTC): ' "$TMP/header.md"
grep -q '^- Time budget: 180 minutes$' "$TMP/header.md"
echo "PASS prompt deadline start=$(date -u -d "@$start_epoch" +%Y-%m-%dT%H:%M:%SZ) deadline=$(date -u -d "@$deadline_epoch" +%Y-%m-%dT%H:%M:%SZ)"

# 2. Worker clamp, refusal and status budget.
export WORKER_STATE_DIR="$TMP/worker-state"
export CODEX_BIN="$TMP/codex"
now="$(date +%s)"
export UOS_ORCHESTRATOR_DEADLINE_EPOCH=$((now + 1000))
"$WORKER" run --name clamp --cwd "$TMP/cwd" --timeout 5000 "$TMP/assignment.md" >/dev/null
clamped="$(cat "$TMP/cwd/workers/clamp/timeout")"
[ "$clamped" -ge 850 ] && [ "$clamped" -le 880 ] \
  || { echo "FAIL clamp: timeout=$clamped expected 1000-120" >&2; exit 1; }
status_out="$("$WORKER" status clamp 2>/dev/null || true)"
grep -q '^budget: .*s remaining (deadline .*)$' <<< "$status_out" \
  || { echo "FAIL status: no budget line: $status_out" >&2; exit 1; }
now="$(date +%s)"
export UOS_ORCHESTRATOR_DEADLINE_EPOCH=$((now + 200))
set +e
refuse_err="$("$WORKER" run --name refuse --cwd "$TMP/cwd" --timeout 5000 "$TMP/assignment.md" 2>&1 >/dev/null)"
refuse_rc=$?
set -e
[ "$refuse_rc" -eq 71 ] || { echo "FAIL refusal: rc=$refuse_rc expected 71: $refuse_err" >&2; exit 1; }
grep -q 'deadline too close: .*s remain; need at least 300s' <<< "$refuse_err" \
  || { echo "FAIL refusal message: $refuse_err" >&2; exit 1; }
unset UOS_ORCHESTRATOR_DEADLINE_EPOCH
"$WORKER" run --name unset --cwd "$TMP/cwd" --timeout 5000 "$TMP/assignment.md" >/dev/null
[ "$(cat "$TMP/cwd/workers/unset/timeout")" = 5000 ]
echo "PASS worker clamp=$clamped refusal_rc=71 budget_line unset_keeps_5000"

# 3. Timeout record keeps a valid final and reports playbook yes/no.
cat > "$TMP/runner" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
run_dir=""
while [ "$#" -gt 0 ]; do
  case "$1" in --run-dir) shift; run_dir="${1:-}" ;; esac
  shift
done
if [ "${TEST_WRITE_FINAL:-0}" = 1 ]; then
  printf 'STATUS: complete\nTimed out after finishing the safe work.\n' > "$run_dir/final-message.md"
fi
if [ "${TEST_TOUCH_PLAYBOOK:-0}" = 1 ]; then
  printf 'run update\n' >> "$TEST_PLAYBOOK"
fi
jq -n '{status:"timeout",reason:"timeout after 30s; no fallback"}' > "$run_dir/agent.json"
exit 124
SH
chmod +x "$TMP/runner"
ORCHESTRATOR_RUNNER="$TMP/runner"
printf 'prompt\n' > "$TMP/prompt-input.md"

mkdir -p "$TMP/run-yes"
playbook="$TMP/playbook.md"
printf 'seed\n' > "$playbook"
touch -d '10 seconds ago' "$playbook"
set +e
TEST_WRITE_FINAL=1 TEST_TOUCH_PLAYBOOK=1 TEST_PLAYBOOK="$playbook" \
  run_agent "$TMP/prompt-input.md" "$TMP/run-yes" 30 "$playbook"
rc=$?
set -e
[ "$rc" -eq 124 ]
jq -e '.reason == "timeout after 30s; playbook updated: yes" and .playbook_updated == true and .final_message_status_present == true' \
  "$TMP/run-yes/timeout.json" >/dev/null

mkdir -p "$TMP/run-no"
printf 'seed\n' > "$playbook"
set +e
TEST_WRITE_FINAL=0 TEST_TOUCH_PLAYBOOK=0 TEST_PLAYBOOK="$playbook" \
  run_agent "$TMP/prompt-input.md" "$TMP/run-no" 30 "$playbook"
rc=$?
set -e
[ "$rc" -eq 124 ]
jq -e '.reason == "timeout after 30s; playbook updated: no" and .playbook_updated == false and .final_message_status_present == false' \
  "$TMP/run-no/timeout.json" >/dev/null
echo "PASS timeout reason yes/no and final preservation"

printf 'deadline tests: PASS\n'
