#!/usr/bin/env bash
# Dispatcher tests: stub CODEX_BIN, stub gh, stub alerts server, temp state.
# Covers the status contract end to end, the ntfy self-alert filter, and the
# Sentinel 26h window.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$HERE/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/uos-daily-dispatcher-test.XXXXXX")"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi
  rm -rf -- "$TMP"
}
trap cleanup EXIT

SKILL_DIR="${INTELLIGENCE_ORCHESTRATOR_SKILL_DIR:-/home/codex/.codex/skills/intelligence-orchestrator}"
skill_tree_hash() {
  ( cd "$SKILL_DIR" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}' )
}
SKILL_HASH_BEFORE="$(skill_tree_hash)"

PORT_FILE="$TMP/port"
cat > "$TMP/alerts-server.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

base = sys.argv[1]
port_file = base + "/port"
messages_file = base + "/messages.jsonl"

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        if self.path.startswith("/alerts/json"):
            try:
                body = open(messages_file, "rb").read()
            except FileNotFoundError:
                body = b""
            self.send_response(200)
            self.send_header("Content-Type", "application/x-ndjson")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()
    def do_POST(self):
        if self.path == "/alerts":
            length = int(self.headers.get("Content-Length", "0") or 0)
            body = self.rfile.read(length).decode("utf-8", "replace")
            record = {"title": self.headers.get("Title", ""), "body": body}
            with open(base + "/posted.jsonl", "a", encoding="utf-8") as handle:
                handle.write(json.dumps(record) + "\n")
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")
            return
        self.send_response(404)
        self.end_headers()

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as handle:
    handle.write(str(server.server_address[1]))
server.serve_forever()
PY
python3 "$TMP/alerts-server.py" "$TMP" &
SERVER_PID=$!
for _ in $(seq 1 50); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.1
done
[ -s "$PORT_FILE" ] || { echo "stub alerts server did not start" >&2; exit 1; }
ALERTS_URL="http://127.0.0.1:$(cat "$PORT_FILE")"

mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  run)
    if [ "${2:-}" = "list" ]; then printf '[]\n'; exit 0; fi
    ;;
esac
printf 'stub gh: unexpected args: %s\n' "$*" >&2
exit 1
SH
chmod +x "$TMP/bin/gh"

cat > "$TMP/bin/codex" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift; out="${1:-}" ;;
  esac
  shift
done
cat >/dev/null
printf '{"type":"turn.completed"}\n'
case "${STUB_FINAL:-complete}" in
  complete)
    printf 'STATUS: complete\nReviewed and reported. Open items: none.\n' > "$out"
    ;;
  degraded)
    printf 'STATUS: degraded\nDEGRADED-REASON: workers: worker start failed twice with exit 1\n' > "$out"
    ;;
  degraded-no-reason)
    printf 'STATUS: degraded\nEverything is fine, but an open PR remains.\n' > "$out"
    ;;
  timeout)
    printf 'STATUS: complete\nFinished the safe work before the deadline.\n' > "$out"
    mkdir -p "$UOS_DAILY_STATE/ntfy"
    printf 'run update\n' >> "$UOS_DAILY_STATE/ntfy/playbook.md"
    exit 124
    ;;
  *)
    printf 'STATUS: complete\n' > "$out"
    ;;
esac
SH
chmod +x "$TMP/bin/codex"

# One normal alert plus one of this job's own alerts. The gate must qualify on
# the normal alert; the agent input must not contain the "Daily maintenance:" one.
cat > "$TMP/messages.jsonl" <<'JSON'
{"id":"a1","title":"Disk space: vps","message":"Disk is at 81%"}
{"id":"d1","title":"Daily maintenance: sentinel-actions degraded","message":"old self alert"}
JSON

run_case() {
  local name=$1 stub_final=$2 state
  state="$TMP/state-$name"
  rm -rf -- "$state"
  mkdir -p "$state"
  : > "$TMP/posted.jsonl"
  set +e
  PATH="$TMP/bin:$PATH" \
  CODEX_BIN="$TMP/bin/codex" \
  UOS_DAILY_STATE="$state" \
  UOS_DAILY_ALERTS_BASE_URL="$ALERTS_URL" \
  STUB_FINAL="$stub_final" \
    "$ROOT/run.sh" > "$TMP/$name.out" 2>&1
  local rc=$?
  set -e
  echo "$rc"
}

echo "== (a) STATUS: complete with open problems"
rc="$(run_case a complete)"
[ "$rc" = "0" ] || { echo "FAIL a: rc=$rc" >&2; cat "$TMP/a.out" >&2; exit 1; }
state="$TMP/state-a"
[ -e "$state/ntfy/last-ok" ] || { echo "FAIL a: ntfy last-ok not advanced" >&2; cat "$TMP/a.out" >&2; exit 1; }
[ -s "$state/ntfy/seen-ids" ] || { echo "FAIL a: ntfy seen-ids not advanced" >&2; exit 1; }
grep -q 'a1' "$state/ntfy/seen-ids" || { echo "FAIL a: normal alert id not seen" >&2; exit 1; }
grep -q 'd1' "$state/ntfy/seen-ids" || { echo "FAIL a: self alert id not marked seen" >&2; exit 1; }
[ -e "$state/sentinel/last-ok" ] || { echo "FAIL a: sentinel last-ok not advanced" >&2; exit 1; }
[ -s "$TMP/posted.jsonl" ] && { echo "FAIL a: alerts were posted" >&2; cat "$TMP/posted.jsonl" >&2; exit 1; }
summary="$state"/runs/*/summary.json
jq -e '.routines | all(.status == "ok" and .exit_code == 0)' $summary >/dev/null \
  || { echo "FAIL a: routines not ok" >&2; cat $summary >&2; exit 1; }
grep -q 'Daily maintenance: sentinel-actions degraded' "$state"/runs/*/ntfy-alerts/alerts.raw.json \
  || { echo "FAIL a: raw alerts lost the self alert" >&2; exit 1; }
if grep -q 'Daily maintenance: sentinel-actions degraded' "$state"/runs/*/ntfy-alerts/alerts.json; then
  echo "FAIL a: prompt input contains a self alert" >&2; exit 1
fi
prompt_file="$(find "$state"/runs -path '*/ntfy-alerts/prompt.md' -print | head -n 1)"
[ -n "$prompt_file" ] || { echo "FAIL a: ntfy prompt missing" >&2; exit 1; }
grep -q 'You will be killed at the deadline. Plan against it.' "$prompt_file" \
  || { echo "FAIL a: deadline rule missing from prompt" >&2; exit 1; }
grep -q '^- Start time (UTC): ' "$prompt_file" || { echo "FAIL a: start time missing" >&2; exit 1; }
grep -q '^- Hard deadline (UTC): ' "$prompt_file" || { echo "FAIL a: hard deadline missing" >&2; exit 1; }
! grep -q '{DEADLINE_UTC}\|{BUDGET_MINUTES}' "$prompt_file" \
  || { echo "FAIL a: unsubstituted deadline placeholder" >&2; exit 1; }
start_epoch="$(date -u -d "$(sed -n 's/^- Start time (UTC): //p' "$prompt_file")" +%s)"
deadline_epoch="$(date -u -d "$(sed -n 's/^- Hard deadline (UTC): //p' "$prompt_file")" +%s)"
[ $((deadline_epoch - start_epoch)) -eq 10800 ] \
  || { echo "FAIL a: deadline delta $((deadline_epoch - start_epoch))" >&2; exit 1; }
echo "PASS a rc=0 state advanced, zero alerts, self alert filtered, prompt deadline ${start_epoch}->${deadline_epoch}"

echo "== (b) STATUS: degraded with a valid reason"
rc="$(run_case b degraded)"
[ "$rc" = "1" ] || { echo "FAIL b: rc=$rc expected 1" >&2; cat "$TMP/b.out" >&2; exit 1; }
state="$TMP/state-b"
[ ! -e "$state/ntfy/last-ok" ] || { echo "FAIL b: ntfy last-ok advanced" >&2; exit 1; }
[ ! -e "$state/sentinel/last-ok" ] || { echo "FAIL b: sentinel last-ok advanced" >&2; exit 1; }
[ "$(wc -l < "$TMP/posted.jsonl")" -eq 2 ] || { echo "FAIL b: expected 2 alerts (one per routine), got $(wc -l < "$TMP/posted.jsonl")" >&2; cat "$TMP/posted.jsonl" >&2; exit 1; }
jq -e 'select(.title == "Daily maintenance: ntfy-alerts degraded")' "$TMP/posted.jsonl" >/dev/null \
  || { echo "FAIL b: missing ntfy degraded alert" >&2; exit 1; }
jq -e '.routines | all(.status == "degraded" and .exit_code == 75)' "$state"/runs/*/summary.json >/dev/null \
  || { echo "FAIL b: routines not degraded" >&2; exit 1; }
echo "PASS b rc=1 state not advanced, alerts posted"

echo "== (c) STATUS: degraded without a valid reason line"
rc="$(run_case c degraded-no-reason)"
[ "$rc" = "0" ] || { echo "FAIL c: rc=$rc expected 0" >&2; cat "$TMP/c.out" >&2; exit 1; }
state="$TMP/state-c"
[ -e "$state/ntfy/last-ok" ] || { echo "FAIL c: ntfy last-ok not advanced" >&2; exit 1; }
[ -s "$TMP/posted.jsonl" ] && { echo "FAIL c: alerts were posted" >&2; exit 1; }
grep -q 'WARNING: routine run dir' "$TMP/c.out" || { echo "FAIL c: no warning logged" >&2; cat "$TMP/c.out" >&2; exit 1; }
masked="$(jq -r '.routines | map(.status) | join(",")' "$state"/runs/*/summary.json)"
[ "$masked" = "ok,ok" ] || { echo "FAIL c: statuses $masked, expected ok,ok" >&2; exit 1; }
echo "PASS c rc=0 warning logged, treated as complete, zero alerts"

echo "== (t) timeout keeps work, posts alerts, does not advance state"
rc="$(run_case t timeout)"
[ "$rc" = "1" ] || { echo "FAIL t: rc=$rc expected 1" >&2; cat "$TMP/t.out" >&2; exit 1; }
state="$TMP/state-t"
[ ! -e "$state/ntfy/last-ok" ] || { echo "FAIL t: ntfy last-ok advanced" >&2; exit 1; }
[ ! -e "$state/sentinel/last-ok" ] || { echo "FAIL t: sentinel last-ok advanced" >&2; exit 1; }
statuses="$(jq -r '.routines | map(.status) | unique | join(",")' "$state"/runs/*/summary.json)"
[ "$statuses" = "timeout" ] || { echo "FAIL t: statuses $statuses" >&2; exit 1; }
jq -e '.routines | all(.exit_code == 124 and (.reason | test("^timeout after [0-9]+s; playbook updated: (yes|no)$")))' "$state"/runs/*/summary.json >/dev/null \
  || { echo "FAIL t: bad timeout reasons" >&2; cat "$state"/runs/*/summary.json >&2; exit 1; }
jq -e '.reason == "timeout after 10800s; playbook updated: yes"' "$state"/runs/*/ntfy-alerts/timeout.json >/dev/null \
  || { echo "FAIL t: ntfy timeout reason" >&2; cat "$state"/runs/*/ntfy-alerts/timeout.json >&2; exit 1; }
jq -e '.reason == "timeout after 10800s; playbook updated: no"' "$state"/runs/*/sentinel-actions/timeout.json >/dev/null \
  || { echo "FAIL t: sentinel timeout reason" >&2; cat "$state"/runs/*/sentinel-actions/timeout.json >&2; exit 1; }
[ "$(wc -l < "$TMP/posted.jsonl")" -eq 2 ] || { echo "FAIL t: expected 2 alerts" >&2; cat "$TMP/posted.jsonl" >&2; exit 1; }
jq -e 'select(.title == "Daily maintenance: ntfy-alerts failed")' "$TMP/posted.jsonl" >/dev/null \
  || { echo "FAIL t: missing ntfy timeout alert" >&2; exit 1; }
echo "PASS t rc=1 status timeout, playbook yes/no, 2 alerts, state not advanced"

echo "== (d) Sentinel window >= 26h when last-ok is 2h old"
state="$TMP/state-d"
rm -rf -- "$state"; mkdir -p "$state/sentinel" "$state/ntfy"
touch -d '2 hours ago' "$state/sentinel/last-ok"
date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%SZ > "$TMP/last-ok-2h"
since="$(PATH="$TMP/bin:$PATH" bash -c 'source "$1"; STATE="$2"; sentinel_since' _ "$ROOT/routines.d/20-sentinel-actions.sh" "$state")"
since_epoch="$(date -u -d "$since" +%s)"
now_epoch="$(date -u +%s)"
age=$((now_epoch - since_epoch))
[ "$age" -ge 93590 ] || { echo "FAIL d: since age ${age}s < 26h ($since)" >&2; exit 1; }
[ "$age" -le 93700 ] || { echo "FAIL d: since age ${age}s unexpectedly large" >&2; exit 1; }
# The gate reason must state the same 26h window, and a full 500 rows must be
# reported as truncated.
PATH="$TMP/bin:$PATH" STATE="$state" UOS_DAILY_STATE="$state" UOS_ROUTINE_RUN_DIR="$state/runs/manual" \
  bash -c 'source "$1"; routine_qualifies' _ "$ROOT/routines.d/20-sentinel-actions.sh" > "$TMP/d.out"
grep -q "0 Sentinel runs since $since" "$TMP/d.out" || { echo "FAIL d: gate reason window mismatch: $(cat "$TMP/d.out")" >&2; exit 1; }
echo "PASS d since=$since age=${age}s >= 26h"

cat > "$TMP/bin/gh-truncated" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
python3 - <<'PY'
import json
rows = []
for i in range(500):
    rows.append({"databaseId": i, "workflowName": "sentinel-ci", "conclusion": "success",
                 "createdAt": "2026-12-08T00:00:00Z", "updatedAt": "2026-12-08T00:01:00Z",
                 "event": "pull_request", "headSha": "deadbeef"})
print(json.dumps(rows))
PY
SH
chmod +x "$TMP/bin/gh-truncated"
mkdir -p "$TMP/bin-trunc"
ln -sf "$TMP/bin/gh-truncated" "$TMP/bin-trunc/gh"
PATH="$TMP/bin-trunc:$PATH" STATE="$state" UOS_DAILY_STATE="$state" UOS_ROUTINE_RUN_DIR="$state/runs/manual" \
  bash -c 'source "$1"; routine_qualifies' _ "$ROOT/routines.d/20-sentinel-actions.sh" > "$TMP/d-trunc.out"
grep -q '(truncated at limit 500' "$TMP/d-trunc.out" || { echo "FAIL d: truncation not reported: $(cat "$TMP/d-trunc.out")" >&2; exit 1; }
echo "PASS d truncation reported at 500 rows"

echo "== skill tree stays byte-identical across the whole test run"
SKILL_HASH_AFTER="$(skill_tree_hash)"
[ "$SKILL_HASH_BEFORE" = "$SKILL_HASH_AFTER" ] \
  || { echo "FAIL skill tree changed: before=$SKILL_HASH_BEFORE after=$SKILL_HASH_AFTER" >&2; exit 1; }
printf 'PASS skill tree unchanged: before=%s after=%s\n' "$SKILL_HASH_BEFORE" "$SKILL_HASH_AFTER"

echo "== replay today's real final messages through the classifier"
REPLAY_DIR="$TMP/replay"
mkdir -p "$REPLAY_DIR"
REAL_RUNS=/var/lib/uos-daily-maintenance/runs/20261208T121700Z
for routine in ntfy-alerts sentinel-actions; do
  final="$REAL_RUNS/$routine/final-message.md"
  [ -s "$final" ] || { echo "FAIL replay: missing $final" >&2; exit 1; }
  mkdir -p "$REPLAY_DIR/$routine"
  cp -- "$final" "$REPLAY_DIR/$routine/final-message.md"
  printf '{"status":"served"}\n' > "$REPLAY_DIR/$routine/agent.json"
done
UOS_DAILY_STATE="$TMP/replay-state" bash -c '
  set -euo pipefail
  source "$1"
  for routine in ntfy-alerts sentinel-actions; do
    set +e
    validate_final_status "$2/$routine" > "$2/$routine.out" 2>&1
    rc=$?
    set -e
    status="$(jq -r ".final_status // \"complete\"" "$2/$routine/agent.json")"
    printf "%s rc=%s final_status=%s\n" "$routine" "$rc" "$status"
    [ "$rc" -eq 0 ] || exit 1
    [ "$status" = "complete-warning" ] || exit 1
  done
' _ "$ROOT/lib.sh" "$REPLAY_DIR"
echo "PASS replay: both real finals complete after the wording fail-open"

printf 'dispatcher tests: PASS\n'
