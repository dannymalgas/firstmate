---
name: decision-hold-lifecycle
description: >-
  Agent-only policy for completing investigations and visual reviews without losing unresolved captain decisions or captain hands-on actions.
  Load before treating an investigation, scout report, structured review, or Lavish review as complete, before ending a visual review that exposed a decision, when a crew signals needs-captain-action, and when recording, attesting, or routing the captain's answer or action.
user-invocable: false
metadata:
  internal: true
---

# Durable unresolved-decision lifecycle

This skill is the single policy owner for unresolved captain decisions discovered by an investigation or visual review, and for captain hands-on actions a crew signals with `needs-captain-action`.

## Two kinds of captain-held item

A captain **decision** is a choice only the captain may make. A captain **hands-on action** is work only the captain can perform by hand - supply a secret, click through a provider console, grant access - where nothing is being decided.
Both become the same `kind captain` hold under the same identity scheme, and everything in this policy applies to both.
They diverge only at close, and which close path applies is recorded at hold time by `--close-with`, never inferred later:

- A decision is raised with the default `--close-with resolve` and closes ONLY through `resolve`, with the captain's exact durable decision in a file and at least one routed task. This is the invariant; the lower-bar path must never reach a decision.
- A hands-on action is raised with `--close-with attest` and closes ONLY through `attest`, with a one-line `--attestation` recording that the captain did it. There is no decision text to record, and `--routed-to` is optional because an action often has nothing waiting on it.

Using the wrong command is refused loudly rather than silently accepted; the refusal names the recorded close path, and the fix is to rerun with that command, never to re-raise the hold under the other path.

## Policy

Every unresolved decision that belongs to the captain and is discovered while producing, reading, presenting, or ending an investigation or visual review must become a structured captain-held work item in the authoritative backlog of the home that owns the originating work before that work or review may be treated as complete.
Every captain hands-on action a crew signals with a `needs-captain-action [key=<slug>]` status line must become that same structured work item, under the key the crew used, before that task is torn down.
The crew never registers that action item: a crewmate brief leaves it no durable backlog surface outside its own worktree, so its `needs-captain-action` line is a signal and the agent that owns the backlog creates the item on its own side of that boundary, using the same key.
That exemption covers a signalled action and nothing else.
A crew completing its own investigation or visual review still registers a hold for every unresolved captain DECISION it found, exactly as it did before captain actions existed; the completion gate still checks that, and nothing here relaxes it.
For a signalled action, and only for one, the crew's completion gate treats the row as already discharged - it neither demands the key in the inventory nor requires a hold for it - so a crew never stalls waiting for an item it is not allowed to create. Teardown is where a missing action item is caught, on the side that can create one.
The agent performs the semantic inventory because scripts must not infer decisions from report prose, visual-review artifacts, terminal output, or chat.
Give each distinct unresolved decision a stable privacy-safe key, register it through `bin/fm-decision-hold.sh hold`, and use the same key on retry so registration is idempotent while different decisions retain different durable identities.
After inventorying the whole report and review surface, run `bin/fm-decision-hold.sh complete` with every unresolved key, or with `--none` only when the reviewed surface contains no unresolved captain decision.
A completed investigation and an ended visual review use this same owner and completion command; a visual tool, including Lavish, never owns a parallel completion policy.
Run the command in the originating work's authoritative `FM_HOME`; main-home work creates main-home holds, and secondmate-owned work creates holds in that secondmate home's backlog rather than copying them into the main backlog.
Do not close a hold merely because the originating investigation completed, its report was archived, its visual review ended, or its task was torn down.
A decision hold remains the authoritative Captain's Call item until the captain's answer is durably recorded, dependent work is created in the same backlog and blocked by that hold, and `bin/fm-decision-hold.sh resolve` routes the answer by clearing those dependency edges before closing the hold.
An action hold remains the authoritative Captain's Call item until the captain has actually performed the work and `bin/fm-decision-hold.sh attest` records a one-line attestation of what was done, clearing any routed dependency edges the same way before closing the hold.
A crew's own `done:` never discharges an action: rule 7 of its brief tells it to keep working while the captain has not yet acted, so only this handoff discharges it, and teardown refuses while a signalled action still has no hold.
Resolved findings, recommendations that need no captain choice, and prose that merely sounds decision-like do not create holds.
Bearings reads the resulting structured state and must never compensate by scraping historical reports, visual-review artifacts, terminal output, chat, or other prose.

## Operating sequence

Steps 1-4 belong to whoever completes the work, crew or backlog owner. Steps 5-8 are the backlog owner's.
The crew's one exemption is a `needs-captain-action` it signalled: it skips step 3 for that key and never names it in step 4. Its own decisions run all four steps unchanged.

1. Read the complete investigation result and complete the visual review before declaring either complete.
2. Inventory only genuine unresolved choices that require the captain, plus - as the backlog owner - any hands-on action a crew signalled with `needs-captain-action`.
3. For each item, choose a stable key - reusing the crew's own `[key=<slug>]` for a signalled action - and use the script's `hold` command with a concise title, reason, and repository, adding `--close-with attest` for a hands-on action. A crew runs this for each of its own decisions and only skips it for an action it signalled, which is the backlog owner's to register.
4. Run the script's `complete` command with the full inventory of keys for that pass, including every action key you registered in step 3. This is not optional bookkeeping: naming an action key is what writes the `captain-held` transfer line that hands the live status copy over to the durable item, so skipping it leaves the same Captain's Call item surfacing twice until teardown deletes the status log. A crew names only its own decision keys, or `--none`; it must not name an action key, because that asserts a durable hold it did not create.
5. Relay the items to the captain from Bearings' Captain's Call section under `AGENTS.md` section 9 - decisions as decisions, hands-on actions as the concrete thing to do; do not use the word hold in captain chat.
6. After the captain decides or acts, record any dependent work with normal tasks-axi commands and block it by the hold identity.
7. Close by the hold's own recorded path: put the captain's exact durable decision in a file and use the script's `resolve` command with every routed task, or - for a hands-on action - use the script's `attest` command with a one-line `--attestation` of what the captain did, adding `--routed-to` only for work that was actually blocked by it. If a close is refused for using the wrong command, rerun with the path the refusal names.
8. Confirm Bearings no longer shows the closed hold and that routed work remains in structured backlog state.

`bin/fm-decision-hold.sh --help` owns command syntax, identity construction, completion attestation, retry behavior, and close ordering.
`docs/decision-hold-lifecycle.md` records the mechanism and regression evidence without restating this policy.
