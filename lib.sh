#!/usr/bin/env bash
# Shared helpers for uos-daily-maintenance.
# Model logic lives in the intelligence-orchestrator skill; this file keeps only
# the daily-maintenance state, prompt rendering and a static emergency launcher.
set -euo pipefail

LIBDIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROMPTS_DIR="$LIBDIR/prompts"
ROUTINES_DIR="$LIBDIR/routines.d"

STATE="${UOS_DAILY_STATE:-/var/lib/uos-daily-maintenance}"
ALERTS_BASE_URL="${UOS_DAILY_ALERTS_BASE_URL:-http://127.0.0.1:2586}"
CODEX_BIN="${CODEX_BIN:-/home/codex/.local/bin/codex}"
ROUTINE_MAX_SECONDS="${UOS_DAILY_ROUTINE_TIMEOUT_SECONDS:-14400}"

ORCHESTRATOR_SKILL_DIR="${INTELLIGENCE_ORCHESTRATOR_SKILL_DIR:-/home/codex/.codex/skills/intelligence-orchestrator}"
ORCHESTRATOR_RESOLVER="$ORCHESTRATOR_SKILL_DIR/scripts/resolve-chain.ts"
ORCHESTRATOR_RUNNER="$ORCHESTRATOR_SKILL_DIR/scripts/run-orchestrator.sh"
WORKER_CMD="$ORCHESTRATOR_SKILL_DIR/scripts/worker"
ORCHESTRATOR_RULES="$ORCHESTRATOR_SKILL_DIR/orchestrator-rules.md"
ORCHESTRATOR_CHAIN_FILE="$STATE/orchestrator-chain.tsv"
ORCHESTRATOR_CACHE_FILE="$STATE/aa-ranking.json"
ORCHESTRATOR_RESOLVE_SECONDS=90
ORCHESTRATOR_CHAIN_CACHE_MAX_AGE_SECONDS=129600
GATEWAY_ORCHESTRATOR_MODEL="ubiquity/orchestrator"
GATEWAY_ORCHESTRATOR_MAX_HEALTH_SECONDS=900

# Required static fallback when the skill is missing or the resolver has no
# usable Artificial Analysis ranking. The skill owns the reusable logic.
STATIC_ORCHESTRATOR_CHAIN=(
  "claude-fable-5-2:medium"
  "gemini-4-neon:medium"
  "gpt-6.2-astra:medium"
)

ORCHESTRATOR_CHAIN=()
ORCHESTRATOR_CHAIN_NOTES=()
ORCHESTRATOR_CHAIN_SOURCE="static"
ORCHESTRATOR_CHAIN_REASON="static default"
MODEL_HEALTH_FILE="$STATE/model-health.json"

init_orchestrator_chain() {
  local raw source
  if [ -n "${UOS_DAILY_RESOLVED_CHAIN:-}" ]; then
    raw="$UOS_DAILY_RESOLVED_CHAIN"
    source="${UOS_DAILY_RESOLVED_CHAIN_SOURCE:-resolved}"
  elif [ -n "${UOS_DAILY_ORCHESTRATOR_CHAIN:-}" ]; then
    raw="$UOS_DAILY_ORCHESTRATOR_CHAIN"
    source="override"
  else
    set_static_chain "static default"
    return 0
  fi
  IFS=',' read -r -a ORCHESTRATOR_CHAIN <<< "$raw"
  ORCHESTRATOR_CHAIN_SOURCE="$source"
  ORCHESTRATOR_CHAIN_REASON="resolved environment"
}

set_static_chain() {
  local reason=$1
  ORCHESTRATOR_CHAIN=("${STATIC_ORCHESTRATOR_CHAIN[@]}")
  ORCHESTRATOR_CHAIN_NOTES=()
  ORCHESTRATOR_CHAIN_SOURCE="static"
  ORCHESTRATOR_CHAIN_REASON="$reason"
}

export_orchestrator_chain() {
  local entry joined=""
  for entry in "${ORCHESTRATOR_CHAIN[@]}"; do
    if [ -n "$joined" ]; then joined+=","; fi
    joined+="$entry"
  done
  export UOS_DAILY_RESOLVED_CHAIN="$joined"
  export UOS_DAILY_RESOLVED_CHAIN_SOURCE="$ORCHESTRATOR_CHAIN_SOURCE"
}

# Read the bounded cross-routine model-health memory. A malformed file is
# ignored as if it were empty.
read_model_health_json() {
  local raw
  local empty='{"version":1,"models":[]}'
  if [ -z "${MODEL_HEALTH_FILE:-}" ] || [ ! -s "$MODEL_HEALTH_FILE" ]; then
    printf '%s' "$empty"
    return 0
  fi
  raw="$(cat -- "$MODEL_HEALTH_FILE" 2>/dev/null || true)"
  if jq -e '
    type == "object" and .version == 1 and (.models | type == "array") and
    (.models | length <= 64) and
    all(.models[];
      type == "object" and
      (.model | type == "string" and length > 0 and length <= 128) and
      (.failure_class == "rate_limit" or .failure_class == "auth" or .failure_class == "model_not_found") and
      (.first_seen | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")) and
      (.until | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
    )
  ' <<< "$raw" >/dev/null 2>&1; then
    printf '%s' "$raw" | jq -c \
      --arg gateway "$GATEWAY_ORCHESTRATOR_MODEL" \
      --argjson cap "$GATEWAY_ORCHESTRATOR_MAX_HEALTH_SECONDS" '
        .models |= map(
          if .model == $gateway then
            .until = ([
              (.until | try fromdateiso8601 catch 0),
              ((.first_seen | try fromdateiso8601 catch 0) + $cap)
            ] | min | strftime("%Y-%m-%dT%H:%M:%SZ"))
          else . end
        )
      '
  else
    log_warning "ignoring malformed $MODEL_HEALTH_FILE"
    printf '%s' "$empty"
  fi
}

orchestrator_effective_chain_json() {
  local health models efforts notes
  health="$(read_model_health_json)"
  models="$(printf '%s\n' "${ORCHESTRATOR_CHAIN[@]}" | sed 's/:.*$//' | jq -R . | jq -s .)"
  efforts="$(printf '%s\n' "${ORCHESTRATOR_CHAIN[@]}" | sed 's/^[^:]*://' | jq -R . | jq -s .)"
  notes="$(printf '%s\n' "${ORCHESTRATOR_CHAIN_NOTES[@]}" | jq -R . | jq -s .)"
  jq -nc \
    --argjson models "$models" \
    --argjson efforts "$efforts" \
    --argjson notes "$notes" \
    --argjson health "$health" \
    --argjson now "$(date +%s)" '
      ($health.models // [] | map(select((.until | try fromdateiso8601 catch 0) > $now))) as $active
      | ($models | unique) as $unique
      | ([$models[] as $m | select(any($active[]?; .model == $m))] | unique) as $marked
      | (($unique | length) > 0 and ($marked | length) == ($unique | length)) as $all_marked
      | [range(0; ($models | length)) as $i
          | ($active | map(select(.model == $models[$i])) | .[0]) as $entry
          | {
              model:$models[$i],
              effort:$efforts[$i],
              note:($notes[$i] // ""),
              health:(if $entry == null then "available" elif $all_marked then "ignored-all-marked" else "skipped" end),
              health_skip:(if $entry != null and ($all_marked | not) then "skipped: \($entry.failure_class) until \($entry.until)" else null end)
            }]
    '
}

orchestrator_effective_chain_display() {
  orchestrator_effective_chain_json | jq -r '
    [ .[] | .model + ":" + .effort +
      (if .health_skip != null then "[" + .health_skip + "]"
       elif .health == "ignored-all-marked" then "[health ignored: all marked]"
       else "" end) ] | join(",")
  '
}

# Use the last successful chain only when it is recent and every model id is
# still in the skill's explicit model set. run-orchestrator still applies the
# authenticated gateway catalog filter before attempting each model.
load_cached_orchestrator_chain() {
  local reason=$1 age line model effort note allowed_model
  local -a parsed=() notes=()
  local -A allowed=() seen=()
  [ -f "$ORCHESTRATOR_CHAIN_FILE" ] || return 1
  age=$(( $(date +%s) - $(file_mtime_epoch "$ORCHESTRATOR_CHAIN_FILE") ))
  [ "$age" -ge 0 ] && [ "$age" -le "$ORCHESTRATOR_CHAIN_CACHE_MAX_AGE_SECONDS" ] || return 1

  if [ -f "$ORCHESTRATOR_SKILL_DIR/aliases.tsv" ]; then
    while IFS=$'\t' read -r _ allowed_model _; do
      allowed_model="${allowed_model%$'\r'}"
      case "$allowed_model" in ''|'#'*|IGNORE) continue ;; esac
      allowed["$allowed_model"]=1
    done < "$ORCHESTRATOR_SKILL_DIR/aliases.tsv"
  fi
  if [ -f "$ORCHESTRATOR_SKILL_DIR/static-chain.tsv" ]; then
    while IFS=$'\t' read -r allowed_model _; do
      allowed_model="${allowed_model%$'\r'}"
      case "$allowed_model" in ''|'#'*) continue ;; esac
      allowed["$allowed_model"]=1
    done < "$ORCHESTRATOR_SKILL_DIR/static-chain.tsv"
  fi
  [ "${#allowed[@]}" -gt 0 ] || return 1
  allowed["$GATEWAY_ORCHESTRATOR_MODEL"]=1

  while IFS=$'\t' read -r model effort note || [ -n "${model:-}" ]; do
    model="${model%$'\r'}"; effort="${effort%$'\r'}"; note="${note%$'\r'}"
    [ -n "$model" ] || continue
    case "$model" in '#'*) continue ;; esac
    [ -n "$effort" ] || continue
    [ -z "${allowed[$model]:-}" ] && continue
    [ -z "${seen[$model]:-}" ] || continue
    seen["$model"]=1
    parsed+=("$model:$effort")
    notes+=("$note")
    [ "${#parsed[@]}" -le 64 ] || return 1
  done < "$ORCHESTRATOR_CHAIN_FILE"
  [ "${#parsed[@]}" -gt 0 ] || return 1

  ORCHESTRATOR_CHAIN=("${parsed[@]}")
  ORCHESTRATOR_CHAIN_NOTES=("${notes[@]}")
  ORCHESTRATOR_CHAIN_SOURCE="cache"
  ORCHESTRATOR_CHAIN_REASON="$reason"
  export_orchestrator_chain
  return 0
}

use_cached_chain_or_static() {
  local reason=$1
  load_cached_orchestrator_chain "$reason" && return 0
  set_static_chain "$reason"
  export_orchestrator_chain
}

# Resolve the ordered chain once per job. A successful resolver replaces the
# chain file atomically; on any failure, reuse the last good chain when it is
# at most 36 hours old, then fall back to the static chain.
resolve_orchestrator_chain() {
  local report rc reason source backup_source cache_age line model effort note had_errexit=0
  local -a parsed=() notes=()

  if [ -n "${UOS_DAILY_ORCHESTRATOR_CHAIN:-}" ]; then
    IFS=',' read -r -a ORCHESTRATOR_CHAIN <<< "$UOS_DAILY_ORCHESTRATOR_CHAIN"
    ORCHESTRATOR_CHAIN_NOTES=()
    ORCHESTRATOR_CHAIN_SOURCE="override"
    ORCHESTRATOR_CHAIN_REASON="test-only environment override"
    export_orchestrator_chain
    return 0
  fi

  if [ ! -f "$ORCHESTRATOR_RESOLVER" ] || [ ! -x "$ORCHESTRATOR_RUNNER" ]; then
    set_static_chain "intelligence-orchestrator skill missing"
    export_orchestrator_chain
    return 0
  fi
  if ! command -v deno >/dev/null 2>&1; then
    use_cached_chain_or_static "deno not found"
    return 0
  fi

  mkdir -p -- "$STATE"
  case $- in *e*) had_errexit=1 ;; esac
  set +e
  report="$(timeout --kill-after=5s "$ORCHESTRATOR_RESOLVE_SECONDS" \
    deno run --no-prompt --no-lock \
      --allow-net=artificialanalysis.ai:443,127.0.0.1:7999 \
      --allow-env=UOS_ARTIFICIAL_ANALYSIS_API_KEY,UOS_AI_TOKEN,HOME,XDG_STATE_HOME \
      --allow-read="$STATE" --allow-write="$STATE" \
      "$ORCHESTRATOR_RESOLVER" --json --cache "$ORCHESTRATOR_CACHE_FILE" \
      2> "$STATE/orchestrator-resolve.stderr")"
  rc=$?
  [ "$had_errexit" -eq 1 ] && set -e || set +e

  if [ "$rc" -ne 0 ]; then
    reason="$(sed -n '1p' "$STATE/orchestrator-resolve.stderr" 2>/dev/null || true)"
    reason="${reason#resolve-chain: }"
    if [ "$rc" -eq 124 ]; then
      reason="resolver timed out after ${ORCHESTRATOR_RESOLVE_SECONDS}s"
    elif [ -z "$reason" ]; then
      reason="resolve-chain exit $rc"
    fi
    use_cached_chain_or_static "$reason"
    return 0
  fi

  if ! jq -e '.chain | type == "array" and length > 0' <<< "$report" >/dev/null 2>&1; then
    use_cached_chain_or_static "resolver returned no usable chain"
    return 0
  fi

  while IFS=$'\t' read -r model effort note; do
    [ -n "$model" ] || continue
    parsed+=("$model:$effort")
    notes+=("$note")
  done < <(jq -r '.chain[] | [.model, .effort, (.note // "")] | @tsv' <<< "$report")

  if [ "${#parsed[@]}" -eq 0 ]; then
    use_cached_chain_or_static "resolver returned an empty chain"
    return 0
  fi

  ORCHESTRATOR_CHAIN=("${parsed[@]}")
  ORCHESTRATOR_CHAIN_NOTES=("${notes[@]}")
  source="$(jq -r '.source // "live"' <<< "$report")"
  case "$source" in
    gateway)
      ORCHESTRATOR_CHAIN_SOURCE="gateway"
      backup_source="$(jq -r '.backup_source // "static"' <<< "$report")"
      case "$backup_source" in
        live)
          backup_source="live ranking"
          ;;
        cache)
          cache_age="$(jq -r '.cache_age_seconds // 0 | floor' <<< "$report")"
          backup_source="cached ranking (${cache_age}s old)"
          ;;
        static)
          backup_source="static chain"
          ;;
      esac
      ORCHESTRATOR_CHAIN_REASON="gateway orchestrator; ${backup_source} backup"
      ;;
    cache)
      ORCHESTRATOR_CHAIN_SOURCE="cache"
      cache_age="$(jq -r '.cache_age_seconds // 0 | floor' <<< "$report")"
      ORCHESTRATOR_CHAIN_REASON="Artificial Analysis cache used (${cache_age}s old)"
      ;;
    live|dynamic)
      ORCHESTRATOR_CHAIN_SOURCE="dynamic"
      ORCHESTRATOR_CHAIN_REASON="Artificial Analysis live ranking"
      ;;
    *)
      ORCHESTRATOR_CHAIN_SOURCE="dynamic"
      ORCHESTRATOR_CHAIN_REASON="Artificial Analysis source=$source"
      ;;
  esac

  {
    for line in "${!ORCHESTRATOR_CHAIN[@]}"; do
      model="${ORCHESTRATOR_CHAIN[$line]%%:*}"
      effort="${ORCHESTRATOR_CHAIN[$line]#*:}"
      printf '%s\t%s\t%s\n' "$model" "$effort" "${ORCHESTRATOR_CHAIN_NOTES[$line]:-}"
    done
  } > "$ORCHESTRATOR_CHAIN_FILE.tmp.$$"
  chmod 0600 -- "$ORCHESTRATOR_CHAIN_FILE.tmp.$$" 2>/dev/null || true
  mv -f -- "$ORCHESTRATOR_CHAIN_FILE.tmp.$$" "$ORCHESTRATOR_CHAIN_FILE"

  export_orchestrator_chain
}

orchestrator_chain_display() {
  local IFS=','
  printf '%s' "${ORCHESTRATOR_CHAIN[*]}"
}

orchestrator_chain_json() {
  local i entry model effort note
  for i in "${!ORCHESTRATOR_CHAIN[@]}"; do
    entry="${ORCHESTRATOR_CHAIN[$i]}"
    model="${entry%%:*}"
    effort="${entry#*:}"
    note="${ORCHESTRATOR_CHAIN_NOTES[$i]:-}"
    jq -nc --arg model "$model" --arg effort "$effort" --arg note "$note" \
      '{model:$model,effort:$effort,note:$note}'
  done | jq -s .
}

init_orchestrator_chain

log() { printf '%s uos-daily-maintenance: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

file_mtime_epoch() {
  local file=$1 epoch
  epoch="$(stat -c %Y -- "$file" 2>/dev/null || true)"
  case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
  printf '%s' "$epoch"
}

final_status_valid() {
  local final=$1
  [ -s "$final" ] || return 1
  case "$(sed -n '1p' "$final")" in
    "STATUS: complete"|"STATUS: degraded") return 0 ;;
  esac
  return 1
}

# A timed-out attempt may leave its status-bearing final under
# final-message.<n>-<model>.md instead of final-message.md.
final_status_any() {
  local run_dir=$1 final
  final_status_valid "$run_dir/final-message.md" && return 0
  for final in "$run_dir"/final-message.*.md; do
    [ -e "$final" ] || continue
    final_status_valid "$final" && return 0
  done
  return 1
}

# Preserve evidence from an agent timeout. State is not advanced by the caller;
# timeout.json records whether a final status or playbook update survived.
record_timeout() {
  local run_dir=$1 timeout_seconds=$2 playbook=$3 before=$4 started=$5
  local after=0 playbook_updated="no" final_present="no" elapsed reason
  if [ -n "$playbook" ]; then
    after="$(file_mtime_epoch "$playbook")"
    if [ "$after" -gt "$before" ]; then playbook_updated="yes"; fi
  fi
  if final_status_any "$run_dir"; then final_present="yes"; fi
  elapsed=$(( $(date +%s) - started ))
  reason="timeout after ${timeout_seconds}s; playbook updated: ${playbook_updated}"
  jq -n --arg reason "$reason" \
    --argjson timeout_seconds "$timeout_seconds" \
    --argjson elapsed_seconds "$elapsed" \
    --arg playbook_updated "$playbook_updated" \
    --arg final_present "$final_present" \
    '{status:"timeout",reason:$reason,timeout_seconds:$timeout_seconds,elapsed_seconds:$elapsed_seconds,playbook_updated:($playbook_updated=="yes"),final_message_status_present:($final_present=="yes")}' \
    > "$run_dir/timeout.json.tmp"
  mv -f -- "$run_dir/timeout.json.tmp" "$run_dir/timeout.json"
}

log_warning() { log "WARNING: $*"; }

iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

first_line() {
  printf '%s\n' "$1" | sed -n '1p'
}

# render_prompt <template-name> [timeout-seconds]
# Appends the skill-owned orchestrator rules and substitutes the worker path,
# the hard deadline and the budget when timeout-seconds is given.
render_prompt() {
  local template=$1 timeout_seconds=${2:-} text rules_text deadline_utc budget_minutes
  text="$(cat "$PROMPTS_DIR/$template")"
  if [ -s "$ORCHESTRATOR_RULES" ]; then
    rules_text="$(cat "$ORCHESTRATOR_RULES")"
  else
    rules_text="## Orchestrator rules

WARNING: the intelligence-orchestrator skill is missing. Do not claim delegation succeeded. If the task needs workers, record the missing skill and return first line \`STATUS: degraded\`.

## Deadline

The hard deadline for this run is {DEADLINE_UTC} (UTC); the time budget from the start of the run is {BUDGET_MINUTES} minutes.

You will be killed at the deadline. Plan against it. Do not start any deploy, cutover, release, migration or other multi-step change on a real host unless it, its acceptance check and its rollback fit before the deadline with 15 minutes to spare; otherwise finish and verify what is safe, record the staged state and exact next steps in the playbook, and end with STATUS: complete. Write the playbook update and final message no later than 10 minutes before the deadline."
  fi
  rules_text="${rules_text//\{WORKER_CMD\}/$WORKER_CMD}"
  RENDER_START_EPOCH="$(date +%s)"
  RENDER_DEADLINE_EPOCH=""
  if [ -n "$timeout_seconds" ]; then
    case "$timeout_seconds" in
      ''|*[!0-9]*) timeout_seconds=0 ;;
    esac
  fi
  if [ "$timeout_seconds" -gt 0 ] 2>/dev/null; then
    RENDER_DEADLINE_EPOCH=$((RENDER_START_EPOCH + timeout_seconds))
    deadline_utc="$(date -u -d "@$RENDER_DEADLINE_EPOCH" +%Y-%m-%dT%H:%M:%SZ)"
    budget_minutes=$((timeout_seconds / 60))
  else
    deadline_utc="unknown"
    budget_minutes="unknown"
  fi
  rules_text="${rules_text//\{DEADLINE_UTC\}/$deadline_utc}"
  rules_text="${rules_text//\{BUDGET_MINUTES\}/$budget_minutes}"
  printf '%s\n\n%s\n' "$text" "$rules_text"
}

# print_run_deadline <start-epoch> <deadline-epoch>
print_run_deadline() {
  local start_epoch=$1 deadline_epoch=$2
  printf -- '- Start time (UTC): %s\n' "$(date -u -d "@$start_epoch" +%Y-%m-%dT%H:%M:%SZ)"
  printf -- '- Hard deadline (UTC): %s\n' "$(date -u -d "@$deadline_epoch" +%Y-%m-%dT%H:%M:%SZ)"
  printf -- '- Time budget: %s minutes\n' "$(((deadline_epoch - start_epoch) / 60))"
}

jsonl_has_completed_turn() {
  local events=$1
  [ -s "$events" ] || return 1
  jq -e 'select(.type == "turn.completed")' "$events" >/dev/null 2>&1
}

jsonl_failure_reason() {
  local events=$1 stderr_file=$2 rc=$3 reason=""
  if [ -s "$events" ]; then
    reason="$(jq -r '
      select(.type == "error" or .type == "turn.failed")
      | (.error.message? // .message? // .error? // empty)
      | tostring
    ' "$events" 2>/dev/null | tail -n 1 || true)"
  fi
  if [ -z "$reason" ] && [ -s "$stderr_file" ]; then
    reason="$(sed -n '1p' "$stderr_file" 2>/dev/null || true)"
  fi
  if [ -z "$reason" ]; then reason="codex exit $rc without a completed final message"; fi
  printf '%s' "$reason" | tr '\n\r\t' '   ' | cut -c1-300
}

write_chain_file() {
  local chain_file=$1 i entry model effort
  {
    for i in "${!ORCHESTRATOR_CHAIN[@]}"; do
      entry="${ORCHESTRATOR_CHAIN[$i]}"
      model="${entry%%:*}"
      effort="${entry#*:}"
      printf '%s\t%s\t%s\n' "$model" "$effort" "${ORCHESTRATOR_CHAIN_NOTES[$i]:-}"
    done
  } > "$chain_file"
}

mark_degraded() {
  local run_dir=$1 reason=$2 final=$3
  if [ -f "$run_dir/agent.json" ]; then
    jq --arg final_status "degraded" --arg reason "$reason" \
      '. + {final_status:$final_status,degraded_reason:$reason}' \
      "$run_dir/agent.json" > "$run_dir/agent.json.tmp"
    mv -f -- "$run_dir/agent.json.tmp" "$run_dir/agent.json"
  else
    jq -n --arg status "degraded" --arg reason "$reason" --arg final "$final" \
      '{status:$status,reason:$reason,final_status:$status,degraded_reason:$reason,final_message:$final}' \
      > "$run_dir/agent.json"
  fi
}

# Record a status-wording warning without changing the run outcome. Used when a
# final message says degraded but its DEGRADED-REASON line is missing or invalid.
mark_status_warning() {
  local run_dir=$1 warning=$2
  log_warning "routine run dir $run_dir: $warning"
  if [ -f "$run_dir/agent.json" ]; then
    jq --arg warning "$warning" \
      '. + {final_status:"complete-warning",status_warning:$warning}' \
      "$run_dir/agent.json" > "$run_dir/agent.json.tmp"
    mv -f -- "$run_dir/agent.json.tmp" "$run_dir/agent.json"
  else
    jq -n --arg warning "$warning" --arg final "$run_dir/final-message.md" \
      '{status:"served",final_status:"complete-warning",status_warning:$warning,final_message:$final}' \
      > "$run_dir/agent.json"
  fi
}

# Minimal last-resort launcher when the skill is absent. Normal operation uses
# the skill's run-orchestrator.sh; this path never reads the dynamic chain.
run_agent_static_emergency() {
  local prompt_file=$1 run_dir=$2 timeout_seconds=$3
  local workdir="$STATE/work/$(basename -- "$run_dir")"
  local started_epoch deadline attempt=0 last_rc=1 served_model="" served_effort=""
  local entry model effort remaining now rc duration events stderr_file attempt_final completed reason="" had_errexit=0
  local attempts_json="[]" attempts=() chain_json

  mkdir -p -- "$run_dir" "$workdir"
  started_epoch="$(date +%s)"
  deadline=$((started_epoch + timeout_seconds))
  for entry in "${STATIC_ORCHESTRATOR_CHAIN[@]}"; do
    now="$(date +%s)"; remaining=$((deadline - now))
    [ "$remaining" -gt 0 ] || { last_rc=124; reason="shared timeout expired before fallback attempt"; break; }
    model="${entry%%:*}"; effort="${entry#*:}"; attempt=$((attempt + 1))
    events="$run_dir/events.$attempt-$model.jsonl"
    stderr_file="$run_dir/stderr.$attempt.log"
    attempt_final="$run_dir/final-message.$attempt-$model.md"
    : > "$events"; : > "$stderr_file"; rm -f -- "$attempt_final"
    case $- in *e*) had_errexit=1 ;; esac
    set +e
    timeout --kill-after=30s "$remaining" env HOME="${HOME:-/home/codex}" CODEX_HOME="${CODEX_HOME:-/home/codex/.codex}" \
      UOS_ORCHESTRATOR_DEADLINE_EPOCH="$deadline" \
      "$CODEX_BIN" exec --skip-git-repo-check --ephemeral --dangerously-bypass-approvals-and-sandbox --json \
      -C "$workdir" -m "$model" -c 'model_provider="uos"' \
      -c "model_reasoning_effort=\"$effort\"" -o "$attempt_final" - < "$prompt_file" \
      > "$events" 2> "$stderr_file"
    rc=$?
    [ "$had_errexit" -eq 1 ] && set -e || set +e
    last_rc=$rc
    duration=0
    completed=0; jsonl_has_completed_turn "$events" && completed=1 || true
    if [ "$rc" -eq 0 ] && [ -s "$attempt_final" ] && [ "$completed" -eq 1 ]; then
      cp -- "$attempt_final" "$run_dir/final-message.md"
      served_model="$model"; served_effort="$effort"; break
    fi
    reason="$(jsonl_failure_reason "$events" "$stderr_file" "$rc")"
    if [ "$rc" -eq 124 ]; then reason="timeout after ${remaining}s"; break; fi
    attempts+=("$(jq -nc --argjson n "$attempt" --arg model "$model" --arg effort "$effort" --arg reason "$reason" --argjson rc "$rc" '{n:$n,model:$model,effort:$effort,status:"failed",reason:$reason,exit_code:$rc}')")
  done
  if [ "${#attempts[@]}" -gt 0 ]; then attempts_json="$(printf '%s\n' "${attempts[@]}" | jq -s .)"; fi
  chain_json="$(orchestrator_chain_json)"
  jq -n --arg status "$([ -n "$served_model" ] && printf served || printf failed)" \
    --arg reason "$reason" --arg serving_model "$served_model" --arg serving_effort "$served_effort" \
    --argjson attempt_count "$attempt" --argjson attempts "$attempts_json" --argjson chain "$chain_json" \
    '{status:$status,reason:$reason,serving_model:(if $serving_model == "" then null else $serving_model end),serving_effort:(if $serving_effort == "" then null else $serving_effort end),attempt_count:$attempt_count,chain_source:"static",chain:$chain,attempts:$attempts}' > "$run_dir/agent.json"
  [ -n "$served_model" ] && return 0
  [ "$last_rc" -ge 1 ] && return "$last_rc" || return 70
}

# The status contract is carried by the first line of the final message:
#   STATUS: complete
#   STATUS: degraded
#   DEGRADED-REASON: workers|access|time: <one line>
# "complete" means the routine did its review/triage and updated the playbook.
# Open items, unmerged PRs, owner-only items and still-broken systems are
# reported in the body and never change the status. "degraded" is reserved for
# the routine itself being unable to do its job. A degraded first line without
# a valid DEGRADED-REASON line is a wording defect: fail open, log a warning,
# and treat the run as complete. A missing or unknown status line is a real
# contract failure: fail closed and record degraded.
validate_final_status() {
  local run_dir=$1 final first second status status_text category detail reason
  final="$run_dir/final-message.md"
  if [ ! -s "$final" ]; then
    mark_degraded "$run_dir" "no final message from served orchestrator" "$final"
    return 75
  fi
  first="$(sed -n '1p' "$final")"
  second="$(sed -n '2p' "$final")"
  case "$first" in
    "STATUS: complete")
      return 0
      ;;
    "STATUS: degraded")
      reason=""
      category=""
      if [[ "$second" =~ ^(\*\*)?DEGRADED-REASON:(\*\*)?[[:space:]]*(.*)$ ]]; then
        reason="${BASH_REMATCH[3]}"
        category="${reason%%:*}"
        detail=""
        if [[ "$reason" == *:* ]]; then detail="${reason#*:}"; fi
        detail="${detail#"${detail%%[![:space:]]*}"}"
        case "$category" in
          workers|access|time) ;;
          *) category="" ;;
        esac
        if [ -z "$category" ] || [ -z "$detail" ]; then
          category=""
        fi
      fi
      if [ -n "$category" ]; then
        mark_degraded "$run_dir" "$reason" "$final"
        return 75
      fi
      mark_status_warning "$run_dir" "degraded without a valid DEGRADED-REASON line; treating run as complete"
      return 0
      ;;
    *)
      reason="final message missing required STATUS: complete|degraded first line"
      mark_degraded "$run_dir" "$reason" "$final"
      return 75
      ;;
  esac
}

# run_agent <prompt-file> <run-dir> <timeout-seconds> [playbook-file]
# Normal path: thin call to the skill launcher. The shared timeout is owned by
# the launcher. A final message must begin with STATUS: complete or degraded.
# On timeout the caller records status timeout and does not advance state; a
# final status line or playbook update is preserved for the next run.
run_agent() {
  local prompt_file=$1 run_dir=$2 timeout_seconds=$3 playbook_file=${4:-}
  local workdir="$STATE/work/$(basename -- "$run_dir")"
  local chain_file="$run_dir/orchestrator-chain.tsv"
  local rc agent_reason had_errexit=0 playbook_before=0 started_epoch
  case $- in *e*) had_errexit=1 ;; esac

  if [ ! -s "$prompt_file" ]; then
    log "empty or missing prompt file: $prompt_file"
    return 66
  fi
  mkdir -p -- "$run_dir" "$workdir"
  rm -f -- "$run_dir/final-message.md"
  write_chain_file "$chain_file"
  if [ -n "$playbook_file" ]; then
    playbook_before="$(file_mtime_epoch "$playbook_file")"
  fi
  started_epoch="$(date +%s)"

  if [ ! -x "$ORCHESTRATOR_RUNNER" ]; then
    log "intelligence-orchestrator runner missing; using static emergency launcher"
    run_agent_static_emergency "$prompt_file" "$run_dir" "$timeout_seconds"
    rc=$?
    if [ "$rc" -eq 124 ]; then
      record_timeout "$run_dir" "$timeout_seconds" "$playbook_file" "$playbook_before" "$started_epoch"
      return 124
    fi
    if [ "$rc" -eq 0 ]; then
      set +e
      validate_final_status "$run_dir"
      rc=$?
      [ "$had_errexit" -eq 1 ] && set -e || set +e
      return "$rc"
    fi
    return "$rc"
  fi

  case $- in *e*) had_errexit=1 ;; esac
  set +e
  "$ORCHESTRATOR_RUNNER" \
    --prompt "$prompt_file" \
    --run-dir "$run_dir" \
    --work-dir "$workdir" \
    --timeout "$timeout_seconds" \
    --chain "$chain_file" \
    --state-dir "$STATE"
  rc=$?
  [ "$had_errexit" -eq 1 ] && set -e || set +e

  if [ "$rc" -eq 124 ]; then
    record_timeout "$run_dir" "$timeout_seconds" "$playbook_file" "$playbook_before" "$started_epoch"
    return 124
  fi

  if [ "$rc" -ne 0 ]; then
    agent_reason="$(jq -r '.reason // ""' "$run_dir/agent.json" 2>/dev/null || true)"
    if printf '%s' "$agent_reason" | grep -qi 'no final message'; then
      mark_degraded "$run_dir" "no final message; $agent_reason" "$run_dir/final-message.md"
      return 75
    fi
    return "$rc"
  fi

  set +e
  validate_final_status "$run_dir"
  rc=$?
  [ "$had_errexit" -eq 1 ] && set -e || set +e
  return "$rc"
}

post_alert() {
  local routine=$1
  local reason=$2
  local run_dir=$3
  local status=${4:-failed}
  local title="Daily maintenance: $routine failed"
  local body
  if [ "$status" = "degraded" ]; then title="Daily maintenance: $routine degraded"; fi

  body=$(printf 'Reason: %s\nRun directory: %s' "$(first_line "$reason")" "$run_dir")
  if ! curl -fsS --max-time 15 -X POST \
    -H "Title: $title" \
    -H "Priority: 3" \
    --data-binary "$body" \
    "$ALERTS_BASE_URL/alerts" >/dev/null; then
    log "failed to publish failure alert for routine=$routine"
    return 1
  fi
}
