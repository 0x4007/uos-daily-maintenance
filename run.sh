#!/usr/bin/env bash
# Dispatcher for uos-daily-maintenance.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

DRY_RUN=0
ONLY=""
FORCE=0
INTERNAL_FILE=""
INTERNAL_RUNDIR=""

usage() {
  cat <<'USAGE'
Usage: run.sh [--dry-run] [--only <routine>] [--force <routine>]

Runs every executable routine in routines.d in lexical order.
  --dry-run        Evaluate gates only; print decisions; no agent, no alert.
  --only <name>    Run only the named routine.
  --force <name>   Run only the named routine and bypass its gate.
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      ;;
    --only)
      shift
      ONLY="${1:-}"
      if [ -z "$ONLY" ]; then usage; exit 64; fi
      ;;
    --force)
      shift
      ONLY="${1:-}"
      if [ -z "$ONLY" ]; then usage; exit 64; fi
      FORCE=1
      ;;
    --internal-one)
      shift
      INTERNAL_FILE="${1:-}"
      shift
      INTERNAL_RUNDIR="${1:-}"
      if [ -z "$INTERNAL_FILE" ] || [ -z "$INTERNAL_RUNDIR" ]; then usage; exit 64; fi
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'run.sh: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 64
      ;;
  esac
  shift
done

write_result() {
  local run_dir=$1 name=$2 file=$3 status=$4 reason=$5 started_at=$6 duration=$7 exit_code=$8
  local serving_model="" attempt_count=0
  mkdir -p "$run_dir"
  if [ -f "$run_dir/agent.json" ]; then
    serving_model="$(jq -r '.serving_model // ""' "$run_dir/agent.json" 2>/dev/null || true)"
    attempt_count="$(jq -r '.attempt_count // 0' "$run_dir/agent.json" 2>/dev/null || true)"
  fi
  case "$attempt_count" in
    ''|*[!0-9]*) attempt_count=0 ;;
  esac
  jq -n \
    --arg name "$name" \
    --arg file "$file" \
    --arg status "$status" \
    --arg reason "$(first_line "$reason")" \
    --arg started_at "$started_at" \
    --argjson duration_seconds "$duration" \
    --argjson exit_code "$exit_code" \
    --arg serving_model "$serving_model" \
    --argjson attempt_count "$attempt_count" \
    '{name:$name,file:$file,status:$status,reason:$reason,started_at:$started_at,duration_seconds:$duration_seconds,exit_code:$exit_code,serving_model:$serving_model,attempt_count:$attempt_count}' \
    > "$run_dir/result.json"
}

routine_name_of() {
  local file=$1
  (
    set +e
    # shellcheck disable=SC1090
    source "$file" >/dev/null 2>&1
    if declare -F routine_name >/dev/null 2>&1; then
      routine_name
    fi
  )
}

internal_run_one() {
  local file=$1
  local run_dir=$2
  local name start_iso start_epoch end_epoch duration status reason gate_reason gate_output gate_rc run_rc exit_code

  # shellcheck disable=SC1090
  source "$file"
  name="$(routine_name)"
  mkdir -p "$run_dir"

  if ! declare -F routine_qualifies >/dev/null 2>&1 || ! declare -F routine_run >/dev/null 2>&1; then
    write_result "$run_dir" "$name" "$(basename -- "$file")" failed "routine is missing routine_qualifies or routine_run" "$(iso_now)" 0 1
    exit 1
  fi

  start_iso="$(iso_now)"
  start_epoch="$(date +%s)"
  gate_reason=""
  gate_rc=0
  run_rc=0
  exit_code=0

  if [ "${UOS_DAILY_FORCE:-0}" = "1" ] && [ "${UOS_DAILY_DRY_RUN:-0}" != "1" ]; then
    status="ok"
    gate_reason="gate bypassed (forced)"
  else
    set +e
    gate_output="$(routine_qualifies 2>&1)"
    gate_rc=$?
    set -e
    gate_reason="$(first_line "${gate_output:-}")"
    if [ -z "$gate_reason" ]; then
      gate_reason="gate returned $gate_rc without a reason"
    fi
    if [ "$gate_rc" -eq 0 ]; then
      status="ok"
    elif [ "$gate_rc" -eq 1 ]; then
      status="skipped"
    else
      status="gate_error"
      exit_code="$gate_rc"
    fi
    if [ "${UOS_DAILY_DRY_RUN:-0}" = "1" ]; then
      case "$status" in
        ok) status="would_run" ;;
        skipped) status="skipped" ;;
        gate_error) status="gate_error" ;;
      esac
      exit_code=0
    fi
  fi

  reason="$gate_reason"

  if [ "$status" = "ok" ]; then
    set +e
    routine_run "$run_dir"
    run_rc=$?
    set -e
    if [ "$run_rc" -eq 75 ]; then
      status="degraded"
      exit_code=75
      reason="$(jq -r '.degraded_reason // .reason // "orchestrator degraded"' "$run_dir/agent.json" 2>/dev/null || true)"
      [ -n "$reason" ] || reason="orchestrator degraded"
    elif [ "$run_rc" -eq 124 ]; then
      status="timeout"
      exit_code=124
      if [ -f "$run_dir/timeout.json" ]; then
        reason="$(jq -r '.reason // empty' "$run_dir/timeout.json" 2>/dev/null || true)"
      fi
      [ -n "$reason" ] || reason="timeout after unknown seconds; playbook updated: no"
    elif [ "$run_rc" -ne 0 ]; then
      status="failed"
      exit_code="$run_rc"
      reason="agent exit $run_rc; $gate_reason"
    elif [ "${UOS_DAILY_FORCE:-0}" = "1" ]; then
      reason="agent completed; gate bypassed (forced)"
    else
      reason="agent completed; $gate_reason"
    fi
  elif [ "$status" = "skipped" ]; then
    exit_code=0
  fi

  end_epoch="$(date +%s)"
  duration=$((end_epoch - start_epoch))
  write_result "$run_dir" "$name" "$(basename -- "$file")" "$status" "$reason" "$start_iso" "$duration" "$exit_code"

  if [ "${UOS_DAILY_DRY_RUN:-0}" != "1" ] && { [ "$status" = "failed" ] || [ "$status" = "degraded" ] || [ "$status" = "timeout" ] || [ "$status" = "gate_error" ]; }; then
    post_alert "$name" "$reason" "$run_dir" "$status" || true
  fi
  exit 0
}

main_run() {
  local run_id run_root start_iso finished_iso file name run_dir routine_rc matched chain_json chain_reason
  local effective_chain effective_chain_json
  local files=() result_files=() bad=0

  if [ -n "$INTERNAL_FILE" ]; then
    internal_run_one "$INTERNAL_FILE" "$INTERNAL_RUNDIR"
    return
  fi

  mkdir -p "$STATE"
  exec 9>"$STATE/run.lock"
  if ! flock -n 9; then
    log "another run is already active; exiting without work"
    exit 0
  fi

  run_id="$(date -u +%Y%m%dT%H%M%SZ)"
  run_root="$STATE/runs/$run_id"
  if [ -e "$run_root" ]; then
    run_root="$STATE/runs/${run_id}-$$"
  fi
  mkdir -p "$run_root"
  resolve_orchestrator_chain
  chain_json="$(orchestrator_chain_json)"
  effective_chain="$(orchestrator_effective_chain_display)"
  chain_reason="$ORCHESTRATOR_CHAIN_REASON"
  log "orchestrator chain source=$ORCHESTRATOR_CHAIN_SOURCE chain=$(orchestrator_chain_display) effective_chain=$effective_chain reason=$chain_reason"
  start_iso="$(iso_now)"

  while IFS= read -r file; do
    files+=("$file")
  done < <(find "$ROUTINES_DIR" -maxdepth 1 -type f -name '*.sh' -print | LC_ALL=C sort)

  if [ "${#files[@]}" -eq 0 ]; then
    log "no routines found in $ROUTINES_DIR"
    exit 1
  fi

  matched=0
  for file in "${files[@]}"; do
    name="$(routine_name_of "$file")"
    if [ -z "$name" ]; then
      log "routine file $file does not define routine_name; recording failure"
      write_result "$run_root/unroutined-$(basename -- "$file" .sh)" "unknown" "$(basename -- "$file")" failed "routine_name is missing" "$(iso_now)" 0 1
      continue
    fi
    if [ -n "$ONLY" ] && [ "$name" != "$ONLY" ]; then
      continue
    fi
    matched=$((matched + 1))
    run_dir="$run_root/$name"
    mkdir -p "$run_dir"
    set +e
    UOS_DAILY_STATE="$STATE" \
    UOS_DAILY_ALERTS_BASE_URL="$ALERTS_BASE_URL" \
    UOS_DAILY_DRY_RUN="$DRY_RUN" \
    UOS_DAILY_FORCE="$FORCE" \
    UOS_ROUTINE_RUN_DIR="$run_dir" \
      timeout --kill-after=30s "$ROUTINE_MAX_SECONDS" bash "$SCRIPT_DIR/run.sh" --internal-one "$file" "$run_dir" 9>&-
    routine_rc=$?
    set -e
    if [ ! -f "$run_dir/result.json" ]; then
      write_result "$run_dir" "$name" "$(basename -- "$file")" failed \
        "routine process exited $routine_rc without result.json (timeout or crash)" "$(iso_now)" 0 "$routine_rc"
    fi
  done

  if [ -n "$ONLY" ] && [ "$matched" -eq 0 ]; then
    log "no routine named $ONLY; exiting"
    exit 1
  fi

  finished_iso="$(iso_now)"
  effective_chain="$(orchestrator_effective_chain_display)"
  effective_chain_json="$(orchestrator_effective_chain_json)"
  log "orchestrator effective chain=$effective_chain"
  mapfile -t result_files < <(find "$run_root" -mindepth 2 -maxdepth 2 -type f -name result.json -print | LC_ALL=C sort)
  if [ "${#result_files[@]}" -gt 0 ]; then
    jq -s \
      --arg run_id "$(basename -- "$run_root")" \
      --arg started_at "$start_iso" \
      --arg finished_at "$finished_iso" \
      --argjson dry_run "$([ "$DRY_RUN" -eq 1 ] && printf 'true' || printf 'false')" \
      --arg orchestrator_chain_source "$ORCHESTRATOR_CHAIN_SOURCE" \
      --arg orchestrator_chain_reason "$chain_reason" \
      --argjson orchestrator_chain "$chain_json" \
      --argjson orchestrator_effective_chain "$effective_chain_json" \
      '{run_id:$run_id,started_at:$started_at,finished_at:$finished_at,dry_run:$dry_run,orchestrator_chain_source:$orchestrator_chain_source,orchestrator_chain_reason:$orchestrator_chain_reason,orchestrator_chain:$orchestrator_chain,orchestrator_effective_chain:$orchestrator_effective_chain,routines:.}' \
      "${result_files[@]}" > "$run_root/summary.json"
  else
    jq -n \
      --arg run_id "$(basename -- "$run_root")" \
      --arg started_at "$start_iso" \
      --arg finished_at "$finished_iso" \
      --argjson dry_run "$([ "$DRY_RUN" -eq 1 ] && printf 'true' || printf 'false')" \
      --arg orchestrator_chain_source "$ORCHESTRATOR_CHAIN_SOURCE" \
      --arg orchestrator_chain_reason "$chain_reason" \
      --argjson orchestrator_chain "$chain_json" \
      --argjson orchestrator_effective_chain "$effective_chain_json" \
      '{run_id:$run_id,started_at:$started_at,finished_at:$finished_at,dry_run:$dry_run,orchestrator_chain_source:$orchestrator_chain_source,orchestrator_chain_reason:$orchestrator_chain_reason,orchestrator_chain:$orchestrator_chain,orchestrator_effective_chain:$orchestrator_effective_chain,routines:[]}' \
      > "$run_root/summary.json"
  fi

  while IFS= read -r line; do
    if [ "$DRY_RUN" -eq 1 ]; then
      log "DRY-RUN $line"
    else
      log "$line"
    fi
  done < <(jq -r '.routines[] | "routine=\(.name) status=\(.status) exit=\(.exit_code) duration=\(.duration_seconds)s model=\(if (.serving_model // "") == "" then "-" else .serving_model end) attempts=\(.attempt_count // 0) reason=\(.reason | gsub("\n"; " "))"' "$run_root/summary.json")

  log "summary: $run_root/summary.json"

  if [ "$DRY_RUN" -eq 0 ]; then
    find "$STATE/runs" -mindepth 1 -maxdepth 1 -type d ! -path "$run_root" -mtime +30 -exec rm -rf -- {} + 2>/dev/null || true
  fi

  bad="$(jq '[.routines[] | select(.status=="failed" or .status=="degraded" or .status=="timeout" or .status=="gate_error")] | length' "$run_root/summary.json")"
  if [ "$DRY_RUN" -eq 0 ] && [ "$bad" -gt 0 ]; then
    exit 1
  fi
  exit 0
}

main_run
