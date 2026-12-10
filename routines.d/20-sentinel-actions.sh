#!/usr/bin/env bash
# Routine: daily Sentinel GitHub Actions maintenance.

SENTINEL_REPO="ubiquity-sentinel/sentinel"

routine_name() { printf '%s\n' "sentinel-actions"; }

SENTINEL_TIMEOUT_SECONDS=10800

# The run table must always cover at least the last 26 hours. Last success only
# extends the window backwards; it never shrinks it below 26 hours.
SENTINEL_WINDOW_SECONDS=93600
SENTINEL_RUN_LIMIT=500

sentinel_since() {
  local last="$STATE/sentinel/last-ok" now threshold mtime epoch
  now="$(date +%s)"
  threshold=$((now - SENTINEL_WINDOW_SECONDS))
  epoch="$threshold"
  if [ -e "$last" ]; then
    mtime="$(stat -c %Y -- "$last" 2>/dev/null || true)"
    case "$mtime" in
      ''|*[!0-9]*) mtime=0 ;;
    esac
    if [ "$mtime" -lt "$threshold" ]; then
      epoch="$mtime"
    fi
  fi
  date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ
}

sentinel_collect_runs() {
  local runs_file=$1 err_file since data
  since="$(sentinel_since)"
  SENTINEL_SINCE="$since"
  err_file="$(dirname -- "$runs_file")/gh.stderr"
  mkdir -p "$(dirname -- "$runs_file")"

  if ! data="$(gh run list -R "$SENTINEL_REPO" --created ">=$since" --limit "$SENTINEL_RUN_LIMIT" \
      --json databaseId,workflowName,conclusion,createdAt,updatedAt,event,headSha 2>"$err_file")"; then
    printf 'gh run list failed for %s: %s\n' "$SENTINEL_REPO" "$(first_line "$(cat "$err_file" 2>/dev/null || true)")"
    return 2
  fi
  if ! printf '%s' "$data" | jq -e 'type == "array"' >/dev/null 2>&1; then
    printf 'gh run list returned non-JSON output for %s\n' "$SENTINEL_REPO"
    return 2
  fi

  {
    printf 'databaseId\tworkflowName\tconclusion\tcreatedAt\tupdatedAt\tevent\theadSha\n'
    printf '%s' "$data" | jq -r '.[] | [.databaseId,.workflowName,(if (.conclusion // "") == "" then "in_progress" else .conclusion end),.createdAt,.updatedAt,.event,(.headSha // "")] | @tsv'
  } > "$runs_file"

  SENTINEL_COUNT="$(printf '%s' "$data" | jq 'length')"
  SENTINEL_TRUNCATED=0
  if [ "$SENTINEL_COUNT" -ge "$SENTINEL_RUN_LIMIT" ]; then
    SENTINEL_TRUNCATED=1
  fi
  SENTINEL_BY_WORKFLOW="$(printf '%s' "$data" | jq -r '
    group_by([.workflowName, (if (.conclusion // "") == "" then "in_progress" else .conclusion end)])
    | map("\(.[0].workflowName)/\(if (.[0].conclusion // "") == "" then "in_progress" else .[0].conclusion end)=\(length)")
    | join("; ")
  ')"
  return 0
}

routine_qualifies() {
  local runs_file="${UOS_ROUTINE_RUN_DIR:-$STATE/runs/manual}/runs.tsv"
  mkdir -p "$STATE/sentinel"
  if ! sentinel_collect_runs "$runs_file"; then
    return 2
  fi
  if [ "${SENTINEL_COUNT:-0}" -eq 0 ]; then
    printf '0 Sentinel runs since %s\n' "$SENTINEL_SINCE"
    return 0
  fi
  if [ "${SENTINEL_TRUNCATED:-0}" -eq 1 ]; then
    printf '%s Sentinel runs since %s (truncated at limit %s; narrow with a manual query): %s\n' \
      "$SENTINEL_COUNT" "$SENTINEL_SINCE" "$SENTINEL_RUN_LIMIT" "$SENTINEL_BY_WORKFLOW"
  else
    printf '%s Sentinel runs since %s: %s\n' "$SENTINEL_COUNT" "$SENTINEL_SINCE" "$SENTINEL_BY_WORKFLOW"
  fi
  return 0
}

routine_run() {
  local run_dir=$1 runs_file
  runs_file="$run_dir/runs.tsv"
  mkdir -p "$STATE/sentinel"

  if [ ! -s "$runs_file" ]; then
    if ! sentinel_collect_runs "$runs_file"; then
      printf 'failed to collect Sentinel runs for maintenance\n' >&2
      return 1
    fi
  fi

  {
    render_prompt sentinel-maintenance.md "$SENTINEL_TIMEOUT_SECONDS"
    printf '\n## This run\n\n'
    print_run_deadline "$RENDER_START_EPOCH" "$RENDER_DEADLINE_EPOCH"
    printf -- '- Current UTC time: %s\n' "$(iso_now)"
    printf -- '- Runs TSV: `%s`\n' "$runs_file"
    printf -- '- Run directory: `%s`\n' "$run_dir"
    printf -- '- Work directory: `%s/work/sentinel-actions`\n' "$STATE"
    printf -- '- Playbook: `%s/sentinel/playbook.md`\n' "$STATE"
    printf -- '- State directory: `%s`\n' "$STATE"
    printf -- '- Sentinel repository: `%s`\n' "$SENTINEL_REPO"
  } > "$run_dir/prompt.md"

  run_agent "$run_dir/prompt.md" "$run_dir" "$SENTINEL_TIMEOUT_SECONDS" "$STATE/sentinel/playbook.md" || return $?

  touch "$STATE/sentinel/last-ok"
  return 0
}
