#!/usr/bin/env bash
# tests/fm-classify-lib-captain-action.test.sh - behavior tests for the
# needs-captain-action status verb bin/fm-classify-lib.sh added alongside
# needs-decision and blocked. Exercises the real fold through bin/fm-wake-drain.sh
# (the same OPEN DECISIONS surface tests/fm-wake-drain-open-decisions.test.sh
# covers for needs-decision/blocked) and the captain-relevant verb classifier
# directly, so these assert on real behavior, not on the fold's own source text.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
CLASSIFY_LIB="$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-classify-lib-captain-action-tests)

test_needs_captain_action_opens_and_surfaces_in_open_decisions() {
  local dir state out
  dir=$(make_case opens)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'needs-captain-action [key=railway-env]: set RAILWAY_TOKEN in the Railway console; steps in this PR body\n' > "$state/task1.status"
  printf 'working: continuing other work\n' >> "$state/task1.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on an open captain action"

  grep -F 'OPEN DECISIONS' "$out" >/dev/null || fail "an open captain action produced no OPEN DECISIONS section"
  grep -F 'task1' "$out" | grep -F '[key=railway-env]' | grep -F 'needs-captain-action' >/dev/null \
    || fail "the open captain action did not surface with its task, key, verb, and note"
  pass "needs-captain-action [key=...] opens a keyed entry that surfaces in OPEN DECISIONS"
}

test_needs_captain_action_closes_on_resolved() {
  local dir state out
  dir=$(make_case closes-resolved)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'needs-captain-action [key=railway-env]: set RAILWAY_TOKEN\n' > "$state/task2.status"
  printf 'resolved [key=railway-env]: captain set it\n' >> "$state/task2.status"
  printf 'done: shipped\n' >> "$state/task2.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after resolving a captain action"

  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "a resolved captain action still printed as open: $(cat "$out")"
  fi
  pass "an explicit resolved [key=X] closes a needs-captain-action the same way it closes a decision"
}

test_needs_captain_action_closes_on_captain_held_transfer() {
  local dir state out
  dir=$(make_case closes-captain-held)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'needs-captain-action [key=railway-env]: set RAILWAY_TOKEN\n' > "$state/task3.status"
  printf 'captain-held [key=railway-env]: tracked by task3-decision-railway-env\n' >> "$state/task3.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after a captain-held transfer"

  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "a durably-transferred captain action still printed as an open live-status decision: $(cat "$out")"
  fi
  pass "a captain-held transfer closes a needs-captain-action's live status copy, same as a decision"
}

test_needs_captain_action_does_not_close_a_needs_decision_with_a_different_key() {
  local dir state out
  dir=$(make_case distinct-from-decision)
  state="$dir/state"
  out="$dir/drain.out"
  # A needs-decision and a needs-captain-action opened under different keys on
  # the same task must both remain visible: the two verbs are structurally
  # identical in the fold (both open, both close on resolved/captain-held) but
  # are semantically distinct (a choice vs. a hands-on job) and must not be
  # confused or cross-close each other.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task4.status"
  printf 'needs-captain-action [key=railway-env]: set RAILWAY_TOKEN\n' >> "$state/task4.status"
  printf 'resolved [key=api-shape]: went with REST\n' >> "$state/task4.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on mixed decision/action keys"

  grep -F 'task4' "$out" | grep -F '[key=railway-env]' | grep -F 'needs-captain-action' >/dev/null \
    || fail "resolving an unrelated needs-decision key incorrectly closed the needs-captain-action"
  if grep -F '[key=api-shape]' "$out" >/dev/null; then
    fail "the resolved needs-decision incorrectly still shows as open: $(cat "$out")"
  fi
  pass "needs-decision and needs-captain-action under different keys open and close independently"
}

test_status_is_captain_relevant_classifies_needs_captain_action() {
  # shellcheck source=bin/fm-classify-lib.sh
  . "$CLASSIFY_LIB"
  status_is_captain_relevant 'needs-captain-action [key=x]: set the secret' \
    || fail "a keyed needs-captain-action line was not classified as captain-relevant"
  status_is_captain_relevant 'needs-captain-action: set the secret' \
    || fail "an unkeyed needs-captain-action line was not classified as captain-relevant"
  status_is_terminal_verb 'needs-captain-action [key=x]: set the secret' \
    || fail "needs-captain-action was not classified as a terminal captain verb"
  pass "status_is_captain_relevant and status_is_terminal_verb recognize needs-captain-action"
}

# --- regression: existing needs-decision/blocked/paused behavior is unchanged --

test_regression_needs_decision_still_opens_and_closes() {
  local dir state out
  dir=$(make_case regression-needs-decision)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task5.status"
  printf 'working: continuing\n' >> "$state/task5.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on a plain needs-decision"
  grep -F 'task5' "$out" | grep -F '[key=api-shape]' >/dev/null \
    || fail "a plain needs-decision no longer opens after the needs-captain-action change"

  printf 'resolved [key=api-shape]: went with REST\n' >> "$state/task5.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after resolving a plain needs-decision"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "a resolved plain needs-decision still shows open after the needs-captain-action change: $(cat "$out")"
  fi
  pass "needs-decision still opens and closes exactly as before"
}

test_regression_blocked_still_opens_and_closes() {
  local dir state out
  dir=$(make_case regression-blocked)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'blocked [key=creds]: waiting on credentials\n' > "$state/task6.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on a plain blocked"
  grep -F 'task6' "$out" | grep -F '[key=creds]' >/dev/null \
    || fail "a plain blocked no longer opens after the needs-captain-action change"

  printf 'resolved [key=creds]: credentials arrived\n' >> "$state/task6.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after resolving a plain blocked"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "a resolved plain blocked still shows open after the needs-captain-action change: $(cat "$out")"
  fi
  pass "blocked still opens and closes exactly as before"
}

test_regression_paused_is_still_excluded_from_captain_relevant() {
  # shellcheck source=bin/fm-classify-lib.sh
  . "$CLASSIFY_LIB"
  status_is_captain_relevant 'paused: waiting on upstream release' \
    && fail "paused: was incorrectly classified as captain-relevant after the needs-captain-action change"
  status_is_paused 'paused: waiting on upstream release' \
    || fail "paused: was no longer classified as the pause verb after the needs-captain-action change"
  pass "paused: remains excluded from captain-relevant, unchanged by the needs-captain-action addition"
}

test_needs_captain_action_opens_and_surfaces_in_open_decisions
test_needs_captain_action_closes_on_resolved
test_needs_captain_action_closes_on_captain_held_transfer
test_needs_captain_action_does_not_close_a_needs_decision_with_a_different_key
test_status_is_captain_relevant_classifies_needs_captain_action
test_regression_needs_decision_still_opens_and_closes
test_regression_blocked_still_opens_and_closes
test_regression_paused_is_still_excluded_from_captain_relevant
