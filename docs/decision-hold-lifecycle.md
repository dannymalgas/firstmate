# Decision hold lifecycle mechanism

The normative policy is owned by `.agents/skills/decision-hold-lifecycle/SKILL.md` and is not restated here.
This document records the deterministic mechanism, structured surfaces, and privacy-safe regression evidence.

The same `hold` identity and lifecycle also carry a captain hands-on action - a worker declaring `needs-captain-action:` (owned by `bin/fm-classify-lib.sh`, see its header comment for the status-verb contract and `bin/fm-brief.sh`'s scaffold rule 7 for the standing per-task instruction) - through to a durable, teardown-surviving queue item, exactly like a captain decision.
It diverges from a decision only at close: `resolve` records a written decision, `attest` records a done-attestation instead.
The worker never runs `hold` itself: `bin/fm-brief.sh`'s scaffold rule 7 is signal-only, because a crewmate's brief forbids writes outside its own worktree apart from its report, its status file, and its own task-private `$FM_TASK_TMP` scratch directory - none of which is a durable backlog surface.
Firstmate owns the backlog and registers the hold on its own side of that boundary when it reads the crew's `needs-captain-action` event, exactly as it already acts on `needs-decision` - see `AGENTS.md` section 10.
That ownership split is what makes the item durable: the status file is deleted at teardown and a PR body scrolls away, so only the backlog item survives.
Registration alone is half the handoff: `complete` with the same key writes the `captain-held [key=...]` transfer line that retires the live status copy, so firstmate runs it right after `hold` rather than leaving the same Captain's Call item surfacing from both places.
Because the crew keeps working after signalling, its own `done:` cannot be the discharge, and the teardown guard below is what enforces that the handoff actually happened.

## Mechanism

`bin/fm-decision-hold.sh` is the only lifecycle command for an investigation or visual review's unresolved captain decisions, and for a worker's unresolved captain hands-on actions.
The command runs tasks-axi in the active `FM_HOME`, so the existing backlog remains the only durable work database and a secondmate-owned decision or action stays in the secondmate home.
It never reads report bodies, review artifacts, terminal output, or chat.

The `hold` subcommand maps an originating work id and stable decision/action key to `<origin-id>-decision-<decision-key>` - one identity scheme shared by both, since both are `kind captain` / `hold_kind captain` tasks-axi holds and `hold` is the same command for either.
It creates a kind `captain` backlog item when absent and invokes `tasks-axi hold <id> --reason <reason> --kind captain` on every retry.
It rejects an identity collision, a changed title, and attempts to reopen an already resolved identity.

Which close path a hold takes is recorded at `hold` time by `--close-with <resolve|attest>`, stamped into the hold body as `Close path: <path>`, and never inferred afterwards.
`--close-with` defaults to `resolve`, and a hold carrying no stamp is read as a decision, so the lower-bar attestation path can never close a captain decision - including one raised before the stamp existed.
`resolve` refuses an action hold and `attest` refuses a decision hold, both loudly, and re-running `hold` on an existing identity with the other close path is refused rather than silently converting it.
The decision invariant is therefore unchanged: a captain decision still closes only through `resolve`, with `--decision-file` and at least one `--routed-to`.

The `complete` subcommand unions the reviewed keys into `decision_keys=` and appends `decisions_reviewed=1` while originating task metadata is live.
A post-teardown visual review can complete against the surviving report and durable holds without recreating volatile task metadata.
It accepts `--none` as an explicit semantic inventory result, not as inferred absence.
It verifies every listed identity against tasks-axi before recording completion.
For an open keyed status decision, it appends a `captain-held [key=<key>]: ...` transfer event only after the matching backlog hold is durable.
`bin/fm-classify-lib.sh` recognizes that transfer as closing the live status copy without claiming that the captain has answered it.

A terminal `done:`/`failed:` line from a single-owner task retires a still-open `needs-decision` or `blocked` entry from the gate's view, because that worker was told to stop on it, so its later terminal line is proof the gate went stale.
It does not retire a `needs-captain-action`: rule 7 instructs that worker to keep working and finish while the captain has not yet acted, so a terminal line proves nothing about the captain.
A captain action is discharged by handoff instead, and that handoff belongs to whoever owns the backlog rather than to the worker.
So `complete` and `verify` treat a still-open captain action as already discharged: they never demand it in the reviewed inventory and never require a hold for it.
That is a boundary rather than leniency - both commands run for the crew, which the same policy forbids from registering an action item, so demanding one there would stall a scout at its own definition of done with no supported way through.
The discharge is scoped to captain actions alone: an open `needs-decision` is still demanded in the inventory and still requires a durable hold the crew registers itself, exactly as before this feature.
Naming an action key in `complete` stays the backlog owner's way to write the transfer line once its hold is durable, and one shared row filter splits the fold for the two readers so they cannot disagree about which rows are captain actions.

Scout teardown calls the script's read-only `verify` subcommand after checking for the report and before removing any source state.
Ship and scout teardown alike also call the read-only `unheld-actions` subcommand, which prints every still-open `needs-captain-action` key with no durable captain hold yet; `bin/fm-teardown.sh` refuses while it prints anything, since the step that follows deletes `state/<id>.status`.
It consults tasks-axi only when at least one action is open, so a teardown with no captain action costs a single status-file read.
On the normal path firstmate has already registered the hold when it read the wake, so the gate is silent; it exists for the ordering where it has not.
The `--force` path remains the explicit captain-approved discard escape hatch.

The `resolve` subcommand requires a decision file and at least one existing dependent task whose structured `blocked-by` edge points to the hold.
It records the decision digest and routed task identities as a retry identity in the hold body, clears each dependency edge through tasks-axi, and marks the hold Done only after those writes succeed.
An exact retry can finish a partial routing operation, while a changed decision or routed-task set is rejected.
A failed intermediate step leaves the hold open.

The `attest` subcommand is `resolve`'s sibling for a captain hands-on action: a one-line `--attestation` takes the place of a `--decision-file` (there is no decision text to hash and store), and `--routed-to` is optional rather than required, because a captain action frequently has no dependent task waiting on it - when routed tasks are given, `attest` clears their dependency edges exactly like `resolve`.
It records the attestation digest and routed task identities as the same shape of retry identity in the hold body, and marks the hold Done only after that write succeeds.
An exact retry can finish a partial routing operation, while a changed attestation or routed-task set is rejected.
A failed intermediate step leaves the hold open, same as `resolve`.
"Same as `resolve`" is structural rather than a copied convention: both commands are the one `close_captain_hold` implementation parameterized by close path, so identity construction, drift rejection, dependency-edge clearing, close ordering, and fail-safe-open behavior cannot drift between them.
Only the required inputs and the body labels differ, and the attestation carries no parenthesis restriction because it is written into the hold body - the same field `resolve` fills with arbitrary decision text - rather than into the `(hold: ...)` reason.
The 8192-byte bound on that text lives in the shared close implementation rather than in either command's input handling, so a decision and an attestation are bounded identically before reaching the shared `data/backlog.md`.
`verify_hold_durable` (used by `complete`/`verify`) accepts either a resolved decision body or an attested action body as durable closure, so the shared investigation/visual-review completion gate and scout teardown's `verify` call work unchanged for either.

## Structured read surfaces

`bin/fm-fleet-snapshot.sh` parses canonical tasks-axi `(hold: ...)` and `(hold-kind: captain)` metadata alongside existing backlog fields.
It resolves every repeated `blocked-by:` edge against structured Done records, keeps missing blockers unresolved, and classifies only an unblocked captain hold as actionable.
Its secondmate-home summary classifies an actionable captain hold as `captain_decision` and preserves blocked captain holds as queued work in the owning home.

`bin/fm-bearings-snapshot.sh` projects actionable captain holds into `decisions_open` and leaves blocked captain holds in ordinary queued gates.
It excludes completed kind `captain` records from Recently Landed.
The projection remains read-only and does not inspect historical prose.

## Verification record

Verification date: 2026-07-14.
Additional quoted `blocked_by` regression verification date: 2026-07-17.
Plural blocker-readiness and mixed-home projection verification date: 2026-07-22.
Captain hands-on action (`needs-captain-action:`/`attest`) addition verification date: 2026-08-08.

The focused end-to-end regression uses only synthetic `sample` identities and decision text.
It begins with a completed investigation and visual review whose genuine unresolved choice exists only in the report.
The initial Bearings snapshot correctly has no open decision, and the new teardown gate refuses to erase the source.
A later regression covers tasks-axi's quoted multi-entry `blocked_by` output so `resolve` matches the first, middle, and last ids and rejects a genuinely absent id.

The final verification commands and their exact summarized outputs follow.

```text
$ bash tests/fm-decision-hold-lifecycle.test.sh
ok - report-only unresolved decision is reproduced and completion refuses before loss
ok - non-forced scout teardown always requires durable inventory verification
ok - captain holds are idempotent, distinct, teardown-safe, Bearings-visible, and durably routed before close
ok - completion and verification validate origins before constructing paths
ok - ended visual review follows the same decision-hold completion owner
ok - resolved findings and decision-like prose do not create false holds
ok - terminal single-owner stale status decisions do not block empty inventory
ok - main-home and secondmate-home captain holds remain correctly routed
ok - resolve matches first/middle/last in quoted blocked_by and rejects a genuinely absent id

$ bash tests/fm-fleet-snapshot-view.test.sh
ok - backlog normalization preserves strict roles and resolves every blocker compatibly
ok - durable captain-held transfer closes the duplicate live status decision
ok - snapshot parses tasks-axi rows and respects operational overrides

$ bash tests/fm-bearings-snapshot.test.sh
ok - a completed scout with decision-like report prose is a pointer, not pending
ok - action-free items (working/done/queued/landed) do not leak into Captain's Call
ok - mixed secondmate roles, partial state, and captain readiness project independently
ok - main and secondmate captain actionability use the same blocker readiness

$ bash tests/fm-brief.test.sh
ok - fm-brief.sh: investigation and visual-review completions load the shared decision policy

$ bash tests/fm-teardown.test.sh
all teardown safety cases passed

$ bin/fm-lint.sh
fm-lint.sh: ShellCheck 0.11.0 (pinned 0.11.0)

$ git diff --check
(no output)

$ for test_script in tests/*.test.sh; do bash "$test_script"; done
ALL 71 TEST SCRIPTS PASSED
```

### Captain hands-on action addition (2026-08-08)

Scoped regression covering the `needs-captain-action`/`attest` addition: the new colocated test, every test file that exercises `bin/fm-classify-lib.sh`'s decision fold, `bin/fm-decision-hold.sh`, `bin/fm-brief.sh`'s scaffold, or `bin/fm-fleet-snapshot.sh`'s hint projection, plus lint and whitespace checks.
Two unrelated pre-existing failures were confirmed present on the unmodified base (a herdr-adapter-preflight case in `fm-teardown.test.sh` and an SSHHIP-child case in `fm-bearings-snapshot.test.sh`, both environment-dependent on tooling not installed on the verifying machine) and are excluded below as out of this change's scope.

```text
$ bash tests/fm-classify-lib-captain-action.test.sh
ok - needs-captain-action [key=...] opens a keyed entry that surfaces in OPEN DECISIONS
ok - an explicit resolved [key=X] closes a needs-captain-action the same way it closes a decision
ok - a captain-held transfer closes a needs-captain-action's live status copy, same as a decision
ok - needs-decision and needs-captain-action under different keys open and close independently
ok - status_is_captain_relevant and status_is_terminal_verb recognize needs-captain-action
ok - needs-decision still opens and closes exactly as before
ok - blocked still opens and closes exactly as before
ok - paused: remains excluded from captain-relevant, unchanged by the needs-captain-action addition

$ bash tests/fm-decision-hold-lifecycle.test.sh
ok - report-only unresolved decision is reproduced and completion refuses before loss
ok - non-forced scout teardown always requires durable inventory verification
ok - captain holds are idempotent, distinct, teardown-safe, Bearings-visible, and durably routed before close
ok - completion and verification validate origins before constructing paths
ok - ended visual review follows the same decision-hold completion owner
ok - resolved findings and decision-like prose do not create false holds
ok - terminal single-owner stale status decisions do not block empty inventory
ok - main-home and secondmate-home captain holds remain correctly routed
ok - resolve matches first/middle/last in quoted blocked_by and rejects a genuinely absent id
ok - a needs-captain-action queue item survives fm-teardown.sh of its originating task
ok - attest closes a captain-action hold with no routed work, and retries are idempotent but drift-rejecting
ok - attest fails safely on a partial dependency-edge failure and recovers cleanly on retry

$ bash tests/fm-fleet-snapshot-view.test.sh
ok - needs-captain-action flows into hints.open_decisions with no new snapshot field
(plus all pre-existing rows unchanged)

$ bash tests/fm-brief.test.sh
ok - fm-brief.sh: ship and scout scaffolds carry the standing needs-captain-action rule, per-mode pointer included
ok - fm-brief.sh: custom pause verb renders in every scaffold
(plus all pre-existing rows unchanged)

$ bash tests/fm-watch-triage.test.sh
(full pass in isolated reruns both with and without this change; one intermittent failure on the same real-tmux-poll timing case reproduced identically before and after, so it is a pre-existing flake, not a regression)

$ bin/fm-lint.sh
fm-lint.sh: ShellCheck 0.11.0 (pinned 0.11.0)

$ git diff --check
(no output)
```

#### Review-round follow-up (2026-08-08)

The close paths were consolidated into one `close_captain_hold` implementation with a recorded `Close path:` discriminator, and `needs-captain-action` was propagated to `bin/fm-crew-state.sh`'s verb map and staleness reconciliation and to `bin/fm-fleet-snapshot.sh`'s home-summary state classifier and parent-evidence reconciliation.
The durable-hold trigger sits on firstmate's side of the worktree boundary (`AGENTS.md` section 10) rather than in `bin/fm-brief.sh`'s rule 7, which stays signal-only.
Rerun of the tests covering those files:

```text
$ bash tests/fm-decision-hold-lifecycle.test.sh
(all pre-existing rows unchanged, plus)
ok - attest cannot close a captain decision hold, and a recorded close path cannot be flipped

$ bash tests/fm-crew-state.test.sh
(all pre-existing rows unchanged, plus)
ok - no run + idle pane on needs-captain-action reports parked, not unknown
all fm-crew-state tests passed

$ bash tests/fm-fleet-snapshot-view.test.sh
(all pre-existing rows unchanged, plus)
ok - a live needs-captain-action sets the secondmate home summary to captain_decision

$ bash tests/fm-brief.test.sh
$ bash tests/fm-classify-lib-captain-action.test.sh
(all rows pass)

$ shellcheck -x bin/fm-decision-hold.sh bin/fm-brief.sh bin/fm-crew-state.sh bin/fm-fleet-snapshot.sh
(no output)

$ git diff --check
(no output)
```

#### Handoff-enforcement follow-up (2026-08-08)

The handoff a captain action is discharged by is now enforced rather than described.
The status fold's terminal-line retirement was narrowed to the verbs that stop their worker, the read-only `unheld-actions` guard was added and wired into ordinary ship and scout teardown, `complete` was written into firstmate's stated procedure, the close-text byte cap moved into the shared close implementation, and `needs-captain-action` was removed from `bin/fm-crew-state.sh`'s supersede-by-active-run reconciliation.

```text
$ bash tests/fm-decision-hold-lifecycle.test.sh
(all pre-existing rows unchanged, plus)
ok - an unhanded needs-captain-action refuses teardown until firstmate registers and transfers it
ok - resolve and attest share one byte cap on the text they write into the backlog

$ bash tests/fm-crew-state.test.sh
(all pre-existing rows unchanged, plus)
ok - an active run does not supersede a needs-captain-action log line
all fm-crew-state tests passed

$ bash tests/fm-brief.test.sh
$ bash tests/fm-classify-lib-captain-action.test.sh
$ bash tests/fm-fleet-snapshot-view.test.sh
(all rows pass)

$ bash tests/fm-teardown.test.sh
(one failure: the same environment-dependent herdr-adapter-preflight case, reproduced identically with these changes stashed)

$ bin/fm-lint.sh
fm-lint.sh: ShellCheck 0.11.0 (pinned 0.11.0)

$ git diff --check
(no output)
```

#### Crew-gate discharge follow-up (2026-08-08)

The first cut of the handoff enforcement made `complete`/`verify` demand a durable hold for an open captain action, which deadlocked the crew those gates run for: a scout must pass the completion gate before appending `done:`, and the same policy forbids it from registering the item.
One shared `handoff_rows keep|drop` filter now splits the folded open set, so `complete`/`verify` see a captain action as already discharged while `unheld-actions` still reports it to teardown, and the two readers cannot drift on which rows are captain actions.
Verified by negative control: removing the `drop` filter from the two call sites reproduces the deadlock as `not ok - a signalled captain action blocked the crew's own completion gate`.

```text
$ bash tests/fm-decision-hold-lifecycle.test.sh
(all pre-existing rows unchanged, plus)
ok - the crew completion gate discharges a signalled captain action but still demands a decision

$ bash tests/fm-brief.test.sh
(all rows pass)

$ shellcheck -x bin/fm-decision-hold.sh
(no output)

$ git diff --check
(no output)
```
