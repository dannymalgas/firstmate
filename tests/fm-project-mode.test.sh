#!/usr/bin/env bash
# tests/fm-project-mode.test.sh - registry parsing for fm-project-mode.sh,
# including the optional indented intent continuation line (header of
# bin/fm-project-mode.sh; docs/enhancements/01-fleet-status-board-spec.md #2.2;
# GitHub issue dannymalgas/firstmate#11).
#
# The parser matches only "$1==\"-\" && $2==<name>" on the registry line
# itself, so an indented intent line should be structurally invisible to it.
# This proves that empirically against the real script rather than by reading
# the awk block: a project entry with an intent line beneath it, and one
# without, must both resolve mode/yolo correctly, and the intent line's own
# text must never be mistaken for a registry entry.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MODE_SH="$ROOT/bin/fm-project-mode.sh"
TMP_ROOT=$(fm_test_tmproot fm-project-mode)
DATA="$TMP_ROOT/data"
mkdir -p "$DATA"

cat > "$DATA/projects.md" <<'EOF'
# Projects

- plain-project - a project with no bracket or intent line (added 2026-01-01)
- bracket-project [direct-PR +yolo] - a project with mode, yolo, and an intent line beneath it (added 2026-01-01)
  intent: once shipped, the captain can present the drill game
- after-intent [local-only] - registered right after another project's intent line (added 2026-01-01)
EOF

run_mode() {
  FM_DATA_OVERRIDE="$DATA" "$MODE_SH" "$1"
}

out=$(run_mode plain-project 2>/dev/null) || fail "plain-project: fm-project-mode.sh exited non-zero"
[ "$out" = "no-mistakes off" ] || fail "plain-project (no intent line): expected 'no-mistakes off', got '$out'"
pass "project entry with no intent line resolves mode and yolo correctly"

out=$(run_mode bracket-project 2>/dev/null) || fail "bracket-project: fm-project-mode.sh exited non-zero"
[ "$out" = "direct-PR on" ] || fail "bracket-project (with indented intent line beneath it): expected 'direct-PR on', got '$out'"
pass "project entry with an indented intent line beneath it still resolves mode and yolo correctly"

out=$(run_mode after-intent 2>/dev/null) || fail "after-intent: fm-project-mode.sh exited non-zero"
[ "$out" = "local-only off" ] || fail "after-intent (registered right after an intent line): expected 'local-only off', got '$out'"
pass "a project entry registered right after another project's intent line is unaffected"

err=$(run_mode 'intent:' 2>&1 >/dev/null) || true
case "$err" in
  *'"intent:" not in registry'*) : ;;
  *) fail "the indented intent line's own leading token ('intent:') was mistaken for a registry entry: $err" ;;
esac
pass "the intent line's own leading token is never mistaken for a project name"

echo "ALL TESTS PASSED"
