#!/usr/bin/env bash
# Idempotent installer for uos-daily-maintenance.
set -euo pipefail

# The checkout containing this script is the only installation source.
SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DEST_DIR=/usr/local/libexec/uos-daily-maintenance
STATE_DIR=/var/lib/uos-daily-maintenance
UNIT_DIR=/etc/systemd/system
SERVICE_USER=codex
SERVICE_GROUP=codex
HANDOFF_PLAYBOOK=/home/codex/Documents/Codex/2026-11-13/claude-rc-set-up-claude-remote/alerts-triage-playbook.md

if [ "$(id -u)" -ne 0 ]; then
  printf 'install.sh: run as root\n' >&2
  exit 1
fi
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
  printf 'install.sh: service user %s does not exist\n' "$SERVICE_USER" >&2
  exit 1
fi
if ! command -v systemctl >/dev/null 2>&1; then
  printf 'install.sh: systemctl is not available\n' >&2
  exit 1
fi

install -d -m 0755 "$DEST_DIR" "$DEST_DIR/routines.d" "$DEST_DIR/prompts"
install -m 0755 "$SRC_DIR/run.sh" "$SRC_DIR/lib.sh" "$DEST_DIR/"
install -m 0755 "$SRC_DIR"/routines.d/*.sh "$DEST_DIR/routines.d/"
install -m 0644 "$SRC_DIR"/prompts/*.md "$DEST_DIR/prompts/"
install -m 0644 "$SRC_DIR/README.md" "$SRC_DIR/sentinel-playbook.seed.md" "$DEST_DIR/"
if [ -f "$SRC_DIR/ntfy-playbook.seed.md" ]; then
  install -m 0644 "$SRC_DIR/ntfy-playbook.seed.md" "$DEST_DIR/"
fi

install -m 0644 "$SRC_DIR/systemd/uos-daily-maintenance.service" "$UNIT_DIR/"
install -m 0644 "$SRC_DIR/systemd/uos-daily-maintenance.timer" "$UNIT_DIR/"
install -d -m 0755 "$UNIT_DIR/uos-daily-maintenance.service.d"
install -m 0644 "$SRC_DIR/systemd/zz-resources.conf" "$UNIT_DIR/uos-daily-maintenance.service.d/zz-resources.conf"

install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0700 \
  "$STATE_DIR" "$STATE_DIR/ntfy" "$STATE_DIR/sentinel" "$STATE_DIR/work" "$STATE_DIR/runs"

ntfy_seed="$SRC_DIR/ntfy-playbook.seed.md"
if [ -f "$HANDOFF_PLAYBOOK" ]; then
  ntfy_seed="$HANDOFF_PLAYBOOK"
fi
if [ ! -e "$STATE_DIR/ntfy/playbook.md" ]; then
  install -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0644 "$ntfy_seed" "$STATE_DIR/ntfy/playbook.md"
  printf 'seeded %s\n' "$STATE_DIR/ntfy/playbook.md"
else
  printf 'preserved existing %s\n' "$STATE_DIR/ntfy/playbook.md"
fi
if [ ! -e "$STATE_DIR/sentinel/playbook.md" ]; then
  install -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0644 "$SRC_DIR/sentinel-playbook.seed.md" "$STATE_DIR/sentinel/playbook.md"
  printf 'seeded %s\n' "$STATE_DIR/sentinel/playbook.md"
else
  printf 'preserved existing %s\n' "$STATE_DIR/sentinel/playbook.md"
fi

systemctl daemon-reload
systemctl enable --now uos-daily-maintenance.timer

printf '\nTimer state:\n'
systemctl is-enabled uos-daily-maintenance.timer
systemctl is-active uos-daily-maintenance.timer
systemctl list-timers uos-daily-maintenance.timer --no-pager

if systemctl is-active --quiet uos-daily-maintenance.service; then
  printf 'WARNING: uos-daily-maintenance.service is active; a real run may have started.\n' >&2
fi
