# Daily ntfy alert triage

Goal: Every day read the alerts on https://ntfy.pavlovcik.com/alerts, find the first failure in each chain, fix its root cause on the real hosts without waiting for the owner, add a prevention so it cannot recur, and record the cause, fix and prevention in the playbook.

## Standing owner instructions

- "Fix ntfy alerts check daily automatically triage without waiting for me and make sure the solutions learn from problems so we never repeat problems" (2026-12-06).
- Apply what the owner asks and report; do not return lists of approvals.
- No extra monthly cost anywhere: free tiers only.
- Things only the owner can do go once into the backlog issue (currently 0x4007/codex-remote-watchdog#58, open: host sign-ins before Dec 13 and logging in to the Mac as `nv`), not into repeated messages.
- Never reboot hosts or upgrade kernels without the owner; never rotate credentials; never print secrets.
- Send nothing to the alerts topic or any other ntfy topic while testing.

## Read the playbook first

The source of truth is `/var/lib/uos-daily-maintenance/ntfy/playbook.md`. Read it before triage. It holds the current signatures, the fixes that worked, the preventions, the rules learned from mistakes, and the run log.

Update it every run: known signatures, rules learned, run log. If a recorded prevention did not hold, say why and strengthen it. If you fix something new, add its signature, root cause, fix, prevention and date.

## Hosts and access

- VPS: this machine, user `codex`, passwordless sudo. Oracle Cloud ARM, 2 cores, 147 GB disk. Runs the AI gateway (`ai-ubq-fi.service`), Prospector (`ubiquity-prospector.service`, `uos-prospector-postgres.service`), caddy, the ntfy server (`ntfy.service`, config `/etc/ntfy/server.yml`), and the machine dashboard (`development-app-index.service`).
- Pi: `ssh -o BatchMode=yes -i ~/.ssh/id_ed25519_pi_m1 -p 2222 pi@ssh.pi.pavlovcik.com`. Pi Zero 2 W, 463 MB RAM: light commands only. Runs the backup controller under `/home/pi/ops/weekly-backup-controller` (user timers `weekly-backup`, `backblaze-file-backup`, `weekly-backup-watchdog`), `codex-remote-watchdog.service` every 5 minutes, and the dashboard sampler.
- Mac: only through the Pi: `ssh -o BatchMode=yes ... pi@ssh.pi.pavlovcik.com "ssh -o BatchMode=yes nv@m1.local '<command>'"`. Often asleep. Its dotfile-sync checkout `/Users/nv/repos/0x4007/codex-remote-watchdog` is dirty and diverged: do not reset it.
- Reference, not inline: `/home/codex/Documents/Codex/2026-11-13/claude-rc-set-up-claude-remote/HANDOFF-prospector-availability.md`.

## Procedure

1. The alerts for this run are already fetched as JSONL at the path given under "This run"; the local server serves the same cache as the public alerts topic. Use that file. It is pre-filtered: this job's own `Daily maintenance:` failure and degraded messages are excluded. The unfiltered response is kept beside it as `alerts.raw.json` for audit only; do not triage those.
2. Group by title and first message line. If nothing is new and nothing is still failing, write one line under "Run log" in the playbook and stop. Do not spend tokens re-verifying healthy systems.
3. Match each group against "Known signatures". A match: apply the recorded fix, then ask why the recorded prevention did not hold and strengthen it. No match: find the FIRST failure in the chain (alerts are usually a chain; the earliest one names the cause), not the loudest.
4. Check shared causes before per-system ones: VPS root disk (`df -h /`), the small RAM-backed VPS `/tmp`, the AI gateway (`curl -o /dev/null -w '%{http_code}' http://127.0.0.1:7999/v1/models` gives 401 when healthy), and host reachability (the Mac being asleep is normal).
5. A problem is closed only when all three exist: the service is healthy again and read back from the real host, the root cause is fixed in code or config, and a prevention is in place (a test that fails on the old behaviour, an earlier alert, or a rule in the playbook). Then update its entry.
6. Owner-only items go once into 0x4007/codex-remote-watchdog#58, never into repeated messages.
7. Report only what changed: fixed, still broken, needs owner decision.

## Status

Begin the final message with the first-line status contract from the orchestrator rules. Reporting open, unmerged, owner-only or still-broken items is a normal completed run: STATUS: complete. Unfinished fixes are not degraded. Use STATUS: degraded with a DEGRADED-REASON: workers|access|time line only when this routine itself could not do its job (workers unavailable after two tries, required access failed such as the local ntfy server, `gh` auth or an unwritable playbook, or it ran out of time before finishing triage).

## Accuracy and safe-repair rules

- Treat `Probe`, `Prospector backup alert test`, `Prospector failover dry-run channel test`, and `New ntfy topic` as synthetic/non-alert traffic unless a human explicitly asks to investigate them. Treat `Disk space: vps recovered` as a recovery, and compare the current disk sample, 24h/7d growth and free space before calling a new incident.
- `BACKUP_RECOVERED` is not proof of an accepted recovery point or restoreability; it can mean a retry merely reached the worker. Verify the accepted recovery point, verification and restore separately.
- `B2_RETENTION_BLOCKED` can be a mapper mislabel: the mapper labelled every `B2_RETENTION_` outcome blocked even when the controller recorded `B2_RETENTION_EXECUTE_COMPLETE`. Read the Pi controller and ledger directly before escalating.
- Enumerate actual generated units and exact job IDs; do not guess a unit name such as `backup-v2-source-job-...`.
- For Codex updater alerts, compare CLI version, running daemon version, Remote health, Pi watchdog state, and the retained helper response. `exitCode:0` or `ok:false` alone does not prove the cause; a daemon update can defer with `active-sessions-unknown`.
- A deploy must have acceptance checks and an automatic rollback. VPS install and Pi cutover are separate commands. Read back the real host after every publish. Do not remove watchdog or gateway release directories.
- Use only the selected UOS route and the selected model; do not use paid fallback inference or another provider.
- Keep secrets and decrypted prompt bodies out of reports and prompts. Never print tokens, auth JSON, or the cloudflared token.
