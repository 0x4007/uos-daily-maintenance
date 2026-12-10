#!/usr/bin/env bash
# Routine: daily ntfy alert triage.

routine_name() { printf '%s\n' "ntfy-alerts"; }

NTFY_TIMEOUT_SECONDS=10800

ntfy_since() {
  local last="$STATE/ntfy/last-ok" now mtime
  now="$(date +%s)"
  if [ ! -e "$last" ]; then
    printf '72h'
    return 0
  fi
  mtime="$(stat -c %Y -- "$last" 2>/dev/null || true)"
  case "$mtime" in
    ''|*[!0-9]*) mtime=0 ;;
  esac
  if [ $((now - mtime)) -gt 108000 ]; then
    printf '72h'
  else
    printf '26h'
  fi
}

routine_qualifies() {
  local since body seen total count
  mkdir -p "$STATE/ntfy"
  since="$(ntfy_since)"
  NTFY_SINCE="$since"

  if ! body="$(curl -fsS --max-time 20 "$ALERTS_BASE_URL/alerts/json?poll=1&since=$since" 2>/dev/null)"; then
    printf 'curl failed: %s/alerts/json\n' "$ALERTS_BASE_URL"
    return 2
  fi

  seen=""
  if [ -f "$STATE/ntfy/seen-ids" ]; then
    seen="$(cat "$STATE/ntfy/seen-ids")"
  fi

  if ! total="$(printf '%s' "$body" | jq -s 'length' 2>/dev/null)"; then
    printf 'alert response was not valid JSONL\n'
    return 2
  fi
  if ! count="$(printf '%s' "$body" | jq -s --arg seen "$seen" '
      ($seen | split("\n") | map(select(length > 0)) | unique) as $seenIds
      | [ .[] | select(type == "object")
          | ((.id // .mid // "") | tostring) as $id
          | select($id != "")
          | select(($seenIds | index($id)) == null)
          | select((((.title // "") | tostring | startswith("Daily maintenance:")) | not))
        ] | length
    ' 2>/dev/null)"; then
    printf 'alert response was not valid JSONL\n'
    return 2
  fi

  if [ "$count" -gt 0 ]; then
    printf '%s new alert message(s) in the last %s (%s total)\n' "$count" "$since" "$total"
    return 0
  fi
  printf 'no new alerts in the last %s (%s total)\n' "$since" "$total"
  return 1
}

routine_run() {
  local run_dir=$1 since ids_file
  mkdir -p "$STATE/ntfy"
  since="${NTFY_SINCE:-$(ntfy_since)}"

  if ! curl -fsS --max-time 30 "$ALERTS_BASE_URL/alerts/json?poll=1&since=$since" -o "$run_dir/alerts.json"; then
    printf 'failed to fetch alerts for triage\n' >&2
    return 1
  fi
  # The prompt input must never include this job's own failure/degraded alerts.
  # Keep the raw response as alerts.raw.json for audit, and hand the agent the
  # filtered JSONL at alerts.json.
  mv -f -- "$run_dir/alerts.json" "$run_dir/alerts.raw.json"
  if ! jq -c 'select((((.title // "") | tostring | startswith("Daily maintenance:")) | not))' \
      "$run_dir/alerts.raw.json" > "$run_dir/alerts.json" 2>/dev/null; then
    printf 'failed to filter this job\047s own alerts from the alert stream\n' >&2
    return 1
  fi

  {
    render_prompt ntfy-triage.md "$NTFY_TIMEOUT_SECONDS"
    printf '\n## This run\n\n'
    print_run_deadline "$RENDER_START_EPOCH" "$RENDER_DEADLINE_EPOCH"
    printf -- '- Current UTC time: %s\n' "$(iso_now)"
    printf -- '- Alerts JSONL (local server; same stream as public alerts): `%s`\n' "$run_dir/alerts.json"
    printf -- '- Run directory: `%s`\n' "$run_dir"
    printf -- '- Work directory: `%s/work/ntfy-alerts`\n' "$STATE"
    printf -- '- Playbook: `%s/ntfy/playbook.md`\n' "$STATE"
    printf -- '- State directory: `%s`\n' "$STATE"
  } > "$run_dir/prompt.md"

  run_agent "$run_dir/prompt.md" "$run_dir" "$NTFY_TIMEOUT_SECONDS" "$STATE/ntfy/playbook.md" || return $?

  ids_file="$STATE/ntfy/seen-ids"
  # Mark every message that was visible in this window as seen, including the
  # self-alerts filtered out of alerts.json, so they cannot re-qualify later.
  cat "$run_dir/alerts.raw.json" "$run_dir/alerts.json" \
    | jq -r '(.id // .mid // empty) | tostring' >> "$ids_file"
  LC_ALL=C sort -u "$ids_file" -o "$ids_file"
  touch "$STATE/ntfy/last-ok"
  return 0
}
