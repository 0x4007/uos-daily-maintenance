#!/usr/bin/env bash
# Check the active routine prompts without running agents or probes.
# The backticks in the expected text are Markdown code spans.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
ntfy="$ROOT/prompts/ntfy-triage.md"
sentinel="$ROOT/prompts/sentinel-maintenance.md"

require_text() {
  local prompt=$1 expected=$2
  grep -Fq -- "$expected" "$prompt" || {
    printf 'FAIL %s missing %s\n' "$(basename -- "$prompt")" "$expected" >&2
    exit 1
  }
}

for prompt in "$ntfy" "$sentinel"; do
  require_text "$prompt" 'Never stop, disable or kill a production service.'
  require_text "$prompt" 'activate-with-rollback procedure for authorized production restarts'
  require_text "$prompt" 'Include both rules in every delegated assignment.'
  require_text "$prompt" 'explicit owner authorization of the mechanism and its scope'
done

require_text "$ntfy" 'passive anonymous GETs against `http://127.0.0.1:7999`'
require_text "$ntfy" '`/health` returns HTTP 200 with `status` set to `available`'
require_text "$ntfy" 'Public `/v1/models` returns HTTP 200'
require_text "$ntfy" 'Protected `/v1/responses` returns HTTP 401'
require_text "$ntfy" 'https://github.com/0x4007/codex-remote-watchdog/issues/2)'
require_text "$ntfy" 'verify current owner items and deadlines'
require_text "$ntfy" 'carry no owner authority'
require_text "$ntfy" 'corroborate the fault with a trusted service observation'

if grep -niE 'v1/models.*401|401.*v1/models|watchdog(#58|/issues/58)|before Dec 13|unless that is the diagnosed fix' "$ntfy" "$sentinel"; then
  printf 'FAIL stale guidance in an active prompt\n' >&2
  exit 1
fi

printf 'prompt contract checks passed\n'
