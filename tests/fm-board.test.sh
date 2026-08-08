#!/usr/bin/env bash
# tests/fm-board.test.sh - the fleet status board's HTTP contract.
#
# Drives the REAL bin/fm-board.sh (which execs bin/fm-board.mjs) as a
# background process against a controlled fixture home, over real HTTP, with
# a stubbed tmux so fm-send.sh's answer path can be exercised without a real
# terminal session. Asserts through the network interface a browser actually
# uses - never by reading fm-board.mjs's source - matching this repo's rule
# that tests exercise behavior through an executable or public interface.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "skip: curl not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

BOARD_SH="$ROOT/bin/fm-board.sh"
TMP_ROOT=$(fm_test_tmproot fm-board)
BOARD_PID=
trap 'if [ -n "$BOARD_PID" ]; then kill "$BOARD_PID" 2>/dev/null || true; wait "$BOARD_PID" 2>/dev/null || true; fi; fm_test_cleanup || true' EXIT

# A stub tmux: an idle-looking empty pane for busy/current-state reads, and
# literal send-keys text logged for inspection - the same shape
# tests/fm-send-resolve-key.test.sh already established.
make_tmux_stub() {  # <dir> -> echoes fakebin dir
  local fb
  fb=$(fm_fakebin "$1")
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ] && [ -n "${FM_SEND_LOG:-}" ]; then
      printf '%s' "${1:-}" >> "$FM_SEND_LOG"
    fi
    exit 0 ;;
  has-session) exit 0 ;;
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '\xe2\x95\xad\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x95\xae\n\xe2\x94\x82    \xe2\x94\x82\n\xe2\x95\xb0\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x95\xaf\n'; exit 0 ;;
  list-windows) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  printf '%s\n' "$fb"
}

HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/projects"
cat > "$HOME_DIR/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = 10
EOF
cat > "$HOME_DIR/data/projects.md" <<'EOF'
# Projects

- board-fixture [no-mistakes] - the board test's own fixture project (added 2026-08-01)
  intent: once verified I can trust the board
- quiet-fixture [local-only] - a project with nothing currently running (added 2026-07-01)
EOF

FAKEBIN=$(make_tmux_stub "$TMP_ROOT")
export FM_SEND_LOG="$TMP_ROOT/send.log"
: > "$FM_SEND_LOG"

fm_write_meta "$HOME_DIR/state/board-task.meta" \
  "window=firstmate:fm-board-task" \
  "project=board-fixture" \
  "harness=claude" \
  "kind=ship" \
  "mode=no-mistakes" \
  "yolo=off" \
  "backend=tmux"
printf 'needs-decision [key=widget]: pick an approach for the fixture widget\n' > "$HOME_DIR/state/board-task.status"
(cd "$HOME_DIR" && tasks-axi add board-task "Board fixture task" --kind ship --repo board-fixture --start >/dev/null)
GEN=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-busy-event.sh" arm "$HOME_DIR/state" board-task)
FM_HOME="$HOME_DIR" "$ROOT/bin/fm-busy-event.sh" apply "$HOME_DIR/state" board-task idle --gen "$GEN" --source claude-hook --event stop >/dev/null

PORT=$((20000 + ($$ % 10000)))
PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" FM_BOARD_PORT="$PORT" FM_BOARD_BIND=127.0.0.1 \
  "$BOARD_SH" > "$TMP_ROOT/board.out" 2> "$TMP_ROOT/board.err" &
BOARD_PID=$!

BASE="http://127.0.0.1:$PORT"
ready=0
for _ in $(seq 1 100); do
  if curl -s -o /dev/null "$BASE/api/board?token=x" 2>/dev/null; then ready=1; break; fi
  sleep 0.1
done
[ "$ready" = 1 ] || fail "board never started listening on $PORT (see $TMP_ROOT/board.err)"

TOKEN=$(cat "$HOME_DIR/state/board-secret" 2>/dev/null) || fail "board never wrote state/board-secret"
[ -n "$TOKEN" ] || fail "board-secret was empty"

wait_for_board() {  # <jq-filter that must be truthy>
  local filter=$1 out
  for _ in $(seq 1 50); do
    out=$(curl -s "$BASE/api/board?token=$TOKEN") || true
    if printf '%s' "$out" | jq -e "$filter" >/dev/null 2>&1; then
      printf '%s' "$out"
      return 0
    fi
    sleep 0.2
  done
  printf '%s' "$out"
  return 1
}

test_auth_gates_reading() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/")
  [ "$code" = 401 ] || fail "GET / with no token must be 401, got $code"
  code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/board?token=wrong-secret")
  [ "$code" = 401 ] || fail "GET /api/board with a wrong token must be 401, got $code"
  code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/board?token=$TOKEN")
  [ "$code" = 200 ] || fail "GET /api/board with the real token must be 200, got $code"
  pass "nothing gets in without the login secret"
}

test_project_rows_include_dormant_and_intent() {
  local out
  out=$(wait_for_board '.projects | length == 2') \
    || fail "expected two project rows (registered + dormant): $out"
  printf '%s' "$out" | jq -e '
    (.projects[] | select(.name == "board-fixture") | .intent) == "once verified I can trust the board"
      and (.projects[] | select(.name == "quiet-fixture") | .dormant) == true
      and (.projects[] | select(.name == "quiet-fixture") | .summary) == "Nothing running"
  ' >/dev/null || fail "project rows must carry the registry intent and show a dormant project as Nothing running: $out"
  pass "project rows read the project registry, including a dormant project's intent"
}

test_question_answer_path_closes_the_real_record() {
  local out task_id key answer resp
  out=$(wait_for_board '.needsYou | length == 1')
  task_id=$(printf '%s' "$out" | jq -r '.needsYou[0].taskId')
  key=$(printf '%s' "$out" | jq -r '.needsYou[0].key')
  [ "$task_id" = "board-task" ] && [ "$key" = "widget" ] \
    || fail "expected the fixture's open question in needsYou: $out"

  answer="Use the simple widget approach"
  resp=$(curl -s -X POST "$BASE/api/answer?token=$TOKEN" -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg t "$task_id" --arg k "$key" --arg x "$answer" '{taskId:$t,key:$k,text:$x}')")
  printf '%s' "$resp" | jq -e '.sent == true' >/dev/null \
    || fail "the question answer must report sent:true: $resp"

  grep -q "resolved \[key=widget\]" "$HOME_DIR/state/board-task.status" \
    || fail "fm-send must have appended the real resolved[key=widget] line to the status file"
  [ "$(cat "$FM_SEND_LOG")" = "$answer" ] \
    || fail "the exact typed answer must reach the guarded command: got $(cat "$FM_SEND_LOG")"

  wait_for_board '.needsYou | length == 0' >/dev/null \
    || fail "the answered question must drop out of needsYou once the snapshot re-reads it"
  pass "the question answer path shells out to fm-send.sh and the real record closes"
}

test_failed_write_reports_honestly_without_internal_vocabulary() {
  local resp msg
  resp=$(curl -s -X POST "$BASE/api/answer?token=$TOKEN" -H 'Content-Type: application/json' \
    -d '{"taskId":"board-task","key":"widget","text":"already answered, must fail"}')
  printf '%s' "$resp" | jq -e '.sent == false' >/dev/null \
    || fail "re-answering an already-closed key must report sent:false: $resp"
  msg=$(printf '%s' "$resp" | jq -r '.message')
  [ -n "$msg" ] || fail "a failed write must carry a non-empty message"
  case "$msg" in
    *worktree*|*Worktree*|*harness*|*Harness*|*crewmate*|*teardown*)
      fail "a captain-facing failure message must not carry internal vocabulary: $msg" ;;
  esac
  pass "a failed write reports honestly with a captain-facing message"
}

test_auth_gates_reading
test_project_rows_include_dormant_and_intent
test_question_answer_path_closes_the_real_record
test_failed_write_reports_honestly_without_internal_vocabulary

echo "ALL TESTS PASSED"
