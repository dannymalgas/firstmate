#!/usr/bin/env bash
# End-to-end tests for durable captain-held decisions discovered by investigations
# and visual reviews.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
BEARINGS="$ROOT/bin/fm-bearings-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-decision-hold)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

run_bearings() {  # <home>
  local home=$1
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-14T12:00:00Z \
    "$BEARINGS" --json
}

run_teardown() {  # <home> <id>
  local home=$1 id=$2
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id"
}

# Reproduces the loss exactly with privacy-safe synthetic names: the investigation
# and visual review have ended, the only genuine unresolved decision is report prose,
# no held backlog item or open status exists, and the authoritative Bearings view
# correctly omits it. Completion must now refuse before teardown can erase the source.
test_uninventoried_report_decision_refuses_completion() {
  local home id json rc
  home=$(make_home omitted-decision)
  id=sample-route-review
  mkdir -p "$home/data/$id"
  cat > "$home/data/backlog.md" <<EOF
## In flight
- [ ] $id - Investigate sample routing (repo: sample) (kind: scout) (since 2026-07-14)

## Queued

## Done
EOF
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "worktree=$home/projects/missing-scratch" \
    "project=$home/projects/sample" \
    "harness=codex" \
    "kind=scout" \
    "mode=scout"
  printf 'done: report and visual review complete\n' > "$home/state/$id.status"
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample route review

The evidence is complete.
The captain still needs to choose route north or route south before follow-up work starts.
EOF

  json=$(run_bearings "$home") || fail "Bearings failed for unresolved-decision regression"
  printf '%s' "$json" | jq -e '
    (.decisions_open | length) == 0
      and (.gates | length) == 0
      and (.reports | any(.id == "sample-route-review"))
  ' >/dev/null || fail "the pre-policy omission shape was not reproduced: $json"

  set +e
  run_teardown "$home" "$id" > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "completed investigation teardown erased a report-only unresolved decision"
  assert_present "$home/state/$id.meta" "refused completion must preserve investigation metadata"
  assert_grep "REFUSED" "$home/teardown.err" "refusal must be explicit"
  pass "report-only unresolved decision is reproduced and completion refuses before loss"
}

tasks_in() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  (cd "$home" && tasks-axi "$@")
}

run_decisions() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-decision-hold.sh" "$@"
}

write_origin_meta() {  # <home> <id> [kind]
  local home=$1 id=$2 kind=${3:-scout}
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "worktree=$home/projects/missing-$id" \
    "project=$home/projects/sample" \
    "harness=codex" \
    "kind=$kind" \
    "mode=$kind"
}

test_structured_holds_survive_teardown_and_route_resolution() {
  local home id route_hold access_hold before after json open show
  home=$(make_home durable-lifecycle)
  id=sample-systems-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate sample systems" --kind scout --repo sample --start >/dev/null \
    || fail "could not create investigation backlog fixture"
  write_origin_meta "$home" "$id"
  cat > "$home/state/$id.status" <<'EOF'
needs-decision [key=route]: choose route north or route south
needs-decision [key=access]: choose open or restricted sample access
done: report and visual review complete
EOF
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample systems review

Two choices remain unresolved: the route and the sample access level.
A separate recommendation is already resolved and requires no captain action.
EOF

  if run_decisions "$home" complete "$id" route access > "$home/early-complete.out" 2> "$home/early-complete.err"; then
    fail "completion succeeded before unresolved decisions had captain holds"
  fi
  assert_no_grep "decisions_reviewed=1" "$home/state/$id.meta" \
    "failed completion recorded a false completion attestation"

  route_hold=$(run_decisions "$home" hold "$id" route \
    --title "Choose the sample route" --reason "captain route choice pending" --repo sample) \
    || fail "could not register route hold"
  [ "$route_hold" = "$id-decision-route" ] || fail "route hold identity was not deterministic: $route_hold"
  run_decisions "$home" hold "$id" route \
    --title "Choose the sample route" --reason "captain route choice pending" --repo sample >/dev/null \
    || fail "idempotent hold retry failed"
  if run_decisions "$home" complete "$id" route access > "$home/partial-complete.out" 2> "$home/partial-complete.err"; then
    fail "completion succeeded while one of two distinct decisions lacked a hold"
  fi
  access_hold=$(run_decisions "$home" hold "$id" access \
    --title "Choose the sample access level" --reason "captain access choice pending" --repo sample) \
    || fail "could not register access hold"
  [ "$access_hold" = "$id-decision-access" ] || fail "access hold identity was not distinct: $access_hold"
  [ "$(grep -cE "^- \[ \] $route_hold -" "$home/data/backlog.md")" = 1 ] \
    || fail "idempotent retry duplicated the route hold"
  [ "$(grep -cE "^- \[ \] $access_hold -" "$home/data/backlog.md")" = 1 ] \
    || fail "second decision did not retain one distinct backlog identity"

  run_decisions "$home" complete "$id" route access >/dev/null \
    || fail "shared investigation completion gate failed"
  assert_grep "decisions_reviewed=1" "$home/state/$id.meta" "completion attestation missing"
  assert_grep "decision_keys=access,route" "$home/state/$id.meta" "decision inventory was not deterministic"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
  [ -z "$open" ] || fail "captain-held transfer did not close duplicate live status decisions: $open"

  before=$(shasum -a 256 "$home/data/backlog.md" | awk '{print $1}')
  json=$(run_bearings "$home") || fail "Bearings failed with captain-held decisions"
  after=$(shasum -a 256 "$home/data/backlog.md" | awk '{print $1}')
  [ "$before" = "$after" ] || fail "Bearings mutated the authoritative backlog"
  printf '%s' "$json" | jq -e --arg route "$route_hold" --arg access "$access_hold" '
    (.decisions_open | any(.id == $route and .verb == "captain-hold" and .owner == "(main)"))
      and (.decisions_open | any(.id == $access and .verb == "captain-hold" and .owner == "(main)"))
      and (.gates | any(.id == $route or .id == $access) | not)
  ' >/dev/null || fail "Bearings did not surface structured captain holds: $json"

  run_teardown "$home" "$id" >/dev/null 2> "$home/teardown.err" \
    || fail "reviewed investigation teardown failed: $(cat "$home/teardown.err")"
  tasks_in "$home" "done" "$id" --report "data/$id/report.md" --keep 0 >/dev/null \
    || fail "could not archive completed investigation"
  ! grep -E "^- \[[ x]\] $id -" "$home/data/backlog.md" >/dev/null \
    || fail "origin remained in the live backlog after archival"
  grep -E "^- \[x\] $id -" "$home/data/done-archive.md" >/dev/null \
    || fail "origin was not durably archived"
  json=$(run_bearings "$home") || fail "Bearings failed after source teardown and archival"
  printf '%s' "$json" | jq -e --arg route "$route_hold" --arg access "$access_hold" '
    (.decisions_open | any(.id == $route and .verb == "captain-hold"))
      and (.decisions_open | any(.id == $access and .verb == "captain-hold"))
      and (.in_flight | any(.id == "sample-systems-review") | not)
  ' >/dev/null || fail "teardown or archival erased a captain-held decision: $json"

  tasks_in "$home" add sample-route-implementation "Apply the selected sample route" \
    --kind ship --repo sample >/dev/null \
    || fail "could not create dependent work fixture"
  printf 'Use route north for the sample system.\n' > "$home/route-decision.txt"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation > "$home/early-resolve.out" 2> "$home/early-resolve.err"; then
    fail "captain hold closed before dependent work had a durable routing edge"
  fi
  show=$(tasks_in "$home" show "$route_hold" --full)
  assert_contains "$show" "state: queued" "failed routing attempt closed the hold"
  assert_contains "$show" "held: yes" "failed routing attempt released the hold"
  tasks_in "$home" block sample-route-implementation --by "$route_hold" >/dev/null \
    || fail "could not route dependent work behind the decision hold"
  tasks_in "$home" add sample-route-followup "Check the selected sample route" \
    --kind ship --repo sample --blocked-by "$route_hold" >/dev/null \
    || fail "could not create second dependent work fixture"
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = unblock ] && [ "${2:-}" = sample-route-implementation ] \
  && [ ! -f "$FM_HOME/unblock-failed-once" ]; then
  : > "$FM_HOME/unblock-failed-once"
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup \
    > "$home/partial-route.out" 2> "$home/partial-route.err"; then
    fail "resolution succeeded after a partial dependent-routing failure"
  fi
  show=$(tasks_in "$home" show "$route_hold" --full)
  assert_contains "$show" "state: queued" "partial routing failure closed the hold"
  show=$(tasks_in "$home" show sample-route-followup --full)
  assert_contains "$show" "blocked: no" "partial routing fixture did not release its first dependent"
  show=$(tasks_in "$home" show sample-route-implementation --full)
  assert_contains "$show" "blocked: yes" "partial routing fixture unexpectedly released its second dependent"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-followup > "$home/reduced-retry.out" 2> "$home/reduced-retry.err"; then
    fail "partial resolution retry accepted a reduced routed task set"
  fi
  printf 'Use route south for the sample system.\n' > "$home/changed-route-decision.txt"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/changed-route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup \
    > "$home/partial-drifted-decision.out" 2> "$home/partial-drifted-decision.err"; then
    fail "partial resolution retry accepted a different captain decision"
  fi
  tasks_in "$home" "done" sample-route-followup >/dev/null \
    || fail "could not complete already-routed dependent work"
  run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup >/dev/null \
    || fail "could not resume and complete partial decision routing"
  run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup >/dev/null \
    || fail "identical resolution retry was not idempotent"
  if run_decisions "$home" resolve "$id" route --decision-file "$home/changed-route-decision.txt" \
    --routed-to sample-route-implementation --routed-to sample-route-followup \
    > "$home/drifted-decision.out" 2> "$home/drifted-decision.err"; then
    fail "resolution retry accepted a different captain decision"
  fi
  if run_decisions "$home" resolve "$id" route --decision-file "$home/route-decision.txt" \
    --routed-to sample-route-implementation \
    > "$home/drifted-routes.out" 2> "$home/drifted-routes.err"; then
    fail "resolution retry accepted a different routed task set"
  fi
  show=$(tasks_in "$home" show "$route_hold" --full)
  assert_contains "$show" "state: done" "resolved hold did not close"
  assert_contains "$show" "Resolution recorded by fm-decision-hold" "resolved hold lost the decision record"
  show=$(tasks_in "$home" show sample-route-implementation --full)
  assert_contains "$show" "blocked: no" "recorded decision did not release dependent work"
  json=$(run_bearings "$home") || fail "Bearings failed after decision resolution"
  printf '%s' "$json" | jq -e --arg route "$route_hold" --arg access "$access_hold" '
    (.decisions_open | any(.id == $route) | not)
      and (.decisions_open | any(.id == $access and .verb == "captain-hold"))
      and (.gates | any(.id == "sample-route-implementation"))
      and (.decisions_open | any(.id == "sample-systems-review") | not)
  ' >/dev/null || fail "resolved or decision-like report prose produced a false hold: $json"
  pass "captain holds are idempotent, distinct, teardown-safe, Bearings-visible, and durably routed before close"
}

test_scout_teardown_always_requires_inventory_verification() {
  local home id
  home=$(make_home unconditional-teardown)
  id=sample-absent-review
  mkdir -p "$home/data/$id"
  write_origin_meta "$home" "$id"
  printf '# Sample absent review\n\nNo decision inventory was recorded.\n' > "$home/data/$id/report.md"
  if run_teardown "$home" "$id" > "$home/absent-teardown.out" 2> "$home/absent-teardown.err"; then
    fail "scout teardown skipped verification when its backlog task was absent"
  fi
  assert_present "$home/state/$id.meta" "refused absent-task teardown removed metadata"

  home=$(make_home unavailable-teardown)
  id=sample-unavailable-review
  mkdir -p "$home/data/$id"
  write_origin_meta "$home" "$id"
  printf '# Sample unavailable review\n\nNo decision inventory was recorded.\n' > "$home/data/$id/report.md"
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
exit 127
EOF
  chmod +x "$home/fakebin/tasks-axi"
  if run_teardown "$home" "$id" > "$home/unavailable-teardown.out" 2> "$home/unavailable-teardown.err"; then
    fail "scout teardown skipped verification when tasks-axi was unavailable"
  fi
  assert_present "$home/state/$id.meta" "refused unavailable-task teardown removed metadata"
  pass "non-forced scout teardown always requires durable inventory verification"
}

test_origin_slug_validation_precedes_path_construction() {
  local home escaped
  home=$(make_home origin-validation)
  escaped="$home/escaped-origin.meta"
  printf 'sentinel=unchanged\n' > "$escaped"
  if run_decisions "$home" complete ../escaped-origin --none \
    > "$home/invalid-complete.out" 2> "$home/invalid-complete.err"; then
    fail "completion accepted an origin path traversal"
  fi
  if run_decisions "$home" verify ../escaped-origin \
    > "$home/invalid-verify.out" 2> "$home/invalid-verify.err"; then
    fail "verification accepted an origin path traversal"
  fi
  [ "$(cat "$escaped")" = "sentinel=unchanged" ] \
    || fail "invalid origin changed metadata outside the state directory"
  pass "completion and verification validate origins before constructing paths"
}

test_visual_review_uses_shared_completion_owner() {
  local home id hold json
  home=$(make_home visual-review)
  id=sample-board-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review the sample board" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'done: investigation complete\n' > "$home/state/$id.status"
  printf '# Sample board investigation\n\nThe initial findings need no captain choice.\n' > "$home/data/$id/report.md"
  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "initial investigation could not pass the shared completion owner"
  run_teardown "$home" "$id" >/dev/null 2> "$home/visual-teardown.err" \
    || fail "completed investigation teardown failed: $(cat "$home/visual-teardown.err")"
  tasks_in "$home" "done" "$id" --report "data/$id/report.md" --keep 0 >/dev/null

  mkdir -p "$home/.lavish"
  printf '<html><body>Synthetic sample board</body></html>\n' > "$home/.lavish/sample-board.html"
  hold=$(run_decisions "$home" hold "$id" layout \
    --title "Choose the sample layout" --reason "captain layout choice pending" --repo sample) \
    || fail "post-teardown visual review could not use the shared hold owner"
  run_decisions "$home" complete "$id" layout >/dev/null \
    || fail "post-teardown visual review could not use the shared completion owner"
  [ "$hold" = "$id-decision-layout" ] || fail "visual review used a separate identity policy"
  json=$(run_bearings "$home") || fail "Bearings failed after the ended visual review"
  printf '%s' "$json" | jq -e --arg hold "$hold" '
    .decisions_open | any(.id == $hold and .verb == "captain-hold")
  ' >/dev/null || fail "ended visual review did not leave its durable Captain Call: $json"
  [ ! -e "$home/data/visual-review-decisions.json" ] \
    || fail "visual review created a second decision database"
  pass "ended visual review follows the same decision-hold completion owner"
}

test_none_inventory_and_resolved_prose_do_not_create_holds() {
  local home id json
  home=$(make_home no-false-holds)
  id=sample-resolved-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a resolved sample finding" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'resolved [key=old-choice]: the sample choice was already recorded\ndone: report complete\n' \
    > "$home/state/$id.status"
  cat > "$home/data/$id/report.md" <<'EOF'
# Resolved sample finding

Decision record: the earlier choice is resolved.
The recommendation is informational and needs no captain action.
EOF
  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "explicit no-decision inventory failed"
  json=$(run_bearings "$home") || fail "Bearings failed for no-decision inventory"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id | startswith("sample-resolved-review")) | not)
  ' >/dev/null || fail "resolved findings or decision-like prose created a false hold: $json"
  pass "resolved findings and decision-like prose do not create false holds"
}

test_terminal_single_owner_status_decision_does_not_block_empty_inventory() {
  local home id open secondmate
  home=$(make_home stale-terminal-decision)
  id=sample-terminal-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a terminal sample finding" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'needs-decision [key=default]: choose route A or route B\ndone: report complete\n' \
    > "$home/state/$id.status"
  printf '# Terminal sample review\n\nNo unresolved captain choice remains.\n' > "$home/data/$id/report.md"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
  assert_contains "$open" "default" "fixture must retain the raw stale status decision"
  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "terminal single-owner stale status decision blocked empty inventory completion"
  run_decisions "$home" verify "$id" >/dev/null \
    || fail "terminal single-owner stale status decision blocked inventory verification"
  run_teardown "$home" "$id" >/dev/null 2> "$home/terminal-teardown.err" \
    || fail "terminal single-owner stale status decision blocked teardown: $(cat "$home/terminal-teardown.err")"

  secondmate=sample-secondmate
  write_origin_meta "$home" "$secondmate" secondmate
  printf 'needs-decision [key=route]: choose route A or route B\ndone: heartbeat complete\n' \
    > "$home/state/$secondmate.status"
  if run_decisions "$home" complete "$secondmate" --none \
    > "$home/secondmate-terminal.out" 2> "$home/secondmate-terminal.err"; then
    fail "secondmate terminal status decision was incorrectly cleared"
  fi
  pass "terminal single-owner stale status decisions do not block empty inventory"
}

test_secondmate_hold_stays_in_authoritative_home() {
  local parent mate origin hold json
  parent=$(make_home main-routing)
  mate="$TMP_ROOT/sample-mate-home"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  cp "$ROOT/.tasks.toml" "$mate/.tasks.toml"
  printf '# Synthetic secondmate home\n' > "$mate/AGENTS.md"
  printf 'sample-mate\n' > "$mate/.fm-secondmate-home"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  origin=sample-mate-review
  mkdir -p "$mate/data/$origin"
  tasks_in "$mate" add "$origin" "Investigate secondmate sample" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$mate" "$origin"
  printf 'done: report and visual review complete\n' > "$mate/state/$origin.status"
  printf '# Sample secondmate review\n\nOne captain choice remains.\n' > "$mate/data/$origin/report.md"
  hold=$(run_decisions "$mate" hold "$origin" release \
    --title "Choose the sample release" --reason "captain release choice pending" --repo sample) \
    || fail "secondmate-owned hold creation failed"
  run_decisions "$mate" complete "$origin" release >/dev/null \
    || fail "secondmate-owned completion failed"
  run_teardown "$mate" "$origin" >/dev/null 2> "$mate/teardown.err" \
    || fail "secondmate investigation teardown failed: $(cat "$mate/teardown.err")"
  tasks_in "$mate" "done" "$origin" --report "data/$origin/report.md" --keep 0 >/dev/null

  printf -- '- sample-mate - synthetic scope (home: %s; scope: sample reviews; projects: sample; added 2026-07-14)\n' \
    "$mate" > "$parent/data/secondmates.md"
  fm_write_secondmate_meta "$parent/state/sample-mate.meta" "$mate" \
    "firstmate:fm-sample-mate" sample
  json=$(run_bearings "$parent") || fail "parent Bearings could not read secondmate hold"
  printf '%s' "$json" | jq -e --arg hold "$hold" '
    .decisions_open | any(.owner == "sample-mate" and .verb == "captain-hold" and (.id | endswith($hold)))
  ' >/dev/null || fail "secondmate captain hold did not surface with authoritative owner: $json"
  assert_no_grep "$hold" "$parent/data/backlog.md" "secondmate hold leaked into the main backlog"
  assert_grep "$hold" "$mate/data/backlog.md" "secondmate hold left its authoritative backlog"
  pass "main-home and secondmate-home captain holds remain correctly routed"
}

# tasks-axi quotes multi-entry blocked_by values as "a,b,c". resolve must strip
# those surrounding quotes before comma-boundary membership so the first and last
# list elements match, not only middle elements.
test_resolve_matches_quoted_blocked_by_edges() {
  local home origin hold_first hold_mid hold_last hold_absent show
  home=$(make_home quoted-blocked-by-edges)
  origin=sample-quote-review
  mkdir -p "$home/data/$origin"
  tasks_in "$home" add "$origin" "Quoted blocked_by edge review" --kind scout --repo sample --start >/dev/null \
    || fail "could not create quote-edge origin"
  write_origin_meta "$home" "$origin"
  printf 'done: report complete\n' > "$home/state/$origin.status"
  printf '# Quote edge review\n\nThree edge decisions and one absent control.\n' > "$home/data/$origin/report.md"

  hold_first=$(run_decisions "$home" hold "$origin" edge-first \
    --title "First edge decision" --reason "captain first pending" --repo sample) \
    || fail "could not register first-edge hold"
  hold_mid=$(run_decisions "$home" hold "$origin" edge-mid \
    --title "Middle edge decision" --reason "captain mid pending" --repo sample) \
    || fail "could not register mid-edge hold"
  hold_last=$(run_decisions "$home" hold "$origin" edge-last \
    --title "Last edge decision" --reason "captain last pending" --repo sample) \
    || fail "could not register last-edge hold"
  hold_absent=$(run_decisions "$home" hold "$origin" edge-absent \
    --title "Absent edge decision" --reason "captain absent pending" --repo sample) \
    || fail "could not register absent-edge hold"

  tasks_in "$home" add pad-a "Pad A" --kind ship --repo sample >/dev/null \
    || fail "could not create pad-a blocker"
  tasks_in "$home" add pad-b "Pad B" --kind ship --repo sample >/dev/null \
    || fail "could not create pad-b blocker"

  tasks_in "$home" add dep-first "Dep first position" --kind ship --repo sample >/dev/null \
    || fail "could not create first-position dependent"
  tasks_in "$home" block dep-first --by "$hold_first" >/dev/null || fail "could not block dep-first by first hold"
  tasks_in "$home" block dep-first --by pad-a >/dev/null || fail "could not block dep-first by pad-a"
  tasks_in "$home" block dep-first --by pad-b >/dev/null || fail "could not block dep-first by pad-b"
  show=$(tasks_in "$home" show dep-first --full)
  assert_contains "$show" "blocked_by: \"$hold_first,pad-a,pad-b\"" \
    "first-position fixture must quote multi-entry blocked_by"
  printf 'Decide first edge.\n' > "$home/d-first.txt"
  if ! run_decisions "$home" resolve "$origin" edge-first --decision-file "$home/d-first.txt" \
    --routed-to dep-first > "$home/first.out" 2> "$home/first.err"; then
    fail "resolve failed when hold id is FIRST in quoted blocked_by: $(cat "$home/first.err")"
  fi

  tasks_in "$home" add dep-mid "Dep mid position" --kind ship --repo sample >/dev/null \
    || fail "could not create mid-position dependent"
  tasks_in "$home" block dep-mid --by pad-a >/dev/null || fail "could not block dep-mid by pad-a"
  tasks_in "$home" block dep-mid --by "$hold_mid" >/dev/null || fail "could not block dep-mid by mid hold"
  tasks_in "$home" block dep-mid --by pad-b >/dev/null || fail "could not block dep-mid by pad-b"
  show=$(tasks_in "$home" show dep-mid --full)
  assert_contains "$show" "blocked_by: \"pad-a,$hold_mid,pad-b\"" \
    "middle-position fixture must quote multi-entry blocked_by"
  printf 'Decide mid edge.\n' > "$home/d-mid.txt"
  if ! run_decisions "$home" resolve "$origin" edge-mid --decision-file "$home/d-mid.txt" \
    --routed-to dep-mid > "$home/mid.out" 2> "$home/mid.err"; then
    fail "resolve failed when hold id is MIDDLE in quoted blocked_by: $(cat "$home/mid.err")"
  fi

  tasks_in "$home" add dep-last "Dep last position" --kind ship --repo sample >/dev/null \
    || fail "could not create last-position dependent"
  tasks_in "$home" block dep-last --by pad-a >/dev/null || fail "could not block dep-last by pad-a"
  tasks_in "$home" block dep-last --by pad-b >/dev/null || fail "could not block dep-last by pad-b"
  tasks_in "$home" block dep-last --by "$hold_last" >/dev/null || fail "could not block dep-last by last hold"
  show=$(tasks_in "$home" show dep-last --full)
  assert_contains "$show" "blocked_by: \"pad-a,pad-b,$hold_last\"" \
    "last-position fixture must quote multi-entry blocked_by"
  printf 'Decide last edge.\n' > "$home/d-last.txt"
  if ! run_decisions "$home" resolve "$origin" edge-last --decision-file "$home/d-last.txt" \
    --routed-to dep-last > "$home/last.out" 2> "$home/last.err"; then
    fail "resolve failed when hold id is LAST in quoted blocked_by: $(cat "$home/last.err")"
  fi

  tasks_in "$home" add dep-absent "Dep absent control" --kind ship --repo sample >/dev/null \
    || fail "could not create absent-control dependent"
  tasks_in "$home" block dep-absent --by pad-a >/dev/null || fail "could not block dep-absent by pad-a"
  tasks_in "$home" block dep-absent --by pad-b >/dev/null || fail "could not block dep-absent by pad-b"
  show=$(tasks_in "$home" show dep-absent --full)
  assert_contains "$show" "blocked_by: \"pad-a,pad-b\"" \
    "absent-control fixture must quote multi-entry blocked_by without the hold id"
  printf 'Decide absent edge.\n' > "$home/d-absent.txt"
  if run_decisions "$home" resolve "$origin" edge-absent --decision-file "$home/d-absent.txt" \
    --routed-to dep-absent > "$home/absent.out" 2> "$home/absent.err"; then
    fail "resolve succeeded when hold id is genuinely absent from blocked_by"
  fi
  assert_grep "not durably blocked by" "$home/absent.err" \
    "absent id must fail with durable-block error"
  show=$(tasks_in "$home" show "$hold_absent" --full)
  assert_contains "$show" "state: queued" "failed absent resolve must leave the hold open"
  assert_contains "$show" "held: yes" "failed absent resolve must leave the hold held"

  pass "resolve matches first/middle/last in quoted blocked_by and rejects a genuinely absent id"
}

# Captain hands-on actions (needs-captain-action:) share the exact hold/backlog
# identity and persistence mechanics as captain decisions (mirroring hold --kind
# captain per AGENTS.md/#4-#12) and diverge only at close: attest takes a
# one-line --attestation instead of a --decision-file, and --routed-to is
# optional since a captain action frequently has nothing else in the backlog
# waiting on it. The load-bearing property, per the originating request, is that
# the queue item outlives bin/fm-teardown.sh deleting state/<id>.status/.meta.
test_captain_action_hold_survives_origin_teardown() {
  local home id hold show
  home=$(make_home captain-action-survives-teardown)
  id=sample-deploy-checklist
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Deploy sample checklist" --kind scout --repo sample --start >/dev/null \
    || fail "could not create origin backlog fixture"
  write_origin_meta "$home" "$id"
  cat > "$home/state/$id.status" <<'EOF'
needs-captain-action [key=railway-env]: set RAILWAY_TOKEN in the Railway console; steps in this report under "## Captain action"
done: report complete
EOF
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample deploy checklist

## Captain action
1. Open the Railway console.
2. Set RAILWAY_TOKEN under Variables.
3. Redeploy the service.
EOF

  hold=$(run_decisions "$home" hold "$id" railway-env \
    --title "Set RAILWAY_TOKEN in Railway" --reason "captain must set the token in the console" --repo sample \
    --close-with attest) \
    || fail "could not register captain-action hold"
  [ "$hold" = "$id-decision-railway-env" ] || fail "captain-action hold identity was not deterministic: $hold"
  run_decisions "$home" complete "$id" railway-env >/dev/null \
    || fail "shared completion gate failed for a captain-action inventory"

  assert_present "$home/state/$id.status" "fixture status file must exist before teardown"
  run_teardown "$home" "$id" >/dev/null 2> "$home/captain-action-teardown.err" \
    || fail "reviewed captain-action teardown failed: $(cat "$home/captain-action-teardown.err")"

  [ ! -e "$home/state/$id.status" ] \
    || fail "teardown did not remove the origin status file as expected (test premise broken)"
  [ ! -e "$home/state/$id.meta" ] \
    || fail "teardown did not remove the origin metadata as expected (test premise broken)"

  show=$(tasks_in "$home" show "$hold" --full) \
    || fail "the captain-action queue item did not survive origin teardown"
  assert_contains "$show" "state: queued" "the captain-action queue item was not still queued after teardown"
  assert_contains "$show" "held: yes" "the captain-action queue item was no longer held after teardown"
  assert_contains "$show" "kind: captain" "the captain-action queue item lost its captain kind after teardown"

  pass "a needs-captain-action queue item survives fm-teardown.sh of its originating task"
}

# The gate bin/fm-brief.sh sends the CREW through before it may append done:. A
# crew is forbidden to register the durable item - that is the backlog owner's
# side of the worktree boundary - so a captain action it signalled must be
# invisible to this gate, or the crew deadlocks at its own definition of done with
# no supported way through. The teardown guard, which runs on the side that CAN
# create the item, must stay able to see the very same row.
test_crew_completion_gate_discharges_a_signalled_captain_action() {
  local home id
  home=$(make_home crew-gate-discharge)
  id=sample-audit
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Audit the sample surface" --kind scout --repo sample --start >/dev/null \
    || fail "could not create origin backlog fixture"
  write_origin_meta "$home" "$id"
  # Rule 7's instructed shape: signal the action, then keep working.
  cat > "$home/state/$id.status" <<'EOF'
needs-captain-action [key=vapid]: generate VAPID keys and add them as a repo secret; steps in this report
working: continuing with the rest of the audit
EOF
  printf '# Sample audit\n\nNo unresolved captain choice remains.\n' > "$home/data/$id/report.md"

  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "a signalled captain action blocked the crew's own completion gate"
  run_decisions "$home" verify "$id" >/dev/null \
    || fail "a signalled captain action blocked inventory verification"

  # Same after the worker finishes, which rule 7 explicitly permits it to do.
  printf 'done: audit complete\n' >> "$home/state/$id.status"
  run_decisions "$home" complete "$id" --none >/dev/null \
    || fail "a signalled captain action blocked completion once the worker finished"
  run_decisions "$home" verify "$id" >/dev/null \
    || fail "a signalled captain action blocked verification once the worker finished"

  # Discharging the crew gate must not blind the guard that owns the invariant.
  [ "$(run_decisions "$home" unheld-actions "$id")" = vapid ] \
    || fail "the teardown handoff guard lost sight of the still-unheld captain action"

  # A needs-decision is NOT discharged: unchanged from before this feature.
  printf 'needs-decision [key=route]: north or south\n' >> "$home/state/$id.status"
  if run_decisions "$home" complete "$id" --none > "$home/mixed.out" 2> "$home/mixed.err"; then
    fail "an open needs-decision was discharged alongside the captain action"
  fi
  assert_contains "$(cat "$home/mixed.err")" "$id/route" \
    "the refusal must still name the undischarged decision key"

  pass "the crew completion gate discharges a signalled captain action but still demands a decision"
}

# The durability guarantee above only holds if something REFUSES the ordering in
# which firstmate has not registered the hold yet. Rule 7 tells the worker to keep
# working after signalling, so the log legitimately ends `done:` with the captain
# still not having acted - and that is exactly the shape where a needs-decision
# would be treated as stale. A ship task is used deliberately: the scout-only
# `verify` gate does not run for one, so nothing but this guard stands between the
# signal and `rm -f state/<id>.status`.
test_unhanded_captain_action_refuses_teardown_until_handed_off() {
  local home id hold unheld rc
  home=$(make_home captain-action-unhanded)
  id=sample-ship-secret
  tasks_in "$home" add "$id" "Ship the sample secret wiring" --kind ship --repo sample --start >/dev/null \
    || fail "could not create origin backlog fixture"
  write_origin_meta "$home" "$id" ship
  cat > "$home/state/$id.status" <<'EOF'
needs-captain-action [key=railway-env]: set RAILWAY_TOKEN in the Railway console; steps in the final commit message
working: continuing with the parts that do not depend on it
done: implemented and committed
EOF

  # A terminal done: retires a needs-decision but must never retire a captain
  # action, so the completion gate still sees the signal on a finished task.
  unheld=$(run_decisions "$home" unheld-actions "$id") \
    || fail "unheld-actions failed on a signalled captain action"
  [ "$unheld" = railway-env ] \
    || fail "unheld-actions did not report the unhanded captain action: '$unheld'"

  set +e
  run_teardown "$home" "$id" > "$home/unhanded.out" 2> "$home/unhanded.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown erased a captain action that had no durable hold"
  assert_grep "REFUSED" "$home/unhanded.err" "the captain-action teardown refusal must be explicit"
  assert_grep "railway-env" "$home/unhanded.err" "the refusal must name the unheld key"
  assert_present "$home/state/$id.status" "a refused teardown must preserve the only copy of the signal"

  # Firstmate's handoff: register the durable item, then transfer the live status
  # copy to it. Registration alone must not be enough to satisfy the gate's own
  # purpose of a single Captain's Call item, but it is what discharges teardown.
  hold=$(run_decisions "$home" hold "$id" railway-env \
    --title "Set RAILWAY_TOKEN in Railway" --reason "captain must set the token in the console" --repo sample \
    --close-with attest) \
    || fail "could not register the captain-action hold"
  run_decisions "$home" complete "$id" railway-env >/dev/null \
    || fail "completion gate rejected the handed-off captain action"
  assert_grep "captain-held [key=railway-env]" "$home/state/$id.status" \
    "complete did not write the captain-held transfer line for the action key"

  unheld=$(run_decisions "$home" unheld-actions "$id") \
    || fail "unheld-actions failed after the handoff"
  [ -z "$unheld" ] || fail "unheld-actions still reports a handed-off action: '$unheld'"

  run_teardown "$home" "$id" >/dev/null 2> "$home/handed-off.err" \
    || fail "handed-off captain action blocked teardown: $(cat "$home/handed-off.err")"
  [ ! -e "$home/state/$id.status" ] \
    || fail "teardown did not remove the origin status file after the handoff"
  assert_contains "$(tasks_in "$home" show "$hold" --full)" "state: queued" \
    "the handed-off captain action did not survive teardown as a queued hold"

  pass "an unhanded needs-captain-action refuses teardown until firstmate registers and transfers it"
}

# The close-path parity the header claims: both paths write their text into the
# same durable backlog body, so both are bounded by the same byte cap.
test_close_paths_share_the_durable_text_byte_cap() {
  local home id big
  home=$(make_home close-text-cap)
  id=sample-oversized-close
  tasks_in "$home" add "$id" "Bound the sample close text" --kind scout --repo sample --start >/dev/null \
    || fail "could not create origin backlog fixture"
  write_origin_meta "$home" "$id"
  printf 'needs-captain-action [key=oversize]: do the thing\n' > "$home/state/$id.status"
  run_decisions "$home" hold "$id" oversize \
    --title "Oversized close text" --reason "captain must do the thing" --repo sample \
    --close-with attest >/dev/null || fail "could not register the action hold"

  big=$(LC_ALL=C awk 'BEGIN { while (i++ < 8193) printf "x" }')
  if run_decisions "$home" attest "$id" oversize --attestation "$big" \
    > "$home/oversize-attest.out" 2> "$home/oversize-attest.err"; then
    fail "attest wrote an unbounded attestation into the shared backlog"
  fi
  assert_contains "$(cat "$home/oversize-attest.err")" "exceeds 8192 bytes" \
    "the attestation refusal did not name the shared byte cap"
  assert_contains "$(tasks_in "$home" show "$id-decision-oversize" --full)" "state: queued" \
    "a refused oversized attest closed the hold"

  run_decisions "$home" attest "$id" oversize --attestation "did the thing" >/dev/null \
    || fail "a bounded attestation was rejected"

  pass "resolve and attest share one byte cap on the text they write into the backlog"
}

test_attest_closes_captain_action_with_no_routed_work() {
  local home id hold show
  home=$(make_home captain-action-attest)
  id=sample-vapid-keys
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Generate sample VAPID keys" --kind scout --repo sample --start >/dev/null \
    || fail "could not create origin backlog fixture"
  write_origin_meta "$home" "$id"
  printf 'needs-captain-action [key=vapid]: generate VAPID keys and add them as a repo secret\n' \
    > "$home/state/$id.status"
  printf '# Sample VAPID keys\n\n## Captain action\nGenerate VAPID keys with web-push and add them as SAMPLE_VAPID_PUBLIC/SAMPLE_VAPID_PRIVATE repo secrets.\n' \
    > "$home/data/$id/report.md"

  hold=$(run_decisions "$home" hold "$id" vapid \
    --title "Generate sample VAPID keys" --reason "captain must generate and store the VAPID keys" --repo sample \
    --close-with attest) \
    || fail "could not register captain-action hold"
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "Close path: attest" "the action hold did not record its close path at hold time"

  # A decision-shaped resolve must be refused: "I clicked the button" is not a
  # decision, and resolve requires --decision-file and at least one --routed-to.
  if run_decisions "$home" resolve "$id" vapid --routed-to nonexistent \
    > "$home/wrong-command.out" 2> "$home/wrong-command.err"; then
    fail "resolve accepted a captain-action hold with no decision file"
  fi

  # An action hold is closed by attest and only by attest, even when a caller
  # supplies a well-formed decision file and routed work.
  printf 'The captain chose to use web-push.\n' > "$home/vapid-decision.txt"
  tasks_in "$home" add sample-vapid-follow-up "Wire sample push sending" --kind ship --repo sample >/dev/null \
    || fail "could not create dependent work fixture"
  tasks_in "$home" block sample-vapid-follow-up --by "$hold" >/dev/null \
    || fail "could not route dependent work behind the captain-action hold"
  if run_decisions "$home" resolve "$id" vapid --decision-file "$home/vapid-decision.txt" \
    --routed-to sample-vapid-follow-up > "$home/resolve-action.out" 2> "$home/resolve-action.err"; then
    fail "resolve closed a hold that was raised as a captain hands-on action"
  fi
  assert_contains "$(cat "$home/resolve-action.err")" "close it with attest" \
    "resolve did not name the recorded close path when refusing an action hold"
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: queued" "a refused resolve closed the action hold"

  # attest with no routed-to succeeds - a captain action frequently has nothing
  # else in the backlog waiting on it. Parentheses are ordinary in a console-click
  # attestation and must be accepted: the attestation is written into the hold
  # BODY, the same field resolve fills with arbitrary decision text.
  run_decisions "$home" attest "$id" vapid \
    --attestation "generated the keys (web-push CLI) and added them as repo secrets" >/dev/null \
    || fail "attest without routed-to failed"
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: done" "attested captain-action hold did not close"
  assert_contains "$show" "Attestation recorded by fm-decision-hold" "attested hold lost its attestation record"
  assert_contains "$show" "web-push CLI" "attest dropped the parenthesized attestation text"

  # Idempotent retry with the exact same attestation succeeds.
  run_decisions "$home" attest "$id" vapid \
    --attestation "generated the keys (web-push CLI) and added them as repo secrets" >/dev/null \
    || fail "identical attest retry was not idempotent"

  # A changed attestation on an already-closed hold is rejected.
  if run_decisions "$home" attest "$id" vapid --attestation "did something else entirely" \
    > "$home/drifted-attest.out" 2> "$home/drifted-attest.err"; then
    fail "attest retry accepted a different attestation text"
  fi
  pass "attest closes a captain-action hold with no routed work, and retries are idempotent but drift-rejecting"
}

# The non-negotiable decision-hold invariant: a captain DECISION stays the
# authoritative Captain's Call item until a durable decision is recorded and
# routed through resolve. attest is a lower-bar close path (a one-line
# attestation, no decision file, no mandatory routing), so it must never reach a
# decision hold - including a legacy hold raised before close paths were stamped,
# which is read as a decision precisely so the default is fail-safe.
test_attest_cannot_close_a_captain_decision_hold() {
  local home id hold show
  home=$(make_home attest-refuses-decision)
  id=sample-api-shape
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate sample API shape" --kind scout --repo sample --start >/dev/null \
    || fail "could not create origin backlog fixture"
  write_origin_meta "$home" "$id"
  printf 'needs-decision [key=api-shape]: REST or GraphQL for the sample API\n' > "$home/state/$id.status"
  printf '# Sample API shape\n\nThe captain must choose REST or GraphQL.\n' > "$home/data/$id/report.md"

  hold=$(run_decisions "$home" hold "$id" api-shape \
    --title "Choose the sample API shape" --reason "captain must choose REST or GraphQL" --repo sample) \
    || fail "could not register captain-decision hold"
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "Close path: resolve" "a default hold did not record the decision close path"

  if run_decisions "$home" attest "$id" api-shape --attestation "captain chose REST" \
    > "$home/attest-decision.out" 2> "$home/attest-decision.err"; then
    fail "attest closed a genuine captain decision hold"
  fi
  assert_contains "$(cat "$home/attest-decision.err")" "close it with resolve" \
    "attest did not name the recorded close path when refusing a decision hold"
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: queued" "a refused attest closed the decision hold"
  assert_contains "$show" "held: yes" "a refused attest released the decision hold"

  # Re-holding the same identity with the other close path is refused loudly, so
  # the recorded discriminator cannot be flipped after the fact.
  if run_decisions "$home" hold "$id" api-shape \
    --title "Choose the sample API shape" --reason "captain must choose REST or GraphQL" --repo sample \
    --close-with attest > "$home/rehold.out" 2> "$home/rehold.err"; then
    fail "hold silently converted a decision hold into an action hold"
  fi

  pass "attest cannot close a captain decision hold, and a recorded close path cannot be flipped"
}

test_attest_partial_failure_leaves_hold_open_and_retry_recovers() {
  local home id hold show
  home=$(make_home captain-action-partial-attest)
  id=sample-sentry-dsn
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Wire sample Sentry alerts" --kind scout --repo sample --start >/dev/null \
    || fail "could not create origin backlog fixture"
  write_origin_meta "$home" "$id"
  printf 'needs-captain-action [key=sentry-dsn]: create the Sentry project and add SAMPLE_SENTRY_DSN as a repo secret\n' \
    > "$home/state/$id.status"
  printf '# Sample Sentry alerts\n\n## Captain action\nCreate a Sentry project and add its DSN as SAMPLE_SENTRY_DSN.\n' \
    > "$home/data/$id/report.md"

  hold=$(run_decisions "$home" hold "$id" sentry-dsn \
    --title "Create the sample Sentry project" --reason "captain must create the project and store its DSN" --repo sample \
    --close-with attest) \
    || fail "could not register captain-action hold"

  tasks_in "$home" add sample-sentry-webhook "Wire the sample Sentry webhook" --kind ship --repo sample >/dev/null \
    || fail "could not create dependent work fixture"
  tasks_in "$home" block sample-sentry-webhook --by "$hold" >/dev/null \
    || fail "could not route dependent work behind the captain-action hold"

  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = unblock ] && [ "${2:-}" = sample-sentry-webhook ] \
  && [ ! -f "$FM_HOME/unblock-failed-once" ]; then
  : > "$FM_HOME/unblock-failed-once"
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"

  if run_decisions "$home" attest "$id" sentry-dsn --attestation "created the project and stored the DSN" \
    --routed-to sample-sentry-webhook > "$home/partial-attest.out" 2> "$home/partial-attest.err"; then
    fail "attest succeeded despite a failed dependency-edge clear"
  fi
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: queued" "a partial attest failure closed the hold"
  assert_contains "$show" "held: yes" "a partial attest failure released the hold"
  show=$(tasks_in "$home" show sample-sentry-webhook --full)
  assert_contains "$show" "blocked: yes" "a partial attest failure released the dependent before the hold recorded it"

  run_decisions "$home" attest "$id" sentry-dsn --attestation "created the project and stored the DSN" \
    --routed-to sample-sentry-webhook >/dev/null \
    || fail "could not resume and complete a partially-failed attest"
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: done" "resumed attest did not close the hold"
  show=$(tasks_in "$home" show sample-sentry-webhook --full)
  assert_contains "$show" "blocked: no" "resumed attest did not release the routed dependent"

  pass "attest fails safely on a partial dependency-edge failure and recovers cleanly on retry"
}

test_uninventoried_report_decision_refuses_completion

test_scout_teardown_always_requires_inventory_verification
test_structured_holds_survive_teardown_and_route_resolution
test_origin_slug_validation_precedes_path_construction
test_visual_review_uses_shared_completion_owner
test_none_inventory_and_resolved_prose_do_not_create_holds
test_terminal_single_owner_status_decision_does_not_block_empty_inventory
test_secondmate_hold_stays_in_authoritative_home
test_resolve_matches_quoted_blocked_by_edges
test_captain_action_hold_survives_origin_teardown
test_crew_completion_gate_discharges_a_signalled_captain_action
test_unhanded_captain_action_refuses_teardown_until_handed_off
test_close_paths_share_the_durable_text_byte_cap
test_attest_closes_captain_action_with_no_routed_work
test_attest_cannot_close_a_captain_decision_hold
test_attest_partial_failure_leaves_hold_open_and_retry_recovers
