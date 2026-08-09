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
# The pty test's board is deliberately NOT a child of this shell (it is its own
# session leader, orphaned when its harness exits), so it can only be killed by
# pid, never waited on. It is tracked separately so a mid-test failure still
# reaps it.
SEVERED_PID=
trap 'if [ -n "$BOARD_PID" ]; then kill "$BOARD_PID" 2>/dev/null || true; wait "$BOARD_PID" 2>/dev/null || true; fi; if [ -n "$SEVERED_PID" ]; then kill "$SEVERED_PID" 2>/dev/null || true; fi; fm_test_cleanup || true' EXIT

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

# Pins one half of what a closing terminal does: the SIGHUP disposition. Node
# resets SIGHUP to its default on startup unless something registers a
# listener, and this sends the real signal to the real process to prove it
# does not. The other half - the stdio the same event severs - cannot be
# reached this way (the board here writes to redirected files, not a pty), and
# is covered by test_survives_its_terminal_being_severed below.
test_survives_sighup() {
  kill -HUP "$BOARD_PID" 2>/dev/null || fail "could not deliver SIGHUP to the board process"
  sleep 0.3
  kill -0 "$BOARD_PID" 2>/dev/null \
    || fail "the board must not die from SIGHUP - closing its controlling terminal must not stop it"
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/board?token=$TOKEN")
  [ "$code" = 200 ] || fail "the board must keep serving after SIGHUP, got $code"
  pass "the board survives SIGHUP (closing its controlling terminal does not stop it)"
}

# The other half, and the only one that needs a real terminal: a closing
# window also invalidates every fd the process writes through, so the next
# write to stdout/stderr fails with EIO and, unhandled, takes the board down
# at some arbitrary later moment - looking alive right up until a captain
# tries to load the page. No `kill -HUP` can produce that; only a pty whose
# master is gone can, so this opens one, makes the board its session leader
# with the pty on fds 0/1/2, closes the master (exactly what a closed window
# does), then drives a write to the now-dead stderr through the board's own
# HTTP surface - a failing answer logs there - before asking over real HTTP
# whether the board is still serving.
write_pty_severance_harness() {  # <path>
  cat > "$1" <<'PY'
import os, pty, socket, sys, time

board_sh, port, home, fakebin = sys.argv[1:5]
port = int(port)

master, slave = pty.openpty()
pid = os.fork()
if pid == 0:
    os.setsid()
    os.close(master)
    try:
        import fcntl, termios
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
    except Exception:
        pass
    os.dup2(slave, 0)
    os.dup2(slave, 1)
    os.dup2(slave, 2)
    if slave > 2:
        os.close(slave)
    env = dict(os.environ)
    env["FM_HOME"] = home
    env["FM_BOARD_PORT"] = str(port)
    env["FM_BOARD_BIND"] = "127.0.0.1"
    env["PATH"] = fakebin + os.pathsep + env.get("PATH", "")
    os.execvpe("bash", ["bash", board_sh], env)
    os._exit(127)

os.close(slave)


def listening():
    s = socket.socket()
    s.settimeout(0.2)
    try:
        s.connect(("127.0.0.1", port))
        return True
    except OSError:
        return False
    finally:
        s.close()


up = False
for _ in range(200):
    if listening():
        up = True
        break
    time.sleep(0.1)

if not up:
    os.close(master)
    os.kill(pid, 9)
    os.waitpid(pid, 0)
    sys.stderr.write("the board never started listening on the pty\n")
    sys.exit(1)

# Closing the last master fd is the severance itself: the session leader gets
# SIGHUP and every fd still pointing at the slave starts failing with EIO.
os.close(master)
print(pid)
PY
}

test_survives_its_terminal_being_severed() {
  command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; return 0; }

  local home="$TMP_ROOT/severed-home" harness="$TMP_ROOT/sever-terminal.py"
  local port=$((30000 + ($$ % 10000)))
  mkdir -p "$home/state"
  write_pty_severance_harness "$harness"

  SEVERED_PID=$(python3 "$harness" "$BOARD_SH" "$port" "$home" "$FAKEBIN") \
    || fail "could not start the board on a real pty and sever its terminal"
  [ -n "$SEVERED_PID" ] || fail "the pty harness did not report the board's pid"

  local base="http://127.0.0.1:$port" token code
  token=$(cat "$home/state/board-secret" 2>/dev/null) \
    || fail "the board on the pty never wrote state/board-secret"
  [ -n "$token" ] || fail "the pty board's secret was empty"

  # A send to work that does not exist fails, and a failed guarded write is
  # logged to the board's process log - i.e. to the stderr the severance just
  # invalidated. This is the write that used to be fatal.
  curl -s -o /dev/null -m 20 -X POST -H 'Content-Type: application/json' \
    -d '{"taskId":"no-such-work","key":"nope","text":"anything"}' \
    "$base/api/answer?token=$token" || true

  kill -0 "$SEVERED_PID" 2>/dev/null \
    || fail "the board died writing to the terminal that was closed under it"
  code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "$base/api/board?token=$token")
  [ "$code" = 200 ] || fail "the board must keep serving after its terminal is severed, got ${code:-no response}"

  kill "$SEVERED_PID" 2>/dev/null || true
  SEVERED_PID=
  pass "the board keeps serving after its real controlling terminal is severed"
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

# The page refreshes itself every few seconds. That poll must never take a
# card the captain is part-way through with it: a half-typed answer, an open
# confirm step, or a failure message has to survive an arbitrary number of
# refreshes (spec 6.4 requires the typed text to still be on screen when a
# write fails). Only a real browser can prove that, so this drives the served
# page through Chrome's DevTools protocol and skips cleanly when Chrome is
# absent - the rest of the suite still covers the HTTP contract.
find_chrome() {
  local candidate
  for candidate in \
    "${FM_BOARD_TEST_CHROME:-}" \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
    "$(command -v google-chrome 2>/dev/null || true)" \
    "$(command -v chromium 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
  done
  return 1
}

write_page_driver() {  # <path>
  cat > "$1" <<'JS'
// Drives the real served board page in headless Chrome over the DevTools
// protocol: types into the first Needs-you card, blurs it, lets several
// self-refresh cycles pass, then reports what is still on screen.
import { spawn } from 'node:child_process';
import { existsSync, readFileSync, rmSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';

// Exit 97 means "this environment cannot run the check", never "the board is
// broken": the caller turns that into a skip. Only a genuine finding about the
// page itself exits with any other non-zero code.
const NO_ENVIRONMENT = 97;
const unsupported = (why) => { console.error(why); process.exit(NO_ENVIRONMENT); };

const [chromeBin, pageUrl, typedText, waitMsRaw, profileDir] = process.argv.slice(2);
const waitMs = Number(waitMsRaw);

const chrome = spawn(chromeBin, [
  '--headless=new', '--disable-gpu', '--no-sandbox', '--no-first-run',
  '--no-default-browser-check', '--disable-extensions', '--disable-sync',
  '--disable-background-networking', '--disable-features=Translate',
  '--user-data-dir=' + profileDir, '--remote-debugging-port=0', 'about:blank',
], { stdio: ['ignore', 'ignore', 'ignore'] });

const cleanup = () => {
  try { chrome.kill('SIGKILL'); } catch { /* already gone */ }
  try { rmSync(profileDir, { recursive: true, force: true }); } catch { /* best effort */ }
};
process.on('exit', cleanup);

let chromeExited = null;
chrome.on('error', (err) => { chromeExited = 'chrome could not be launched: ' + err.message; });
chrome.on('exit', (code) => { if (chromeExited === null) chromeExited = 'chrome exited early with code ' + code; });

const portFile = profileDir + '/DevToolsActivePort';
let wsUrl = null;
for (let i = 0; i < 200 && !wsUrl; i++) {
  await sleep(100);
  if (chromeExited) unsupported(chromeExited);
  if (!existsSync(portFile)) continue;
  const lines = readFileSync(portFile, 'utf8').split('\n');
  if (lines.length >= 2 && lines[0].trim()) wsUrl = 'ws://127.0.0.1:' + lines[0].trim() + lines[1].trim();
}
if (!wsUrl) unsupported('chrome never published a devtools endpoint');

const pending = new Map();
const pageErrors = [];
let nextId = 0;
let ws;
let sessionId;

// Everything up to the first page interaction is setup: a failure here is an
// environment gap, not a board regression, so it skips rather than fails.
try {
  ws = new WebSocket(wsUrl);
  ws.addEventListener('message', (event) => {
    const msg = JSON.parse(event.data);
    if (msg.method === 'Runtime.exceptionThrown') {
      pageErrors.push(msg.params?.exceptionDetails?.text || 'page exception');
    }
    if (msg.id && pending.has(msg.id)) { pending.get(msg.id)(msg); pending.delete(msg.id); }
  });
  await new Promise((resolve, reject) => {
    ws.addEventListener('open', resolve, { once: true });
    ws.addEventListener('error', () => reject(new Error('devtools websocket failed')), { once: true });
  });
} catch (err) {
  unsupported('could not reach the devtools endpoint: ' + err.message);
}

function call(method, params, session) {
  const id = ++nextId;
  return new Promise((resolve, reject) => {
    pending.set(id, (msg) => (msg.error ? reject(new Error(method + ': ' + JSON.stringify(msg.error))) : resolve(msg.result)));
    ws.send(JSON.stringify({ id, method, params: params || {}, sessionId: session }));
  });
}

try {
  const created = await call('Target.createTarget', { url: pageUrl });
  const attached = await call('Target.attachToTarget', { targetId: created.targetId, flatten: true });
  sessionId = attached.sessionId;
  await call('Runtime.enable', {}, sessionId);
} catch (err) {
  unsupported('could not drive a page in this chrome: ' + err.message);
}

// Losing the browser part-way through is still an environment gap, so every
// remaining devtools call routes through this: a transport that has gone away
// skips, and only a real answer about the page reaches an assertion.
async function evaluate(expression) {
  let r;
  try {
    r = await call('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true }, sessionId);
  } catch (err) {
    unsupported('lost the browser part-way through: ' + err.message);
  }
  if (r.exceptionDetails) throw new Error('evaluate: ' + (r.exceptionDetails.text || 'threw'));
  return r.result.value;
}

// Wait for the first Needs-you card's answer box to exist.
let ready = false;
for (let i = 0; i < 100 && !ready; i++) {
  await sleep(100);
  if (chromeExited) unsupported(chromeExited);
  ready = await evaluate('!!document.querySelector(\'textarea[data-role="answer"]\')');
}
if (!ready) { console.error('the page never rendered an answerable card'); process.exit(4); }

// Count the page's own self-refreshes so the assertion below cannot pass
// simply because no refresh happened during the wait.
await evaluate(`
  window.__boardRefreshes = 0;
  const original = window.fetch;
  window.fetch = function (input, init) {
    if (String(input).indexOf('/api/board') === 0) window.__boardRefreshes++;
    return original.call(this, input, init);
  };
  document.querySelector('textarea[data-role="answer"]').focus();
  true;
`);
try {
  await call('Input.insertText', { text: typedText }, sessionId);
} catch (err) {
  unsupported('lost the browser part-way through: ' + err.message);
}
// Blur, so what is being proven is the typed text itself surviving, not just
// a focused element being left alone.
await evaluate('document.activeElement.blur(); true');

await sleep(waitMs);

const result = await evaluate(`
  (function () {
    const ta = document.querySelector('textarea[data-role="answer"]');
    return JSON.stringify({
      text: ta ? ta.value : null,
      cards: document.querySelectorAll('.card').length,
      refreshes: window.__boardRefreshes,
    });
  })()
`);
// With the connection gone, neither path may leave the captain guessing: a
// send must land on an honest failure (never a permanent "Sending…") with the
// typed text untouched, and a failed read must say so while leaving the rest
// of the board standing.
const offline = await evaluate(`
  (async function () {
    const original = window.fetch;
    window.fetch = function () { return Promise.reject(new Error('offline')); };
    const card = document.querySelector('.card');
    const ta = card.querySelector('[data-role="answer"]');
    card.querySelector('[data-role="send"]').click();
    card.querySelector('[data-role="confirm"]').click();
    await new Promise((r) => setTimeout(r, 300));
    const status = card.querySelector('[data-role="status"]');
    const sendState = { text: status.textContent, cls: status.className, typed: ta.value };
    let threw = false;
    try { await refresh(); } catch (e) { threw = true; }
    window.fetch = original;
    return JSON.stringify({
      sendStatus: sendState.text,
      sendClass: sendState.cls,
      typedAfterSend: sendState.typed,
      refreshThrew: threw,
      banner: document.getElementById('banner').textContent,
      cardsAfterRefresh: document.querySelectorAll('.card').length,
    });
  })()
`);

// "Nothing needs you" is a claim about right now. A quiet fleet earns it; a
// page that has lost the board does not, and must not go on showing the one
// it earned a moment ago.
const reassurance = await evaluate(`
  (async function () {
    const el = document.getElementById('needsYou');
    el.innerHTML = '';
    const original = window.fetch;
    const quiet = { ok: true, refreshing: false, generatedAt: 'now', reasons: [], needsYou: [], projects: [], changed: [] };
    window.fetch = function () {
      return Promise.resolve(new Response(JSON.stringify(quiet), { status: 200, headers: { 'Content-Type': 'application/json' } }));
    };
    await refresh();
    const whileQuiet = el.textContent.trim();
    window.fetch = function () { return Promise.reject(new Error('offline')); };
    await refresh();
    const whileUnreachable = el.textContent.trim();
    window.fetch = original;
    return JSON.stringify({ whileQuiet: whileQuiet, whileUnreachable: whileUnreachable });
  })()
`);

const parsed = JSON.parse(result);
parsed.offline = JSON.parse(offline);
parsed.reassurance = JSON.parse(reassurance);
parsed.pageErrors = pageErrors;
process.stdout.write(JSON.stringify(parsed) + '\n');
process.exit(0);
JS
}

test_typed_answer_survives_the_page_refresh() {
  local chrome driver out typed rc
  chrome=$(find_chrome) || { echo "skip: no Chrome available for the live-page refresh check"; return 0; }
  # The driver speaks the devtools protocol over the global WebSocket, which
  # older node runtimes do not expose. An environment gap must never read as a
  # board regression, so it skips exactly like a missing Chrome.
  node -e 'process.exit(typeof WebSocket === "undefined" ? 1 : 0)' 2>/dev/null \
    || { echo "skip: this node has no global WebSocket for the live-page refresh check"; return 0; }
  driver="$TMP_ROOT/page-driver.mjs"
  write_page_driver "$driver"
  typed="A multi-sentence answer. It must still be here after the poll."
  # 9s spans at least two of the page's own 4s refresh cycles.
  out=$(node "$driver" "$chrome" "$BASE/?token=$TOKEN" "$typed" 9000 "$TMP_ROOT/chrome-profile" 2>"$TMP_ROOT/chrome.err")
  rc=$?
  if [ "$rc" = 97 ]; then
    echo "skip: headless Chrome could not be driven here ($(tr '\n' ' ' < "$TMP_ROOT/chrome.err"))"
    return 0
  fi
  [ "$rc" = 0 ] || fail "the headless page driver failed: $(cat "$TMP_ROOT/chrome.err")"
  printf '%s' "$out" | jq -e '.pageErrors | length == 0' >/dev/null \
    || fail "the board page raised a script error: $out"
  printf '%s' "$out" | jq -e '.refreshes >= 2' >/dev/null \
    || fail "fewer than two self-refresh cycles elapsed, so the check proves nothing: $out"
  printf '%s' "$out" | jq -e --arg t "$typed" '.text == $t' >/dev/null \
    || fail "the captain's typed answer was destroyed by the page refresh: $out"
  pass "typed text survives several of the page's own refresh cycles"

  printf '%s' "$out" | jq -e '
    (.offline.sendClass | test("fail"))
      and (.offline.sendStatus | length > 0)
      and ((.offline.sendStatus | test("Sending")) | not)
  ' >/dev/null || fail "a send with no connection must end on an honest failure, not a permanent Sending: $out"
  printf '%s' "$out" | jq -e --arg t "$typed" '.offline.typedAfterSend == $t' >/dev/null \
    || fail "a failed send must keep the captain's typed text on screen: $out"
  printf '%s' "$out" | jq -e '
    .offline.refreshThrew == false
      and (.offline.banner | length > 0)
      and .offline.cardsAfterRefresh >= 1
  ' >/dev/null || fail "a failed read must say so plainly and leave the rest of the board standing: $out"
  pass "a lost connection reports honestly on both the send and the read path"

  printf '%s' "$out" | jq -e '.reassurance.whileQuiet | test("Nothing needs you")' >/dev/null \
    || fail "a clean, empty read must still say Nothing needs you: $out"
  printf '%s' "$out" | jq -e '(.reassurance.whileUnreachable | test("Nothing needs you")) | not' >/dev/null \
    || fail "Nothing needs you must not survive a read the page could not complete: $out"
  pass "Nothing needs you is withheld the moment the board cannot be reached"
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
  # AGENTS.md section 9: no internal vocabulary reaches the captain, including
  # in error strings. The guarded command's own stderr carries all of this -
  # a state-file path, the task id, the OPEN DECISIONS listing, the resolve-key
  # flag - so a message that still contains any of it means raw stderr is being
  # forwarded to the screen rather than translated.
  case "$msg" in
    *worktree*|*Worktree*|*harness*|*Harness*|*crewmate*|*teardown*|\
    *state/*|*.status*|*board-task*|*resolve-key*|*"OPEN DECISIONS"*|*needs-decision*|\
    *fm-send*|*fm-decision-hold*|*error:*)
      fail "a captain-facing failure message must not carry internal vocabulary: $msg" ;;
  esac
  # The raw text is not discarded - it belongs on the board's own operator log.
  grep -q 'fm-board: answer path failed' "$TMP_ROOT/board.err" \
    || fail "the guarded command's real failure text must still be recorded in the board's own log"
  pass "a failed write reports honestly with a captain-facing message, raw detail to the operator log only"
}

# A hands-on job raised in the status stream, before firstmate has registered
# the durable hold that closes it. The board has no hold to offer a control
# against yet, but the captain IS being waited on, so the card has to occupy a
# Needs-you slot all the same: a project row reading "Needs you" while the
# section above it says "Nothing needs you" is the self-contradiction spec
# section 7 exists to prevent.
test_a_hands_on_job_occupies_a_slot_before_its_hold_exists() {
  local out
  printf 'needs-captain-action [key=deploy]: flip the deploy toggle in the console\n' \
    >> "$HOME_DIR/state/board-task.status"
  out=$(wait_for_board '.needsYou | length == 1') \
    || fail "a needs-captain-action line must put an item in needsYou: $out"
  printf '%s' "$out" | jq -e '
    .needsYou[0].kind == "pending-captain-action"
      and .needsYou[0].key == "deploy"
      and .needsYou[0].summary == "flip the deploy toggle in the console"
  ' >/dev/null || fail "the hands-on job must render as its own kind carrying its summary: $out"
  printf '%s' "$out" | jq -e '
    (.projects[] | select(.name == "board-fixture") | .summary) | test("Needs you")
  ' >/dev/null || fail "the project row must agree that this task needs the captain: $out"
  pass "a hands-on job raised before its hold exists still occupies a Needs-you slot"
}

# Live work the board cannot place in a project is never dropped: it gets a
# row of its own AND withholds the reassurance, so the gap is visible twice.
test_unplaceable_work_is_disclosed_not_dropped() {
  local out
  fm_write_meta "$HOME_DIR/state/stray-task.meta" \
    "window=firstmate:fm-stray-task" \
    "harness=claude" \
    "kind=ship" \
    "backend=tmux"
  out=$(wait_for_board '.projects | map(select(.name == "Unclassified work")) | length == 1') \
    || fail "work with no project must still get a row: $out"
  printf '%s' "$out" | jq -e '
    .ok == false and (.reasons | map(test("cannot tell which project")) | any)
  ' >/dev/null || fail "unplaceable work must also deny the reassurance with a plain reason: $out"
  rm -f "$HOME_DIR/state/stray-task.meta"
  pass "live work with no project is disclosed as a row and a reason, never dropped"
}

# Registering the durable hold does NOT close the status line that raised it -
# fm-decision-hold.sh writes the `captain-held` transfer line in `complete`,
# never in `hold` - so both records describe the same job for as long as that
# handoff is outstanding. Only the card that can actually close it belongs on
# the board; two rows for one job, one of them inert, is the board arguing with
# itself about whether the captain has anything to do.
test_the_durable_hold_card_replaces_the_placeholder() {
  local out
  FM_HOME="$HOME_DIR" PATH="$FAKEBIN:$PATH" "$ROOT/bin/fm-decision-hold.sh" hold board-task deploy \
    --title "Flip the deploy toggle" --reason "the console switch is captain-only" \
    --repo board-fixture --close-with attest >/dev/null \
    || fail "could not register the durable hold the board is meant to defer to"
  out=$(wait_for_board '[.needsYou[] | select(.kind == "job")] | length == 1') \
    || fail "the durable hold must produce the actionable hands-on job card: $out"
  printf '%s' "$out" | jq -e '
    ([.needsYou[] | select(.kind == "pending-captain-action")] | length) == 0
      and (.needsYou | length) == 1
  ' >/dev/null || fail "the placeholder must give way to the durable card, leaving exactly one row: $out"
  printf '%s' "$out" | jq -e '
    .needsYou[0].originId == "board-task" and .needsYou[0].decisionKey == "deploy"
  ' >/dev/null || fail "the surviving card must be the hold, addressed by origin and key: $out"
  pass "a registered hold replaces the placeholder instead of doubling it"
}

# The same one-item-one-row rule, for a decision rather than a hands-on job.
# A question that survives to the completion gate MUST have been registered as
# a durable hold (fm-decision-hold.sh's complete refuses any open needs-decision
# without one), and registering it does not close the status line, so both
# records are open together. Here BOTH cards would be actionable, and answering
# either leaves the other still asking - the captain answers once and the board
# carries on asking, which is worse than the inert duplicate.
test_a_held_decision_renders_once_not_twice() {
  local out
  printf 'needs-decision [key=api-shape]: pick the shape of the fixture API\n' \
    >> "$HOME_DIR/state/board-task.status"
  out=$(wait_for_board '[.needsYou[] | select(.key == "api-shape")] | length == 1') \
    || fail "an open needs-decision must produce a question card: $out"
  printf '%s' "$out" | jq -e '[.needsYou[] | select(.key == "api-shape")][0].kind == "question"' \
    >/dev/null || fail "before its hold exists the decision is answered through its task: $out"

  FM_HOME="$HOME_DIR" PATH="$FAKEBIN:$PATH" "$ROOT/bin/fm-decision-hold.sh" hold board-task api-shape \
    --title "Pick the fixture API shape" --reason "the call is the captain's to make" \
    --repo board-fixture --close-with resolve >/dev/null \
    || fail "could not register the durable hold for the decision"

  out=$(wait_for_board '[.needsYou[] | select(.decisionKey == "api-shape")] | length == 1') \
    || fail "the durable hold must produce the queued decision card: $out"
  printf '%s' "$out" | jq -e '
    ([.needsYou[] | select(.kind == "question" and .key == "api-shape")] | length) == 0
  ' >/dev/null || fail "one decision must never offer two Send buttons: $out"
  printf '%s' "$out" | jq -e '
    [.needsYou[] | select(.decisionKey == "api-shape")][0]
    | .kind == "decision" and .originId == "board-task"
  ' >/dev/null || fail "the surviving card must be the durable hold, addressed by origin and key: $out"
  pass "a decision with a durable hold renders as one row, not a question beside it"
}

test_auth_gates_reading
test_survives_sighup
test_survives_its_terminal_being_severed
test_project_rows_include_dormant_and_intent
test_typed_answer_survives_the_page_refresh
test_question_answer_path_closes_the_real_record
test_failed_write_reports_honestly_without_internal_vocabulary
test_a_hands_on_job_occupies_a_slot_before_its_hold_exists
test_the_durable_hold_card_replaces_the_placeholder
test_a_held_decision_renders_once_not_twice
test_unplaceable_work_is_disclosed_not_dropped

echo "ALL TESTS PASSED"
