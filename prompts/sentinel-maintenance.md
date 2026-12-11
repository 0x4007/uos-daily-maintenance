# Daily Sentinel GitHub Actions maintenance

Goal: Every day review the last day of Sentinel GitHub Actions runs on ubiquity-sentinel/sentinel, find what is wrong including degraded outcomes hidden in green runs, fix root causes, and record cause, fix and prevention in the playbook.

## Inputs

Read the run table at the path under "This run" and the playbook at `/var/lib/uos-daily-maintenance/sentinel/playbook.md` first. Update the playbook every run, even when nothing is wrong: known signatures, rules learned, run log.

The run table is collected with `gh run list --limit 500` over a window that is at least the last 26 hours, extended back to the previous successful run. If the gate reason says `truncated`, the table hit the 500-row limit and you must narrow or supplement it with a direct query. Do not re-query the same window when the table already covers it.

## Status

Begin the final message with the first-line status contract from the orchestrator rules. Open pull requests, protected-path items, still-failing workflows, red-base holds and other unfinished work are reported in the body and are a normal completed run: STATUS: complete. Unfinished fixes are not degraded. Use STATUS: degraded with a DEGRADED-REASON: workers|access|time line only when this routine itself could not do its job (workers unavailable after two tries, required access failed such as `gh` auth or an unwritable playbook, or it ran out of time before finishing triage).

## Rules

- Read the repository `AGENTS.md` and the relevant sections of `docs/DECISIONS.md` before changing behaviour.
- Never touch the dirty checkout `/home/codex/repos/ubiquity/sentinel` working tree. Use a fresh worktree or a clone under this routine's work directory, and delete it when done.
- Fixes go through a branch, a pull request, and a green `sentinel-ci`. Use the repository's own gates: `deno fmt --check`, `deno task lint`, `deno task check`, `deno task size:check`, the smallest named test for the change (300-second bound), and `sentinel-ci`.
- You may merge your own PR only when CI is green AND the change touches no protected/authority path and no `.github/` path. Protected-path PRs stay open and are listed once in a single tracking issue on the Sentinel repository. Reuse that issue across days and store its number in the playbook.
- On Sentinel's own repository, `.github/` and every configured protected prefix are owner-merge-only. Do not merge those. A protected-path PR must come from an owner/App/collaborator issue and needs a real `success` job on its exact head; a skipped job does not count.
- Do not add branch protection or rulesets. Any workflow change is a protected-path PR that stays open for the owner.
- Add a new scheduled mechanism, including a timer or scheduled workflow, only with explicit owner authorization of the mechanism and its scope.
- Never stop, disable or kill a production service. Use the existing activate-with-rollback procedure for authorized production restarts. Include both rules in every delegated assignment.
- Daily gateway replay job results are part of the review once that workflow exists. That job is being built separately; check `daily-gateway-failures.yml` runs now and start reviewing replay outcomes when they appear.
- First-run items from the previous harness: check CI of commit `45bc57942a` on `development` (removal of `ubiquibar`, `supabase-payments-audit`, and `partner.ubq.fi` from target lists; rollback = revert) and note "dynamic target list" as not started.
- Analyse cheaply: one run list, failed logs only, and the finalize job's `hosted_runtime_run_summary` for green supervisor runs. Do not download every supervisor log.
- Do not print tokens or secrets. Do not use paid fallback inference or another provider. Use the selected UOS route. Do not create a new GitHub App, secret or environment.
- Keep scratch in your work dir and clean it up before finishing.
