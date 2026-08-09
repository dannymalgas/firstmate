# Fleet status board — build-ready spec

Assembled from the wayfinder map [dannymalgas/firstmate#1](https://github.com/dannymalgas/firstmate/issues/1) and its fourteen resolved decision tickets. Each section links the ticket that holds the reasoning; **the ticket is authoritative, this document is the assembly**.

Origin: [`00-initial-prompt.md`](00-initial-prompt.md).

**Status: built.**
[`bin/fm-board.sh`](../../bin/fm-board.sh) starts it and [`bin/fm-board.mjs`](../../bin/fm-board.mjs) is the one process; both headers own the mechanics (flags, ports, bind address, secret file), [`../scripts.md`](../scripts.md) lists them in the toolbelt, and `tests/fm-board.test.sh` pins the behavior.
This document stays the design and the tickets' reasoning; where the build had to depart from an assumption written here, the affected section says so rather than leaving the assumption to read as shipped.

---

## 1. What this is

A visual surface, run beside a firstmate home and reached from the captain's phone over a private tunnel, that answers five questions at a glance:

1. Which project is being worked
2. What the work is
3. What stage it has reached
4. Whether the captain is personally blocking it — and what exactly to do about it
5. What completing each project unlocks for the captain in the real world

The captain can **answer from the board** — pick an option, write their own reply, or mark a hands-on job done. Nothing more.

**It is a reader, not new plumbing.** `bin/fm-fleet-snapshot.sh --json` (schema `fm-fleet-snapshot.v1`) carries everything above once the two prerequisites in §2 are recorded *and the snapshot exposes them*, which for the project registry took one additive snapshot field the board's own build added (§2.2). `bin/fm-fleet-view.sh` proves a ~90-line `jq` filter renders it completely. **Nothing here re-parses raw state files.**

**Build, don't adopt** ([#2](https://github.com/dannymalgas/firstmate/issues/2)). No supported runtime ships a fleet board; every purpose-built agent dashboard insists on owning agent lifecycle; every generic kanban insists on owning a write-side card model. Claude Code's Agent View is the closest and is scoped to its own sessions with no external-feed door.

---

## 2. Prerequisites - two things firstmate must record before the board

Both ship **before** the board. Neither is board scope. Both have shipped.

### 2.1 Captain-only manual actions ([#4](https://github.com/dannymalgas/firstmate/issues/4), [#12](https://github.com/dannymalgas/firstmate/issues/12)) - shipped

The secrets and provider-console clicks that are the captain's stated pain, as distinct from a captain **decision**, where a choice is being made. What existed before was an unenforced habit ("CAPTAIN ACTION LIST") reinvented in five separate briefs, invisible to the snapshot, and in one real case written into a project repo the board would never open.

- **The status verb** `needs-captain-action [key=<slug>]: <what to provide/click, and where the steps live>` — its membership in `FM_CLASSIFY_CAPTAIN_RE_DEFAULT` and its place in the opens/closes fold are owned by the header of [`bin/fm-classify-lib.sh`](../../bin/fm-classify-lib.sh) and pinned by `tests/fm-classify-lib-captain-action.test.sh`. It flows into `hints.open_decisions` with no new snapshot field.
- **The persistent captain-gated queue item and its done-attestation** — the same `hold` identity raised with `--close-with attest` and closed by `attest` rather than `resolve`, plus the `unheld-actions` guard that makes `bin/fm-teardown.sh` refuse while a signalled action has no hold, since that cleanup deletes `state/<id>.status` — are owned by the header of [`bin/fm-decision-hold.sh`](../../bin/fm-decision-hold.sh). [`decision-hold-lifecycle.md`](../decision-hold-lifecycle.md) records the mechanism and its regression evidence, and the [`decision-hold-lifecycle` skill](../../.agents/skills/decision-hold-lifecycle/SKILL.md) owns the policy.
- **Who records it** — the crew only signals the verb; firstmate creates the durable item on its own side of the worktree boundary. `AGENTS.md` §10 owns that split.
- **The standing rule** requiring the full ordered steps under a fixed `## Captain action` heading in the task's own report, PR body, or final commit message body is rule 7 of the scaffold [`bin/fm-brief.sh`](../../bin/fm-brief.sh) writes, pinned by `tests/fm-brief.test.sh`. **Project-side runbooks stay allowed** (the captain's standing preference, `data/captain.md` "Working style"); what is ruled out is steps existing *only* in a project repo with nothing in firstmate pointing at them, so **a resolvable pointer is mandatory** wherever the steps live.

The board renders the resulting item as a hands-on job (§5.3), closes it through §6.3, and adds nothing to that contract.

### 2.2 The project intent line ([#11](https://github.com/dannymalgas/firstmate/issues/11)) - shipped

One line per project saying what finishing it gets the captain - *"once done I can present the drill game"*. Distinct from the existing registry **description**, which says what the project *is*.

- **Registry format** - the indented line under the project's entry in `data/projects.md`, and what it costs the parser - is owned by the header of [`bin/fm-project-mode.sh`](../../bin/fm-project-mode.sh) and pinned by `tests/fm-project-mode.test.sh`.
- **Upkeep** - firstmate proposing a revision when a project's work changes character, and the file staying hand-editable - is owned by the [`project-management` skill](../../.agents/skills/project-management/SKILL.md).
- **Never in the project's own repo** - `AGENTS.md` §6 keeps captain-private strategy out of project memory.

The board reads the line as the project row's intent (§5.1) and adds nothing to that format.

**What #11 did not cover.** Shipping it taught `bin/fm-project-mode.sh` and the `project-management` skill the registry format, but the snapshot the board reads never opened `data/projects.md` at all, so the project row's own entity (name, intent, present even when dormant) had no source.
The board's build closed that with an additive `project_registry` field in `bin/fm-fleet-snapshot.sh`, whose header owns the field shape, the absent-registry representation, and why the schema id did not bump.
The parse itself moved into the one shared grammar in [`bin/fm-project-registry-lib.sh`](../../bin/fm-project-registry-lib.sh), which `bin/fm-project-mode.sh`'s single-project lookup now delegates to as well, so a lookup and a whole-registry dump cannot drift into two dialects.

---

## 3. Scope

**In scope**

- Everything in §1, on one home (see §4).
- Answering from the board: pick an option, free text, mark a hands-on job done.

**Out of scope** — ruled out, does not return unless the destination is redrawn

- **Approving merges and steering workers from the board.** A mis-tap that answers a question is cheap and correctable; a mis-tap on a phone that lands code on main is not, and firstmate's rules require the captain's explicit word for a merge every time. A merge appears in *Needs you* as a **link to open**, never a button.
- **Multi-primary discovery** — a board that hunts for every firstmate home on the machine ([#5](https://github.com/dannymalgas/firstmate/issues/5)).
- **Hosting and deployment.** Localhost-first; §8 records constraints only.

---

## 4. Coverage ([#5](https://github.com/dannymalgas/firstmate/issues/5))

One board covers **the home it was launched beside, plus that home's registered second mates**. Nothing else.

This is exactly what the snapshot already returns — `secondmate_current` and `secondmate_landed` are folded in under per-home timeouts and byte bounds — so the board inherits cross-home coverage without inventing discovery, a permission model, or a merge step.

Today: one board, one home. No second mates are registered.

---

## 5. The board

Shape **C** of the prototype: <https://claude.ai/code/artifact/1975c4f0-3043-4112-a40f-9342f19d3fcd> ([#6](https://github.com/dannymalgas/firstmate/issues/6))

Reading order on screen, top to bottom:

```
  Needs you            ← opened up, everything needed to act
  Project rows         ← one per project, always present
  What changed         ← compact strip
```

### 5.1 Entities ([#7](https://github.com/dannymalgas/firstmate/issues/7))

**An attention item** — one thing waiting on the captain, rendered open: what it is, which project, where the action happens, and its steps / options / link. Attention items are **pooled across all projects**, because "what needs me" is one question, not one per project. Nothing is behind a click — a second click on a phone is where this fails.

**A project row** — one line per registered project, always present: name, intent line, one-line summary of what is running, and a count if several things are moving. **A project row must read usefully with nothing running in it.** A parked project shows *Nothing running* and is dimmed, never hidden.

### 5.2 The six words

| On screen | Means |
|---|---|
| **Needs you** | The captain is the blocker. Three kinds — §5.3. |
| **Building** | A worker is actively writing the change. |
| **Checking** | The change is written and being validated. |
| **Waiting on something else** | A bounded outside wait that clears itself. **Not** stuck. |
| **Stopped** | Something broke. Firstmate is on it; the captain would want to know. |
| **Landed** | Merged and done. |

Plus **Nothing running** on a project row with no live work.

None of these are firstmate's internal names. The board is a captain-facing surface and obeys `AGENTS.md` §9 — no worker, worktree, cleanup, wake, harness, pipeline-step or validation-state vocabulary reaches the screen.

### 5.3 Three kinds of "Needs you"

1. **A question** — options to tap, plus a free-text field. Answered on the board.
   *As built:* no captain decision carries structured options anywhere in the schema, so every question offers the free-text path only (§10).
2. **A hands-on job** — the ordered steps, and a single *"I've done this"*. Answered on the board.
3. **Green and waiting for approval to merge** — shown with **the PR link, not a button**. Per-project: a project carrying standing merge authority rarely produces one; a project without it will.
   *As built:* nothing in the schema says whether a PR's checks passed, so the card cannot claim green; it presents the PR as waiting for the captain's approval, says plainly that the checks live on the PR itself, and lets the link answer the question (§10).

### 5.4 Ordering and the empty state

**Longest-waiting first** within *Needs you* — the item blocking longest is the one quietly costing the most. Waiting time is shown on every item so the ordering is legible.

*As built:* no per-decision timestamp exists in the schema, so both the order and the shown waiting time come from the day-granularity `since` date on the item's underlying backlog record, the coarsest honest signal available; an item with no resolvable date sorts last and shows no age rather than being fabricated to the front (§10).

When nothing needs the captain, the section says **"Nothing needs you"** plainly and the project rows follow. It is not collapsed: absence would be indistinguishable from a broken board, and this is the state the captain should see most of the time. It is the most valuable thing the board can say. See §7 for when it is *not* allowed to appear.

### 5.5 What changed ([#14](https://github.com/dannymalgas/firstmate/issues/14))

A compact strip **below** the project rows, built only from records that survive cleanup:

- **What landed** — backlog Done entries, with merge date and PR link.
- **Which captain items closed** — captain holds that reached Done: a decision carrying the text `fm-decision-hold.sh resolve` writes into the hold body, or a hands-on action carrying the attestation `attest` writes into that same field.

A handful of lines. If it wants more room, it has become a timeline — which was rejected, because work-started events and failures live in `state/<id>.status`, which teardown deletes, so showing them would need a *third* prerequisite change.

Retention is whatever the backlog's Done policy already keeps. The board introduces no retention of its own and keeps no second record.

---

## 6. How it runs ([#8](https://github.com/dannymalgas/firstmate/issues/8))

### 6.1 Stack

**One node script using only the standard library.** It watches the files, re-runs the snapshot, and serves the page — one process.

Node is **already** a required firstmate tool (`docs/configuration.md:289`). What is declined is **npm packages**: no `package.json`, no lockfile, no `npm install`. This is the hard-to-reverse call and it goes the conservative way.

Preferred over `python3 -m http.server` because python3 is only optionally present, and a bash-loop-plus-server split means two processes to keep alive.

### 6.2 Refresh ([#3](https://github.com/dannymalgas/firstmate/issues/3))

**Watch, debounce, re-run; with a fallback poll.**

1. Watch mtimes under `state/*.meta`, `state/*.status`, `state/*.busy-state`, `state/.wake-queue`, plus `data/backlog.md`. Pure `stat`; sub-second polling is fine.
2. On a hit, re-run the full canonical `bin/fm-fleet-snapshot.sh --json`. **Debounce bursts (~1–2s)** so a flurry of appends doesn't chain full snapshots.
3. **Fallback re-run every ~15s**, anchored to the watcher's own `FM_POLL` default — catching what a file watch cannot see: dead endpoints (which leave no on-disk trace), cross-home drift, missed events.

Measured floor: **~1.26–1.3s** on a quiet home (3 tasks, 0 second mates). A third is per-task `fm-crew-state.sh`; most of the rest is fork overhead across ~80 `jq` invocation sites.

*As built:* re-measured on the live captain home once the board existed, one refresh costs **~9.2–10.4s** across five runs, with five live ship tasks under no-mistakes validation and still no second mates.
The per-task cost this ticket flagged as its biggest unmeasured unknown is therefore real and scales with live tasks, not with homes.
The debounce, the fallback poll, and "slow is not broken" (§7) already absorb it, and the board does not tighten the loop or take a cheaper dishonest read to compensate.

**There is no cheaper honest read.** `fm-bearings-snapshot.sh` shells out to the full snapshot first and measures *more*. `FM_SNAPSHOT_SECONDMATES=0` **lifts** the cap rather than skipping the fan-out. **Do not tight-poll** and **do not build a bespoke reader** outside the canonical contract.

Repeated calls are verified safe: no lock acquisition, no writes under `state/`/`data/`, no temp files in the home, no contention with the watcher.

`state/<id>.busy-state` — one atomically-replaced line per turn-lifecycle transition — is a more direct change signal than the append-only status log and belongs in the watch set.

### 6.3 The answer path ([#9](https://github.com/dannymalgas/firstmate/issues/9))

Three actions. Each shells out to an existing guarded command; the board never reimplements what they enforce.

| Action | Command |
|---|---|
| Answer a question | `FM_HOME=<home> bin/fm-send.sh <task-id> --resolve-key <key> "<answer>"` |
| Resolve a queued captain decision | `bin/fm-decision-hold.sh resolve <origin-id> <key> --decision-file <path> --routed-to <task-id>…` |
| Mark a hands-on job done | `bin/fm-decision-hold.sh attest <origin-id> <key> --attestation "<what the captain did>"` |

- `--resolve-key` is what closes the open decision record. Without it the decision stays open and keeps resurfacing.
- `FM_HOME` must be explicit — `fm-send` refuses to resolve a target without it, so an answer cannot land in the wrong home.
- **`fm-send` sends one line.** Newlines in a typed answer must be collapsed; a genuinely long answer belongs in a file the message points at.

**A typed answer gets a confirm step; a tapped option does not.** The captain is typing on a phone with autocorrect, the text goes to a worker that will act on it, and the board cannot take it back — steering is not a board action.

### 6.4 Failure must be honest

Both write paths already fail in a way the board can trust:

- `fm-send` **exits non-zero when a swallowed Enter is positively confirmed**, precisely so a caller knows the instruction did not land.
- `fm-decision-hold.sh resolve` and `attest` are one close implementation and leave the hold **open** if either fails before the final step.

The board reports the command's actual result: *sending…* until it returns, then success, or a plain statement that the answer did not land and why — **with the captain's typed text still on screen**. An optimistic "sent" that drops an answer is worse than no board.

### 6.5 Lifecycle

Started on demand by its own command, in the style of firstmate's other scripts. It **keeps running independently of any firstmate session** — it only reads files. Session start says nothing about it; there is no new tool to verify, and routine confirmations stay silent.

*Departure:* only reading files is not what makes it outlive the terminal it was started from — that took explicit handling in [`bin/fm-board.mjs`](../../bin/fm-board.mjs), whose header owns the mechanism.

### 6.6 Login

The start command prints a URL carrying a **secret**. Opened once on the phone, remembered thereafter. Nothing gets in without it — **reading or answering**.

Reading is covered too because the page renders private project names, branches, PR URLs and decision prose, and because the board must not depend on properties of a tunnel that has not been chosen yet.

---

## 7. When the board might be wrong ([#13](https://github.com/dannymalgas/firstmate/issues/13))

**"Nothing needs you" renders only when all of these hold:**

1. The most recent snapshot returned successfully.
2. That read is within the fallback poll interval (~15s).
3. No task's current state is `unknown`.
4. No registered home was unreadable.

Otherwise the section states plainly what is not known — *"Couldn't reach the fleet 4 minutes ago — showing the last good read"* — and the rest of the board renders beneath it. **Only the reassurance is withheld**, because that line's entire value is not having to think about it.

This is one rule reaching every path that can leave the board unable to confirm its data is current, including the page losing its own connection to the board's server, which is not a snapshot failure but is just as much a reason not to promise the captain that nothing needs them.

**Partial pictures are shown and labelled.** The snapshot distinguishes *unreadable* from *partial* and keeps trustworthy surfaces when only one part fails; the board honours that rather than discarding a whole picture.

**`unknown` gets its own treatment** — it does not fold into any of the six words. "Building" and "Stopped" are claims; `unknown` is the absence of one. It reads as *can't tell right now*. This is not exotic: `endpoint.exists` is a live probe and a crashed pane leaves no on-disk trace.

**Slow is not broken.** A refresh in progress reads as such, with the previous good read on screen while it completes.

---

## 8. Constraints for later phone reach ([#10](https://github.com/dannymalgas/firstmate/issues/10))

The eventual route is a **private tunnel to the captain's own machine** — the only route that preserves the board reading local files directly. Hosting would break it and would put private fleet detail on a third-party server.

No hosting, auth or tunnel work happens in this effort. The localhost build must carry:

1. **Phone width is a day-one layout target**, not a later media query. Retrofitting a dense desktop board to a phone is a redesign, not an adjustment.
2. **The page gets everything over HTTP.** The *server* shares a filesystem with the home; the *page* must not care where the server runs.
3. **Bind address must be configurable.** Hardcoding loopback would close the chosen route.
4. **No absolute local paths as the only way to act.** A `file://` link is useless on a phone. Paths may be shown.
5. **State plainly what the page renders**, so the exposure is a known quantity rather than a discovery.

---

## 9. Verification — real-browser testing is required, not optional

**The board must be driven through a real browser with `chrome-devtools-axi` before it is reported done, and issues found there fixed as they arise.** A passing test suite is not sufficient evidence for this deliverable.

This is a captain instruction and it matches recorded fleet experience (`data/learnings.md`): a post-deploy browser walkthrough on Commuta found flow-blocking bugs — a proxy 401, a schema 500, a brief that never displayed — that the passing unit and integration suites never surfaced.

Walk at minimum:

- **Every state in §5.2** rendered from real snapshot data, including a project row with nothing running.
- **All three kinds of *Needs you*** (§5.3) — a question with options, a hands-on job with steps, a merge waiting with its link.
- **The full answer path** (§6.3): tap an option; type an answer and pass the confirm step; mark a hands-on job done. Verify the guarded command actually ran and the record actually closed — not merely that the page said so.
- **A failing write** (§6.4): force the command to fail and confirm the board says the answer did not land **and keeps the typed text on screen**.
- **Every degraded state in §7**: snapshot failure, a stale read, an `unknown` current state. Confirm *"Nothing needs you"* is absent in each.
- **Phone width** (§8.1) — every one of the above, at phone viewport, not just the default layout.
- **Both light and dark**, since the page follows the viewer's theme.

Console errors and failed network requests count as failures.

**Known contention** (`data/learnings.md`): the `chrome-devtools-mcp` profile lock is shared, so concurrent browser work in another job will block this one. Expect it and wait rather than working around it.

---

## 10. Known gaps, not yet specified

**Cross-home refresh cost.** The snapshot's second-mate fan-out (`bin/fm-fleet-snapshot.sh:1140-1304`) is a sequential loop with per-call timeouts (8s structured summary, 2s parent activity, 2s terminal evidence) and **no aggregate deadline**. At the default cap of 20, a fleet of slow or unreachable homes could make one refresh take minutes. Harmless today — no second mates are registered — and it becomes real the moment one is. The fix lives in that loop, not in the board.

**Three fields `fm-fleet-snapshot.v1` does not carry.** Each one costs the board a capability specified above, each is disclosed on screen and in `bin/fm-board.mjs`'s header rather than worked around with a bespoke reader or a fabricated value, and each is its own follow-on piece of work in the snapshot, not in the board:

- **No per-decision timestamp** anywhere in the schema, which is what leaves *Needs you* ordering on a day-granularity backlog date (§5.4).
- **No structured options** for a captain decision, which is what leaves every question free-text only (§5.3).
- **No PR checks or mergeable state**, which is what stops the board claiming a PR is green (§5.3).
  Plumbing it was considered and rejected here: unlike the project registry, which is a local file read, it is a per-PR network call inside a path that re-runs every few seconds, which §6.2 already rules out.
  A true green signal is its own piece of work, with its own caching and failure story.
