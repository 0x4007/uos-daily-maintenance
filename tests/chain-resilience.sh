#!/usr/bin/env bash
# Chain cache fallback, model-health memory, and effective-chain reporting.
# Uses stub resolvers and stub CODEX_BIN; no inference, network, or alerts.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$HERE/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/uos-daily-chain-resilience.XXXXXX")"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; fi
  find "$TMP" -depth -delete
}
trap cleanup EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

FAKE_SKILL="$TMP/fake-skill"
mkdir -p "$FAKE_SKILL/scripts"
cp /home/codex/.codex/skills/intelligence-orchestrator/aliases.tsv "$FAKE_SKILL/aliases.tsv"
cp /home/codex/.codex/skills/intelligence-orchestrator/static-chain.tsv "$FAKE_SKILL/static-chain.tsv"
cat > "$FAKE_SKILL/scripts/resolve-chain.ts" <<'TS'
console.error("resolve-chain: gateway catalog failed: The operation was aborted due to timeout after 2 attempts");
Deno.exit(1);
TS
cat > "$FAKE_SKILL/scripts/run-orchestrator.sh" <<'SH2'
#!/usr/bin/env bash
exit 1
SH2
chmod +x "$FAKE_SKILL/scripts/run-orchestrator.sh"

GATEWAY_SKILL="$TMP/gateway-skill"
mkdir -p "$GATEWAY_SKILL/scripts"
cp /home/codex/.codex/skills/intelligence-orchestrator/aliases.tsv "$GATEWAY_SKILL/aliases.tsv"
cp /home/codex/.codex/skills/intelligence-orchestrator/static-chain.tsv "$GATEWAY_SKILL/static-chain.tsv"
cat > "$GATEWAY_SKILL/scripts/resolve-chain.ts" <<'TS'
console.log(JSON.stringify({
  source: "gateway",
  backup_source: "live",
  gateway_orchestrator: true,
  chain: [
    { model: "ubiquity/orchestrator", effort: "medium", note: "gateway orchestrator; backup=live" },
    { model: "gpt-6.2-astra", effort: "medium", note: "aa=62.19" }
  ]
}));
TS
cat > "$GATEWAY_SKILL/scripts/run-orchestrator.sh" <<'SH2'
#!/usr/bin/env bash
exit 1
SH2
chmod +x "$GATEWAY_SKILL/scripts/run-orchestrator.sh"

resolve_case() {
  local state=$1 skill=${2:-$FAKE_SKILL}
  UOS_DAILY_STATE="$state" INTELLIGENCE_ORCHESTRATOR_SKILL_DIR="$skill" \
    bash -c '
      set -euo pipefail
      source "$1/lib.sh"
      resolve_orchestrator_chain
      printf "%s|%s|%s\n" "$ORCHESTRATOR_CHAIN_SOURCE" "$ORCHESTRATOR_CHAIN_REASON" "$(orchestrator_chain_display)"
    ' _ "$ROOT"
}

# A fresh previous chain is used, filtered to the skill's explicit model set.
state="$TMP/cache-state"
mkdir -p "$state"
printf 'ubiquity/orchestrator\tmedium\tcached-gateway\ngpt-6.2-astra\tmedium\tcached\nclaude-opus-5-5\tmedium\tcached-2\nunknown-model\tmedium\tfiltered\n' \
  > "$state/orchestrator-chain.tsv"
touch -d '14 hours ago' "$state/orchestrator-chain.tsv"
result="$(resolve_case "$state")"
IFS='|' read -r source reason chain <<< "$result"
[ "$source" = "cache" ] || fail "catalog failure source=$source, expected cache"
case "$reason" in *'gateway catalog failed'*) ;; *) fail "cache reason lost the resolver failure: $reason" ;; esac
[ "$chain" = "ubiquity/orchestrator:medium,gpt-6.2-astra:medium,claude-opus-5-5:medium" ] \
  || fail "cache chain=$chain"
echo "PASS catalog failure -> source=cache chain=$chain"

# A gateway resolver report keeps the gateway source and its ranked backup.
state="$TMP/gateway-state"
mkdir -p "$state"
result="$(resolve_case "$state" "$GATEWAY_SKILL")"
IFS='|' read -r source reason chain <<< "$result"
[ "$source" = "gateway" ] || fail "gateway report source=$source"
case "$reason" in *'gateway orchestrator'*'live ranking'*) ;; *) fail "gateway reason=$reason" ;; esac
[ "$chain" = "ubiquity/orchestrator:medium,gpt-6.2-astra:medium" ] || fail "gateway chain=$chain"
echo "PASS gateway report -> source=gateway chain=$chain"

# No chain file falls back to static.
state="$TMP/no-cache-state"
mkdir -p "$state"
result="$(resolve_case "$state")"
IFS='|' read -r source reason chain <<< "$result"
[ "$source" = "static" ] || fail "no-cache source=$source, expected static"
[ "$chain" = "claude-fable-5-2:medium,gemini-4-neon:medium,gpt-6.2-astra:medium" ] \
  || fail "no-cache chain=$chain"
echo "PASS no cache -> source=static"

# The client-side display also caps an oversized gateway-orchestrator skip.
state="$TMP/gateway-cap-state"
mkdir -p "$state"
first_seen="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
until_long="$(date -u -d '+6 hours' +%Y-%m-%dT%H:%M:%SZ)"
printf '{"version":1,"models":[{"model":"ubiquity/orchestrator","failure_class":"rate_limit","first_seen":"%s","until":"%s"}]}\n' \
  "$first_seen" "$until_long" > "$state/model-health.json"
cap_json="$(UOS_DAILY_STATE="$state" UOS_DAILY_RESOLVED_CHAIN='ubiquity/orchestrator:medium,second-model:medium' \
  UOS_DAILY_RESOLVED_CHAIN_SOURCE='gateway' bash -c 'source "$1/lib.sh"; orchestrator_effective_chain_json' _ "$ROOT")"
jq -e '.[0].model == "ubiquity/orchestrator" and .[0].health == "skipped" and (.[0].health_skip | startswith("skipped: rate_limit until "))' \
  <<< "$cap_json" >/dev/null || fail "display did not cap gateway skip: $cap_json"
capped_until="$(jq -r '.[0].health_skip' <<< "$cap_json" | sed 's/^skipped: rate_limit until //')"
capped_delta=$(( $(date -u -d "$capped_until" +%s) - $(date -u -d "$first_seen" +%s) ))
[ "$capped_delta" -ge 890 ] && [ "$capped_delta" -le 910 ] \
  || fail "display gateway cap=${capped_delta}s"
echo "PASS display caps gateway skip at ${capped_delta}s"

# A chain older than 36 hours is not used.
state="$TMP/stale-state"
mkdir -p "$state"
printf 'gpt-6.2-astra\tmedium\tstale\n' > "$state/orchestrator-chain.tsv"
touch -d '37 hours ago' "$state/orchestrator-chain.tsv"
result="$(resolve_case "$state")"
IFS='|' read -r source reason chain <<< "$result"
[ "$source" = "static" ] || fail "stale source=$source, expected static"
echo "PASS 37h cache -> source=static"

# Reuse the same state across two routines and the next job.
cat > "$TMP/codex" <<'SH2'
#!/usr/bin/env bash
set -euo pipefail
out=""; model=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift; out="${1:-}" ;;
    -m) shift; model="${1:-}" ;;
  esac
  shift
done
cat >/dev/null
printf '%s\n' "$model" >> "$STUB_MODEL_LOG"
if [ "$model" = "first-model" ]; then
  message="exceeded retry limit, last status: 429 Too Many Requests"
  printf '{"type":"error","message":"%s"}\n' "$message"
  printf '{"type":"turn.failed","error":{"message":"%s"}}\n' "$message"
  printf '%s\n' "$message" >&2
  exit 1
fi
printf '{"type":"turn.completed"}\n'
printf 'STATUS: complete\nSTUB OK\n' > "$out"
SH2
chmod +x "$TMP/codex"
cat > "$TMP/catalog.json" <<'JSON'
{"data":[{"id":"first-model"},{"id":"second-model"}]}
JSON
cat > "$TMP/routine.sh" <<'SH2'
routine_name() { printf 'fake-routine\n'; }
routine_qualifies() { printf 'stub gate\n'; return 0; }
routine_run() {
  local run_dir=$1
  printf 'stub prompt\n' > "$run_dir/prompt.md"
  run_agent "$run_dir/prompt.md" "$run_dir" 30
}
SH2

state="$TMP/health-state"
log="$TMP/model-requests.log"
mkdir -p "$state"
: > "$log"
run_fake() {
  local run_dir=$1
  mkdir -p "$run_dir"
  UOS_DAILY_STATE="$state" \
  UOS_DAILY_RESOLVED_CHAIN="first-model:medium,second-model:medium" \
  UOS_DAILY_RESOLVED_CHAIN_SOURCE="resolved" \
  CODEX_BIN="$TMP/codex" UOS_MODEL_CATALOG_FILE="$TMP/catalog.json" \
  STUB_MODEL_LOG="$log" \
    bash "$ROOT/run.sh" --internal-one "$TMP/routine.sh" "$run_dir"
}
run_fake "$TMP/job1-routine1"
[ "$(cut -f1 "$log" | paste -sd, -)" = "first-model,second-model" ] \
  || fail "routine 1 did not fall back: $(cat "$log")"
jq -e '.models | length == 1 and .[0].model == "first-model" and .[0].failure_class == "rate_limit"' \
  "$state/model-health.json" >/dev/null || fail "rate-limit health not recorded"

: > "$log"
run_fake "$TMP/job1-routine2"
[ "$(cut -f1 "$log" | paste -sd, -)" = "second-model" ] \
  || fail "routine 2 did not skip marked model: $(cat "$log")"
jq -e '.attempt_count == 1 and .attempts[0].status == "skipped" and (.attempts[0].reason | startswith("skipped: rate_limit until "))' \
  "$TMP/job1-routine2/agent.json" >/dev/null || fail "routine 2 skip not reported"

: > "$log"
run_fake "$TMP/job2-routine1"
[ "$(cut -f1 "$log" | paste -sd, -)" = "second-model" ] \
  || fail "next job did not skip marked model: $(cat "$log")"
echo "PASS 429 skipped across routines and into the next job"

# Report the effective chain with the skip in the journal and summary.
state="$TMP/report-state"
mkdir -p "$state"
until="$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)"
printf '{"version":1,"models":[{"model":"first-model","failure_class":"rate_limit","first_seen":"%s","until":"%s"}]}\n' \
  "$until" "$until" > "$state/model-health.json"
cat > "$TMP/alerts.py" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
base = sys.argv[1]
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        body = b"[]"
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(base + "/alerts.port", "w", encoding="utf-8") as handle:
    handle.write(str(server.server_address[1]))
server.serve_forever()
PY
python3 "$TMP/alerts.py" "$TMP" &
SERVER_PID=$!
for _ in $(seq 1 100); do
  [ -s "$TMP/alerts.port" ] && break
  sleep 0.05
done
[ -s "$TMP/alerts.port" ] || fail "alerts stub did not start"

UOS_DAILY_STATE="$state" \
UOS_DAILY_ORCHESTRATOR_CHAIN="first-model:medium,second-model:medium" \
UOS_DAILY_ALERTS_BASE_URL="http://127.0.0.1:$(cat "$TMP/alerts.port")" \
CODEX_BIN="$TMP/codex" \
  bash "$ROOT/run.sh" --dry-run --only ntfy-alerts > "$TMP/dry-run.out" 2>&1 \
  || { cat "$TMP/dry-run.out" >&2; fail "dry-run failed"; }
grep -q 'orchestrator chain source=override chain=.*effective_chain=first-model:medium\[skipped: rate_limit until .*\],second-model:medium' \
  "$TMP/dry-run.out" || { cat "$TMP/dry-run.out" >&2; fail "journal line lacks effective skip"; }
summary="$(find "$state/runs" -name summary.json -print | head -n 1)"
[ -n "$summary" ] || fail "dry-run summary missing"
jq -e '.orchestrator_effective_chain[0].health == "skipped" and (.orchestrator_effective_chain[0].health_skip | startswith("skipped: rate_limit until ")) and .orchestrator_effective_chain[1].health == "available"' \
  "$summary" >/dev/null || { jq . "$summary" >&2; fail "summary effective chain lacks skip"; }
echo "PASS journal and summary report effective chain with skips"

# Gateway source is carried into the journal line and summary.
gateway_state="$TMP/gateway-report-state"
mkdir -p "$gateway_state"
UOS_DAILY_STATE="$gateway_state" \
INTELLIGENCE_ORCHESTRATOR_SKILL_DIR="$GATEWAY_SKILL" \
UOS_DAILY_ALERTS_BASE_URL="http://127.0.0.1:$(cat "$TMP/alerts.port")" \
CODEX_BIN="$TMP/codex" \
  bash "$ROOT/run.sh" --dry-run --only ntfy-alerts > "$TMP/gateway-dry-run.out" 2>&1 \
  || { cat "$TMP/gateway-dry-run.out" >&2; fail "gateway dry-run failed"; }
grep -q 'orchestrator chain source=gateway chain=ubiquity/orchestrator:medium,gpt-6.2-astra:medium' \
  "$TMP/gateway-dry-run.out" || { cat "$TMP/gateway-dry-run.out" >&2; fail "gateway journal line missing"; }
gateway_summary="$(find "$gateway_state/runs" -name summary.json -print | head -n 1)"
[ -n "$gateway_summary" ] || fail "gateway dry-run summary missing"
jq -e '.orchestrator_chain_source == "gateway" and .orchestrator_chain[0].model == "ubiquity/orchestrator" and .orchestrator_chain[0].effort == "medium"' \
  "$gateway_summary" >/dev/null || { jq . "$gateway_summary" >&2; fail "gateway summary source/chain missing"; }
echo "PASS gateway source in journal and summary"

printf 'chain-resilience tests: PASS\n'
