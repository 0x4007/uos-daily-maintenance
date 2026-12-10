# Sentinel Actions maintenance playbook

Living playbook for the daily review of `ubiquity-sentinel/sentinel` GitHub Actions runs. The routine reads this first, updates it every run, and records cause, fix and prevention here.

## Cheap analysis recipe

Use one run list and only failed logs; do not download all supervisor logs.

```sh
REPO=ubiquity-sentinel/sentinel
SINCE=$(date -u -d '24 hours ago' +%FT%TZ)
gh run list -R "$REPO" --created ">=$SINCE" --limit 500 \
  --json databaseId,workflowName,event,conclusion,createdAt,updatedAt,headSha \
  | jq -r 'group_by(.workflowName)[] | [.[0].workflowName,
      (map(select(.conclusion=="failure"))|length), length] | @tsv'

# For each failed run:
gh run view <id> -R "$REPO" --json jobs \
  -q '.jobs[] | select(.conclusion=="failure") | [.name,.databaseId] | @tsv'
gh run view <id> -R "$REPO" --log-failed | grep -aE '##\[error\]|blocked \(|refused|Error:' | tail -80

# For green runs, read only the finalize job summary:
gh run view <id> -R "$REPO" --json jobs -q '.jobs[] | select(.name=="finalize") | .databaseId'
gh run view --job <job-id> -R "$REPO" --log | grep -a 'hosted_runtime_run_summary'

# Issues and labels:
gh issue list -R "$REPO" --state open --limit 300 --json number,title,labels,createdAt
gh label list -R "$REPO" --limit 100
```

Measured log sizes on 2026-12-07: agent-jobs failed logs 194 KB / 1,164 lines and 364 KB / 1,454 lines; finalize-only log 39 KB / 326 lines; a 49-minute supervisor full log 2.7 MB / 12,408 lines. A daily pass over 8 failed logs plus 2 finalize logs is about 2-3 MB, a few seconds, and no model calls.

## Known signatures

| Date | Signature | Root cause | Fix | Prevention | State |
| --- | --- | --- | --- | --- | --- |
| 2026-12-07 | Manual agent-jobs lane accepts `pr:true` jobs that own `.github/**`, then blocks every publication: 33 publish blocks in 7 runs and 8 red `sentinel-agent-jobs` runs between 13:30 and 15:34 UTC. | `ops/agent-jobs-publish.ts:446` passes `trust: () => Promise.resolve("unavailable")`; `src/github/push-content-guard.ts:62-73` refuses CI-executable paths for untrusted provenance; `src/repair/workflow-trust.ts:81-84` treats all `.github/**` as CI-executable. The caller's plan requests `pr:true` for jobs that can never satisfy the manual lane. | Not fixed. Candidate direction: reject or downgrade such plans to bundle-only (`pr:false`), or add an explicit trusted provenance path for owner-approved manual batches. | Add a plan-time rejection test so a `.github/**` owner with `pr:true` cannot consume cell/review budget. | open |
| 2026-12-07 | Green supervisor and backup runs hide degraded outcomes: run 47867734829 is green with `"outcome":"degraded"`, `"admittedWorkCount":0`, 9 stalled records and 2 unavailable repositories; run 47877014029 is green with a failed deploy check and an unreadable target; backup run 47896944872 is green while selecting 0 CI legs. | `src/host/run-summary.ts:11-17` makes the hosted runtime summary advisory only; finalize exits 0 even when records are wedged or targets are unreadable. | Not fixed. | Daily review reads the finalize `hosted_runtime_run_summary`, not only `conclusion`; record degraded examples here. | open |
| 2026-12-07 | GitHub cron suppression: `sentinel-scheduler` has `*/5` but ran 3 times in 24h (gaps about 5-11h); daily gateway workflow scheduled 00:37 was created 08:53:51Z, 8h 17m late. `docs/DECISIONS.md:6903` records 4-9h gaps. | GitHub Actions cron suppression; the supervisor chain hides it through `workflow_run` and the five-minute dispatcher, but that chain is a single point of failure. | Not fixed. | Daily review records scheduler and daily-workflow gaps; do not add another scheduled mechanism. | open |
| 2026-12-07 | Unlabelled `Sentinel self-observation` issues: 7 open (`#218`, `#234`, `#239`, `#266`, `#435`, `#464`, `#468`), oldest 2026-10-26; no `failure` label exists in the repository. | Self-observation issues are created without a label, so a label-based failure query sees nothing. | Not fixed. | Daily review lists all open issues and filters titles/markers, never only `--label failure`. | open |
| 2026-12-07 | One plan admission failure: `agent job target is unavailable or not public` at `ops/agent-jobs-admission.ts:95` (run 47844724292). | Caller named a missing or private repository in the public lane; not a Sentinel execution defect. | None needed; caller/config error. | Record as caller error, not an outage. | open |
| 2026-12-07 | ai.ubq.fi target policy is stale after the C++ migration: `src/host/target-policy.ts:211-230` still runs `sh scripts/verify.sh` and `deno run ... scripts/replay.ts`, removed from `ubiquity/ai.ubq.fi` on 2026-11-18. | Stale replay/repair commands after the TypeScript gateway removal. | Not fixed. | Daily review treats ai.ubq.fi replay as unavailable until the consumer is restored. | open |

## Repository policy summary

Line numbers are `origin/development` `docs/DECISIONS.md` as of 2026-12-07.

- Protected prefixes on Sentinel's own repository are published and CI-gated but "only the owner merges it" (`docs/DECISIONS.md:5854-5874`): owner-landing `owner_merge` wait, one progress comment, human merge completes the record. `.github/` is protected.
- A candidate changing any `.github/` path is pushed only when its issue was opened by the Sentinel App or an author GitHub reports as `OWNER`, `MEMBER` or `COLLABORATOR`; otherwise it parks with "candidate touches a protected path: workflow change from an untrusted issue author; owner action required" (`5883-5902`).
- The App's `workflows` permission is unknown until a push is refused; a refusal parks with "app lacks workflows permission; owner action required" (`5903-5911`). Do not guess; report the refusal.
- A head that changes a CI-executable path is green only with at least one job its own CI ran to `success` on the exact head; a skipped or neutral job does not count (`5912-5919`).
- On non-Sentinel targets the 2026-11-17 "full access" directive publishes protected candidates as ordinary PRs, merged through current-head CI not red, a completed native review with no unresolved P0, task acceptance, custody and accounting (`5817-5839`).
- `development` has no branch protection and no ruleset on that ref (the only ruleset targets `refs/heads/sentinel-state/release`), but a non-owner agent still publishes through the PR lane and cannot merge a protected `.github/` change.
- Gates: `deno fmt --check`, `deno task lint`, `deno task check`, `deno task size:check`; smallest named test for the change with a 300-second bound; `sentinel-ci` (`quality`, five test shards, `test-local`) on the exact head. Workflow-only changes still run all shards. Do not default to a whole-repository test sweep.
- File-size ceilings: 1,000 source and 1,500 test lines; `deno task size:check` applies to every tracked and new nonignored code file (`AGENTS.md:113-119`).
- `docs/build-status.md` is the authoritative ledger and only the current primary integration owner may edit it (`AGENTS.md:201-206`).

## Tracking issue

Protected-path PRs are listed once in a single tracking issue on `ubiquity-sentinel/sentinel`; reuse it across days and record its number here.

- Tracking issue: not created yet.

## Run log

No runs recorded yet.
