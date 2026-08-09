#!/usr/bin/env node
// fm-board.mjs - the fleet status board's one process: watches this home's
// files, re-runs the canonical bin/fm-fleet-snapshot.sh --json, shapes it
// into the captain-facing board (docs/enhancements/01-fleet-status-board-spec.md),
// and serves the page. Node standard library only - no package.json, no
// npm install (spec section 6.1). Launched by bin/fm-board.sh, which owns
// argument parsing, FM_HOME resolution, and usage text; this file assumes a
// resolved FM_HOME and starts serving.
//
// Surviving the terminal it was started from is this file's job, not the
// wrapper's: closing that window both delivers SIGHUP and severs the fds this
// process writes through, and Node's defaults turn either one into a dead
// board. The lifecycle block beside server.listen() below owns both halves.
//
// This is a READER, not new plumbing: every fact on the board comes from
// bin/fm-fleet-snapshot.sh --json (schema fm-fleet-snapshot.v1). This file
// never reads a raw file under state/ or data/ itself - not even the
// backlog or project registry it renders - so it can never drift from the
// canonical contract those scripts already own. The one exception, by
// design rather than oversight, is watching FILE TIMESTAMPS (not content)
// under state/ and data/backlog.md to know when to re-run the snapshot
// (section 6.2); the snapshot itself remains the only reader of content.
//
// Captain-facing vocabulary is AGENTS.md section 9: the six words plus
// "Nothing needs you" / "Nothing running", never worker/task id/harness/
// pipeline-step/validation-state language. buildBoardView() below is the
// one place that translates the snapshot's internal state vocabulary into
// those words; nothing else should invent a captain-facing string.
//
// Every write shells out to the existing guarded command (section 6.3) and
// reports its actual exit code back to the caller - this file never
// reimplements what fm-send.sh or fm-decision-hold.sh enforce, and never
// claims success it did not observe (section 6.4). What it never does is
// FORWARD those commands' output: their stderr is operator-grade text full of
// state-file paths, task ids, and internal verbs that AGENTS.md section 9
// forbids on a captain-facing surface. The raw text goes to this process's
// own log (an operator surface); the screen gets a plain sentence from
// captainFailure() below saying what did not happen and what to do about it,
// so honesty and the vocabulary rule hold at the same time.
//
// Three structural gaps in today's canonical contract, all disclosed here
// rather than silently worked around with a bespoke reader:
//   - No per-decision timestamp exists anywhere in the schema (open
//     decisions carry only {key,verb,summary}; even a durable captain hold
//     carries only a day-granularity `since`). "Longest waiting first" and
//     "waiting time is shown" (spec 5.4) are therefore computed from each
//     item's underlying backlog record's `since` date - the coarsest
//     available honest signal, not the exact moment the question was
//     raised. Items with no resolvable `since` sort last, never fabricated
//     to the front.
//   - No structured multiple-choice options exist anywhere for a captain
//     decision - hold_reason/open-decision summaries are free prose with no
//     options[] array, and the prototype's tap-buttons were hand-mocked for
//     its one demo scenario, not sourced from a real field. Rather than
//     parsing free text into fake options (fragile, and risks misrepresenting
//     the actual decision), every question offers the free-text path only,
//     which is also the real path the captain used to answer the research
//     decision that unblocked this build. See the PR body for the full
//     writeup; a structured options field remains open follow-on work.
//   - No PR state exists anywhere in the schema either - a task carries only
//     pr:{url,source}, with no checks, review, or mergeable field - so the
//     board CANNOT know a PR is green. Spec 5.3.3 scopes its merge item to
//     "green and waiting for approval"; the only honest way to render that
//     with today's contract is to drop the green claim, so the card says it
//     is waiting for the captain's approval and states plainly that the
//     checks live on the PR itself, which they see the moment they open the
//     link. Plumbing a real green signal was considered and rejected: it
//     would be a per-PR network call inside a path that re-runs every few
//     seconds, which section 6.2 rules out (unlike the project registry,
//     which is a local file read). A snapshot-side PR-state field remains
//     open follow-on work.

import { createServer } from 'node:http';
import { watch as fsWatch, existsSync, mkdirSync, readFileSync, writeFileSync, unlinkSync, chmodSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { networkInterfaces, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

// ---------------------------------------------------------------------------
// Configuration - all resolved by bin/fm-board.sh and passed through the
// environment, matching the FM_*_OVERRIDE convention every other script uses.
// ---------------------------------------------------------------------------

// fileURLToPath, not URL.pathname: pathname is percent-encoded, so a checkout
// under a directory with a space in it would resolve every sibling script to a
// path that does not exist.
const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));
const FM_HOME = process.env.FM_HOME || process.cwd();
const STATE_DIR = process.env.FM_STATE_OVERRIDE || join(FM_HOME, 'state');
const DATA_DIR = process.env.FM_DATA_OVERRIDE || join(FM_HOME, 'data');
const SNAPSHOT_SH = join(SCRIPT_DIR, 'fm-fleet-snapshot.sh');
const SEND_SH = join(SCRIPT_DIR, 'fm-send.sh');
const HOLD_SH = join(SCRIPT_DIR, 'fm-decision-hold.sh');

// Every numeric knob is validated before it is used, matching
// validate_positive_bound in bin/fm-fleet-snapshot.sh. A silent NaN here is
// worse than a refusal: NaN would bind an arbitrary ephemeral port behind a
// printed URL that cannot work, and a NaN poll interval would permanently
// disable the stale-read check in degradedReasons (every comparison against
// NaN is false), quietly defeating spec section 7.
function requirePositiveInt(name, raw, fallback, max) {
  if (raw === undefined || raw === '') return fallback;
  const value = Number(raw);
  if (!Number.isInteger(value) || value <= 0 || (max !== undefined && value > max)) {
    const bound = max === undefined ? 'a positive integer' : `an integer between 1 and ${max}`;
    process.stderr.write(`fm-board: ${name} must be ${bound} (got "${raw}")\n`);
    process.exit(2);
  }
  return value;
}

const PORT = requirePositiveInt('FM_BOARD_PORT', process.env.FM_BOARD_PORT, 4756, 65535);
const BIND = process.env.FM_BOARD_BIND || '127.0.0.1';
// Anchored to the watcher's own FM_POLL default (docs/enhancements/01-fleet-status-board-spec.md 6.2).
const FALLBACK_POLL_MS = requirePositiveInt('FM_POLL', process.env.FM_POLL, 15) * 1000;
const DEBOUNCE_MS = requirePositiveInt('FM_BOARD_DEBOUNCE_MS', process.env.FM_BOARD_DEBOUNCE_MS, 1500);
// Grace above FALLBACK_POLL_MS so a read landing exactly at the poll boundary
// is not flagged stale by scheduling jitter alone.
const STALE_GRACE_MS = 5000;

const SCRATCH_DIR = process.env.TASKTMP || tmpdir();

// ---------------------------------------------------------------------------
// Login secret (section 6.6): generated once, persisted under this home's
// state dir so it survives a board restart - "opened once on the phone,
// remembered thereafter" needs the URL to keep working across restarts.
// ---------------------------------------------------------------------------

const SECRET_PATH = join(STATE_DIR, 'board-secret');

function loadOrCreateSecret() {
  if (!existsSync(STATE_DIR)) mkdirSync(STATE_DIR, { recursive: true });
  if (existsSync(SECRET_PATH)) {
    const existing = readFileSync(SECRET_PATH, 'utf8').trim();
    if (existing) return existing;
  }
  const secret = randomBytes(24).toString('base64url');
  writeFileSync(SECRET_PATH, secret + '\n', { mode: 0o600 });
  chmodSync(SECRET_PATH, 0o600);
  return secret;
}

const SECRET = loadOrCreateSecret();
const COOKIE_NAME = 'fm_board_token';

function parseCookies(header) {
  const out = {};
  if (!header) return out;
  for (const part of header.split(';')) {
    const idx = part.indexOf('=');
    if (idx === -1) continue;
    out[part.slice(0, idx).trim()] = decodeURIComponent(part.slice(idx + 1).trim());
  }
  return out;
}

function isAuthorized(req, url) {
  const cookies = parseCookies(req.headers.cookie);
  if (cookies[COOKIE_NAME] === SECRET) return true;
  return url.searchParams.get('token') === SECRET;
}

// ---------------------------------------------------------------------------
// Snapshot cache, watch, debounce, fallback poll (section 6.2).
// ---------------------------------------------------------------------------

const cache = {
  data: null,          // last SUCCESSFULLY parsed snapshot
  goodAtMs: null,       // when that successful read completed
  lastError: null,       // captain-facing sentence for the LAST attempt, if it failed
  lastAttemptOk: null,    // did the most recent attempt (good or bad) succeed?
  refreshing: false,
  measuredMs: null,      // wall-clock cost of the most recent snapshot run
};

// The board's own process log is an OPERATOR surface, not a captain-facing
// one, so the exact command output belongs here and nowhere else. Everything
// the page renders is written for the captain instead (AGENTS.md section 9).
function logOperator(context, detail) {
  const text = String(detail ?? '').replace(/\s*\n+\s*/g, ' | ').trim();
  if (!text) return;
  process.stderr.write(`fm-board: ${context}: ${text}\n`);
}

const SNAPSHOT_UNREACHABLE = 'The board could not read the fleet just now.';

let pendingRefresh = false;

function runSnapshot() {
  // A refresh is already in flight (the fallback poll and the file watch share
  // one cache). Remember that something changed and re-run once this one
  // lands, instead of dropping the request: a watch event that fires mid-run
  // would otherwise wait for the next fallback tick and quietly reduce section
  // 6.2's watch path to the coarse poll.
  if (cache.refreshing) { pendingRefresh = true; return; }
  cache.refreshing = true;
  const startedAt = Date.now();
  let settled = false;
  const finish = () => {
    if (settled) return;
    settled = true;
    cache.measuredMs = Date.now() - startedAt;
    cache.refreshing = false;
    if (pendingRefresh) {
      pendingRefresh = false;
      // Back through the SAME debounce a watch event uses, never straight into
      // another run: re-entering with no quiet interval chains full snapshots
      // back to back, which is precisely what section 6.2's debounce is for.
      // A burst that lands mid-run still collapses to one re-run, one debounce
      // interval after this one finished.
      scheduleRefresh();
    }
  };
  const child = spawn('bash', [SNAPSHOT_SH, '--json'], {
    env: { ...process.env, FM_HOME },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let stdout = '';
  let stderr = '';
  child.stdout.on('data', (chunk) => { stdout += chunk; });
  child.stderr.on('data', (chunk) => { stderr += chunk; });
  child.on('close', (code) => {
    if (settled) return;
    if (code === 0) {
      try {
        const parsed = JSON.parse(stdout);
        cache.data = parsed;
        cache.goodAtMs = Date.now();
        cache.lastAttemptOk = true;
        cache.lastError = null;
      } catch (err) {
        cache.lastAttemptOk = false;
        cache.lastError = SNAPSHOT_UNREACHABLE;
        logOperator('snapshot returned unparseable output', err.message);
      }
    } else {
      cache.lastAttemptOk = false;
      cache.lastError = SNAPSHOT_UNREACHABLE;
      logOperator(`snapshot exited ${code}`, stderr || '(no stderr)');
    }
    finish();
  });
  child.on('error', (err) => {
    if (settled) return;
    cache.lastAttemptOk = false;
    cache.lastError = SNAPSHOT_UNREACHABLE;
    logOperator('snapshot command could not start', err.message);
    finish();
  });
}

let debounceTimer = null;
function scheduleRefresh() {
  if (debounceTimer) clearTimeout(debounceTimer);
  debounceTimer = setTimeout(runSnapshot, DEBOUNCE_MS);
}

function watchPath(path, filter) {
  if (!existsSync(path)) return;
  try {
    fsWatch(path, { persistent: false }, (_eventType, filename) => {
      if (!filename || filter(filename)) scheduleRefresh();
    });
  } catch {
    // A watch that cannot be armed (e.g. an exotic filesystem) is not fatal -
    // the fallback poll below still keeps the board correct, just on a
    // coarser cadence.
  }
}

watchPath(STATE_DIR, (name) => /\.meta$|\.status$|\.busy-state$|^\.wake-queue$/.test(name));
watchPath(DATA_DIR, (name) => name === 'backlog.md');
setInterval(runSnapshot, FALLBACK_POLL_MS);
runSnapshot(); // prime the cache before the first request

// ---------------------------------------------------------------------------
// Shaping: snapshot JSON -> the board's captain-facing view (section 5).
// This is the ONLY place internal state vocabulary becomes the six words.
// ---------------------------------------------------------------------------

const SIX_WORDS = {
  NEEDS_YOU: 'Needs you',
  BUILDING: 'Building',
  CHECKING: 'Checking',
  WAITING: 'Waiting on something else',
  STOPPED: 'Stopped',
  LANDED: 'Landed',
  UNKNOWN: 'Can’t tell right now', // deliberately not one of the six (spec section 7)
};

function taskWord(task, needsYouTaskIds) {
  if (needsYouTaskIds.has(task.id)) return SIX_WORDS.NEEDS_YOU;
  const state = task.current_state?.state;
  const source = task.current_state?.source;
  if (state === 'working') return source === 'run-step' ? SIX_WORDS.CHECKING : SIX_WORDS.BUILDING;
  if (state === 'paused') return SIX_WORDS.WAITING;
  if (state === 'failed') return SIX_WORDS.STOPPED;
  if (state === 'parked') return SIX_WORDS.NEEDS_YOU; // parked always pairs with an open decision or hold
  // "Landed" means merged, and a merged task is torn down - it never appears
  // in tasks[] again, only in the What-changed strip below. A LIVE task
  // reading current_state "done" has finished being written but nothing has
  // shipped yet; "Checking" (written, awaiting or undergoing validation) is
  // the closer honest word, not a premature "nothing left to do here".
  if (state === 'done') return SIX_WORDS.CHECKING;
  return SIX_WORDS.UNKNOWN; // state === 'unknown', or anything not yet named
}

// A hold's close path is never inferred - it is read from its own body, in
// exactly the priority order bin/fm-decision-hold.sh's own hold_close_path
// uses. The two close-time records come FIRST because closing a hold REPLACES
// its body (close_captain_hold writes a fresh body with no --archive-body), so
// the creation-time "Close path: attest" stamp is gone from a closed hold and
// only the record it wrote is left to read. A hold carrying neither is a
// captain decision, matching that script's documented default.
function holdClosePath(bodyLines) {
  const body = (bodyLines || []).join('\n');
  if (body.includes('Attestation recorded by fm-decision-hold.')) return 'attest';
  if (body.includes('Resolution recorded by fm-decision-hold.')) return 'resolve';
  if (body.includes('Close path: attest')) return 'attest';
  return 'resolve';
}

function splitHoldId(id) {
  const marker = '-decision-';
  const at = id.indexOf(marker);
  if (at === -1) return null;
  return { originId: id.slice(0, at), key: id.slice(at + marker.length) };
}

// A backlog id is an internal identifier (AGENTS.md section 9 lists task ids
// among the terms that never reach the captain), so a record with no title
// gets a neutral placeholder rather than leaking its id onto the screen.
function captainTitle(title) {
  const text = (title || '').trim();
  return text || 'Untitled work';
}

// Extract the recorded decision/attestation text a Done hold's body carries
// (bin/fm-decision-hold.sh's close_captain_hold writes "Captain decision:" or
// "Captain attestation:" followed by the text, then a blank line and
// "Routed work:"). Best-effort: a hold whose body does not match this exact
// shape is simply omitted from "What changed", never guessed at.
function extractClosedText(bodyLines) {
  const lines = bodyLines || [];
  const startIdx = lines.findIndex((l) => l === 'Captain decision:' || l === 'Captain attestation:');
  if (startIdx === -1) return null;
  const rest = lines.slice(startIdx + 1);
  const endIdx = rest.indexOf('Routed work:');
  const text = (endIdx === -1 ? rest : rest.slice(0, endIdx)).join(' ').trim();
  return text || null;
}

function daysAgo(dateStr, generatedAt) {
  if (!dateStr) return null;
  const then = Date.parse(`${dateStr}T00:00:00Z`);
  if (Number.isNaN(then)) return null;
  // Whole calendar days, not a raw ms/86400000 round: `since` is day-granularity
  // only, so a task recorded this morning and read this evening must both read
  // "waiting since today", not drift to "1 day" purely from time-of-day.
  const now = new Date(Date.parse(generatedAt) || Date.now());
  const nowMidnight = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  return Math.max(0, Math.floor((nowMidnight - then) / 86400000));
}

function waitingLabel(dateStr, generatedAt) {
  const d = daysAgo(dateStr, generatedAt);
  if (d === null) return 'waiting time unknown';
  if (d === 0) return 'waiting since today';
  if (d === 1) return 'waiting 1 day';
  return `waiting ${d} days`;
}

function buildNeedsYou(snapshot, entitlement) {
  const items = [];
  const backlog = snapshot.backlog?.records || [];

  // 1. Durable captain holds that reached the queue (a decision or a
  // hands-on job) - answered without needing the originating task to still
  // be live (section 6.3, "Resolve a queued captain decision" / "Mark a
  // hands-on job done").
  //
  // These are built FIRST so step 2 can see which origin/key identities they
  // already cover: a hold and the status line that raised it are two records
  // of one item, and only the actionable card belongs on the board.
  const heldIdentities = new Set();
  const identity = (originId, key) => `${originId}\0${key}`;
  for (const record of backlog) {
    if (!record.captain_actionable) continue;
    const split = splitHoldId(record.id);
    if (!split) continue; // an unrecognized hold identity is skipped, never guessed at
    // A finished dependent keeps its blocked-by edge in the backlog forever,
    // but fm-decision-hold.sh refuses to route a decision to work that is
    // already done and writes nothing at all when it does. Offering only the
    // work still waiting is what the guarded command accepts.
    const routedTo = backlog
      .filter((r) => (r.blocked_by_ids || []).includes(record.id) && r.state !== 'done')
      .map((r) => ({ id: r.id, title: captainTitle(r.title) }));
    const closePath = holdClosePath(record.body_lines);
    heldIdentities.add(identity(split.originId, split.key));
    items.push({
      kind: closePath === 'attest' ? 'job' : 'decision',
      title: captainTitle(record.title),
      project: record.repo || null,
      originId: split.originId,
      decisionKey: split.key,
      reason: record.hold_reason || captainTitle(record.title),
      routedTo,
      since: record.since,
      waiting: waitingLabel(record.since, snapshot.generated),
    });
  }

  // 2. A live task's own open questions - answered directly through that
  // task, so it must still be live (present in tasks[]) to receive the
  // message (section 6.3, "Answer a question").
  //
  // Two rules govern this loop, and both are settled BEFORE any per-verb
  // branching, because both are properties of the board as a whole rather
  // than of any one card kind:
  //
  //   One item, one row. A status line and the durable hold raised from it
  //   are two records of the same thing. `hold` writes only to the backlog -
  //   the `captain-held` transfer line that closes the fold comes later, from
  //   `complete` (bin/fm-decision-hold.sh) - so from the moment a hold is
  //   registered until that line lands, both records are open at once. Step
  //   1's card is the one that can actually close the item, so it wins for
  //   EVERY verb: a duplicate question would put two Send buttons on one
  //   decision, where answering either leaves the other still asking.
  //
  //   Exhaustive handling. An open decision this code cannot turn into a card
  //   is the exact shape of bug section 7 exists to prevent: the task's own
  //   row reads "Needs you" while the Needs-you section, having quietly
  //   skipped it, is free to say "Nothing needs you". So an unrecognized verb
  //   denies the entitlement instead of falling through to nothing - a verb
  //   added to bin/fm-classify-lib.sh later degrades the board honestly.
  for (const task of snapshot.tasks || []) {
    for (const d of task.hints?.open_decisions || []) {
      if (heldIdentities.has(identity(task.id, d.key))) continue;
      const since = task.backlog?.since ?? null;
      const base = {
        title: captainTitle(task.backlog?.title),
        project: task.backlog?.repo || null,
        taskId: task.id,
        key: d.key,
        summary: d.summary,
        since,
        waiting: waitingLabel(since, snapshot.generated),
      };
      if (d.verb === 'needs-decision' || d.verb === 'blocked') {
        items.push({ kind: 'question', ...base });
      } else if (d.verb === 'needs-captain-action') {
        // No hold exists for this yet, so there is nothing to attest against:
        // the card carries NO control - a free-text send would misrepresent
        // what closes it, and an attest button would fail against a hold that
        // does not exist. It still occupies a Needs-you slot, which is the
        // point: the reassurance is withheld the ordinary way.
        items.push({ kind: 'pending-captain-action', ...base });
      } else {
        entitlement.deny(`There is something waiting on you in “${captainTitle(task.backlog?.title)}” that the board does not know how to show yet.`);
      }
    }
  }

  // 3. A PR still sitting in flight, waiting on the captain's approval -
  // shown as a link, never a button (section 5.3.3; out of scope section 3
  // forbids a merge control here). The card deliberately does NOT claim the
  // PR is green: pr:{url,source} is the whole of today's PR contract, with no
  // checks or mergeable field anywhere in the schema, so the card points at
  // the PR and says the checks are there - see the third structural gap in
  // this file's header.
  for (const task of snapshot.tasks || []) {
    if (!task.pr?.url) continue;
    // task.backlog IS this task's backlog record - the snapshot attaches it by
    // construction (bin/fm-fleet-snapshot.sh's backlog_by_id), so there is no
    // second index to build here.
    if (task.backlog?.state === 'done') continue; // already landed, not still waiting
    const since = task.backlog?.since ?? null;
    items.push({
      kind: 'merge',
      title: captainTitle(task.backlog?.title),
      project: task.backlog?.repo || null,
      prUrl: task.pr.url,
      since,
      waiting: waitingLabel(since, snapshot.generated),
    });
  }

  // Longest-waiting first (section 5.4). An item with no resolvable `since`
  // sorts last - never presented as though it were the oldest.
  items.sort((a, b) => {
    if (a.since === b.since) return 0;
    if (a.since == null) return 1;
    if (b.since == null) return -1;
    return a.since < b.since ? -1 : 1;
  });

  const needsYouTaskIds = new Set(items.filter((i) => i.taskId).map((i) => i.taskId));
  return { items, needsYouTaskIds };
}

// Live work whose backlog record names no project (no `repo:`, or no
// structured record at all) still has to appear somewhere: dropping it would
// leave the board silently short of real work while still free to say
// "Nothing needs you". It gets one shared, plainly-named row AND denies the
// entitlement, so the gap is visible twice - as a row and as a banner reason.
const UNCLASSIFIED_ROW = 'Unclassified work';

function buildProjectRows(snapshot, needsYouTaskIds, entitlement) {
  const registry = snapshot.project_registry;
  const byName = new Map();
  if (registry?.present) {
    for (const r of registry.records) {
      byName.set(r.name, {
        name: r.name,
        description: r.description,
        intent: r.intent,
        mode: r.mode,
        yolo: r.yolo,
        tasks: [],
      });
    }
  }
  // A project with live or backlogged work but no registry entry (or an
  // absent registry entirely) still gets a row - better to show it
  // unregistered than to hide real work (spec section 5.1's "always present").
  const ensure = (name) => {
    if (!byName.has(name)) {
      byName.set(name, { name, description: null, intent: null, mode: null, yolo: null, tasks: [], unregistered: true });
    }
    return byName.get(name);
  };

  for (const task of snapshot.tasks || []) {
    const title = captainTitle(task.backlog?.title);
    const name = task.backlog?.repo;
    if (!name) {
      entitlement.deny(`“${title}” is running, but the board cannot tell which project it belongs to.`);
    }
    const row = ensure(name || UNCLASSIFIED_ROW);
    row.tasks.push({
      id: task.id,
      title,
      word: taskWord(task, needsYouTaskIds),
    });
  }

  const rows = [...byName.values()].map((row) => {
    const dormant = row.tasks.length === 0;
    // The summary is also carried as its two parts, because on a phone the row
    // is too narrow to show all of it: the word is what the row exists to say
    // (spec 5.2), so the title is the half allowed to truncate, never the word.
    const lead = dormant
      ? 'Nothing running'
      : row.tasks.length === 1
        ? row.tasks[0].title
        : `${row.tasks.length} in progress`;
    const word = row.tasks.length === 1 ? row.tasks[0].word : null;
    return {
      name: row.name,
      description: row.description,
      intent: row.intent,
      unregistered: !!row.unregistered,
      dormant,
      summaryLead: lead,
      summaryWord: word,
      summary: word ? `${lead} — ${word}` : lead,
      tasks: row.tasks,
    };
  });
  rows.sort((a, b) => (a.dormant === b.dormant ? a.name.localeCompare(b.name) : a.dormant ? 1 : -1));
  return rows;
}

function buildChanged(snapshot) {
  // Structured rows only. The backlog parser preserves any free-form line under
  // "## Done" as an unstructured record with no title, kind, or completion
  // (bin/fm-fleet-snapshot.sh), so a hand-written note there would otherwise
  // render as a titleless " — Untitled work landed".
  const done = (snapshot.backlog?.records || []).filter((r) => r.state === 'done' && r.structured);
  done.sort((a, b) => (b.completion?.date || '').localeCompare(a.completion?.date || ''));
  return done.slice(0, 8).map((r) => {
    // Whether this record is a captain hold is answered by the snapshot's own
    // kind/hold_kind fields, never by its id: a perfectly ordinary task whose
    // id merely contains "-decision-" would otherwise lose its real title,
    // PR link, and date to a hold label it never earned. The id split stays,
    // but only to recover the origin/key of a record already known to be one.
    const isCaptainHold = r.kind === 'captain' && r.hold_kind === 'captain' && splitHoldId(r.id) !== null;
    if (isCaptainHold) {
      const closePath = holdClosePath(r.body_lines);
      const text = extractClosedText(r.body_lines);
      return {
        kind: closePath === 'attest' ? 'action-done' : 'decision-resolved',
        label: closePath === 'attest' ? 'A hands-on job was marked done' : 'A decision was made',
        detail: text,
        date: r.completion?.date || null,
      };
    }
    return {
      kind: 'landed',
      label: `${captainTitle(r.title)} landed`,
      // Only a PR URL is offered as something to tap. A report_path is a
      // repo-relative file path on the machine running the board, not a URL
      // this page can serve, so it is shown as plain text (spec 8.4 allows
      // naming a path, never offering it as the way to act) - the page gets
      // everything else over HTTP and never assumes a shared filesystem (8.2).
      link: r.pr_url || null,
      path: r.pr_url ? null : (r.report_path || null),
      date: r.completion?.date || null,
    };
  });
}

// The board's entitlement to say "Nothing needs you" (spec section 7).
//
// That sentence is a claim about the WHOLE read, so it cannot be decided at
// any single call site. Every shaping function below that drops, filters, or
// cannot classify something is handed this one accumulator and denies it
// there, next to the code that actually knows what went unshown. Three
// separate bugs have now been the same bug - a value quietly skipped in one
// function while another function, seeing an empty list, offered the
// reassurance - so there is exactly ONE reasons collection per view and the
// default for anything unhandled is to deny, never to fall through.
function createEntitlement() {
  const reasons = [];
  return {
    reasons,
    deny(reason) {
      if (!reasons.includes(reason)) reasons.push(reason);
    },
  };
}

// The read itself: did it succeed, is it current, and did it cover everything.
function noteReadFreshness(snapshot, now, entitlement) {
  if (!cache.lastAttemptOk) {
    entitlement.deny('The most recent attempt to reach the fleet did not succeed.');
  }
  if (cache.goodAtMs != null && now - cache.goodAtMs > FALLBACK_POLL_MS + STALE_GRACE_MS) {
    const ageMs = now - cache.goodAtMs;
    const label = ageMs < 60000
      ? `${Math.round(ageMs / 1000)} seconds`
      : `${Math.round(ageMs / 60000)} minute${Math.round(ageMs / 60000) === 1 ? '' : 's'}`;
    entitlement.deny(`Couldn’t reach the fleet ${label} ago — showing the last good read.`);
  }
  const anyUnknown = (snapshot.tasks || []).some((t) => t.current_state?.state === 'unknown');
  if (anyUnknown) entitlement.deny('One project’s status is unclear right now.');
  const unreadableHomes = snapshot.secondmate_landed?.unreadable?.length || 0;
  if (unreadableHomes > 0) entitlement.deny('A linked home could not be reached.');
}

function buildBoardView() {
  const now = Date.now();
  const entitlement = createEntitlement();
  if (!cache.data) {
    entitlement.deny(cache.lastAttemptOk === false
      ? `${cache.lastError} It has not managed a first read yet, so there is nothing to show.`
      : 'The board has not finished its first read yet.');
    return {
      ok: false,
      generatedAt: null,
      ageMs: null,
      refreshing: cache.refreshing,
      reasons: entitlement.reasons,
      needsYou: [],
      projects: [],
      changed: [],
      measuredMs: cache.measuredMs,
    };
  }
  const snapshot = cache.data;
  noteReadFreshness(snapshot, now, entitlement);
  const { items, needsYouTaskIds } = buildNeedsYou(snapshot, entitlement);
  const projects = buildProjectRows(snapshot, needsYouTaskIds, entitlement);
  const changed = buildChanged(snapshot);
  return {
    ok: entitlement.reasons.length === 0,
    generatedAt: snapshot.generated,
    ageMs: cache.goodAtMs != null ? now - cache.goodAtMs : null,
    refreshing: cache.refreshing,
    reasons: entitlement.reasons,
    needsYou: items,
    projects,
    changed,
    measuredMs: cache.measuredMs,
  };
}

// ---------------------------------------------------------------------------
// Write paths (section 6.3) - each shells out to the existing guarded
// command and reports its real result (section 6.4). No shell interpolation
// anywhere: every child process is spawned with an argv array.
// ---------------------------------------------------------------------------

function collapseToOneLine(text) {
  return String(text).replace(/\s*\n+\s*/g, ' / ').trim();
}

function runGuarded(cmd, args) {
  return new Promise((resolve) => {
    const child = spawn(cmd, args, { env: { ...process.env, FM_HOME }, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (c) => { stdout += c; });
    child.stderr.on('data', (c) => { stderr += c; });
    child.on('close', (code) => resolve({ ok: code === 0, code, stdout: stdout.trim(), stderr: stderr.trim() }));
    child.on('error', (err) => resolve({ ok: false, code: null, stdout: '', stderr: err.message }));
  });
}

// NOTHING a guarded command prints is fit for the captain's screen. Both
// fm-send.sh and fm-decision-hold.sh write for an operator: state-file paths,
// task ids, backend names, internal verbs, plus firstmate's own supervision
// banner (worktree-tangle / stale-watcher wording) which fm-send.sh emits
// ahead of its own result line. AGENTS.md section 9 forbids every one of
// those on this surface, so no stderr text - not the blob, not its last line -
// is ever forwarded.
//
// Instead the raw text goes to the board's own process log (an operator
// surface, so section 6.4's honesty is preserved in full) and the screen gets
// one plain sentence: what did not happen, and what the captain can do about
// it. Each bucket is matched against the exact wording those two scripts
// produce for that outcome, never a loose keyword: a bucket that is too broad
// is worse than no bucket at all, because the reassuring sentences below would
// then be told to the captain about a hard failure that recorded nothing.
// Anything unrecognized falls through to the honest generic sentence.
const FAILURE_BUCKETS = [
  {
    // The only two shapes that genuinely mean "this was settled elsewhere".
    // Deliberately NOT a general "already ..." match: fm-decision-hold.sh also
    // refuses with "routed task <id> is already done", which is a hard failure
    // that wrote nothing and must never read as success.
    test: /no open decision or blocker with that key|already closed, mistyped, or transferred|already durably resolved/i,
    say: 'This one is already settled — it must have been answered somewhere else. It should drop off the board on the next refresh.',
  },
  {
    test: /but decision key|was delivered to|do not resend|delivery unconfirmed|delivery to .* is unknown|may be unknown/i,
    say: 'It reached the work, but the board could not confirm it was recorded. Do not send it again — it needs a closer look first.',
  },
  {
    test: /not sent to|not submitted to|is not resolvable|no metadata for|no backend target|is not a live/i,
    say: 'That work is not reachable right now, so there was nowhere to send this. Try again once it is running again.',
  },
  {
    test: /timed out|timeout/i,
    say: 'This took too long to go through and was not recorded. Try again in a moment.',
  },
];

function captainFailure(result, context, subject) {
  logOperator(context, result.stderr || `exited ${result.code}`);
  const stderr = result.stderr || '';
  for (const bucket of FAILURE_BUCKETS) {
    if (bucket.test.test(stderr)) return bucket.say;
  }
  return `${subject} did not go through. Nothing on the board has changed — try again in a moment.`;
}

async function answerQuestion(body) {
  const { taskId, key, text } = body;
  if (!taskId || !key || !text) {
    return { sent: false, message: 'The board is missing something it needs to send this. Refresh and try again.' };
  }
  const oneLine = collapseToOneLine(text);
  const result = await runGuarded('bash', [SEND_SH, taskId, '--resolve-key', key, oneLine]);
  return { sent: result.ok, message: result.ok ? 'Sent.' : captainFailure(result, 'answer path failed', 'Your answer') };
}

async function resolveDecision(body) {
  const { originId, key, text, routedTo } = body;
  if (Array.isArray(routedTo) && routedTo.length === 0) {
    // Not a refreshable problem: a decision has to be routed to work that is
    // still waiting on it, and there is none. Deliberately says only that -
    // whether work was routed here and has since finished, or none was ever
    // routed, is not something the board can tell apart, so it names neither.
    return {
      sent: false,
      message: 'There is no work waiting on this decision for the board to route it to, so it cannot be closed from here.',
    };
  }
  if (!originId || !key || !text || !Array.isArray(routedTo)) {
    return { sent: false, message: 'The board is missing something it needs to record this. Refresh and try again.' };
  }
  if (!existsSync(SCRATCH_DIR)) mkdirSync(SCRATCH_DIR, { recursive: true });
  const filePath = join(SCRATCH_DIR, `fm-board-decision-${process.pid}-${Date.now()}.txt`);
  writeFileSync(filePath, text, { mode: 0o600 });
  try {
    const args = [HOLD_SH, 'resolve', originId, key, '--decision-file', filePath];
    for (const id of routedTo) args.push('--routed-to', id);
    const result = await runGuarded('bash', args);
    return { sent: result.ok, message: result.ok ? 'Recorded.' : captainFailure(result, 'decision path failed', 'Your decision') };
  } finally {
    try { unlinkSync(filePath); } catch { /* best-effort scratch cleanup */ }
  }
}

async function attestJob(body) {
  const { originId, key, text, routedTo } = body;
  if (!originId || !key || !text) {
    return { sent: false, message: 'The board is missing something it needs to record this. Refresh and try again.' };
  }
  const args = [HOLD_SH, 'attest', originId, key, '--attestation', collapseToOneLine(text)];
  for (const id of routedTo || []) args.push('--routed-to', id);
  const result = await runGuarded('bash', args);
  return { sent: result.ok, message: result.ok ? 'Recorded.' : captainFailure(result, 'hands-on job path failed', 'Marking this done') };
}

// ---------------------------------------------------------------------------
// HTTP server.
// ---------------------------------------------------------------------------

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let data = '';
    req.on('data', (c) => { data += c; if (data.length > 1_000_000) req.destroy(); });
    req.on('end', () => {
      try { resolve(data ? JSON.parse(data) : {}); } catch (err) { reject(err); }
    });
    req.on('error', reject);
  });
}

function sendJson(res, status, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': Buffer.byteLength(body) });
  res.end(body);
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);

  if (!isAuthorized(req, url)) {
    sendJson(res, 401, { error: 'Not authorized.' });
    return;
  }
  // A valid ?token= mints the remembered cookie so the bare URL keeps
  // working after the first open (section 6.6).
  if (url.searchParams.get('token') === SECRET) {
    res.setHeader('Set-Cookie', `${COOKIE_NAME}=${SECRET}; Max-Age=31536000; Path=/; HttpOnly; SameSite=Lax`);
  }

  if (req.method === 'GET' && url.pathname === '/') {
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    res.end(PAGE_HTML);
    return;
  }
  if (req.method === 'GET' && url.pathname === '/api/board') {
    sendJson(res, 200, buildBoardView());
    return;
  }
  if (req.method === 'POST' && url.pathname === '/api/answer') {
    try { sendJson(res, 200, await answerQuestion(await readJsonBody(req))); }
    catch { sendJson(res, 400, { sent: false, message: 'The board could not read that. Refresh and try again.' }); }
    return;
  }
  if (req.method === 'POST' && url.pathname === '/api/decide') {
    try { sendJson(res, 200, await resolveDecision(await readJsonBody(req))); }
    catch { sendJson(res, 400, { sent: false, message: 'The board could not read that. Refresh and try again.' }); }
    return;
  }
  if (req.method === 'POST' && url.pathname === '/api/attest') {
    try { sendJson(res, 200, await attestJob(await readJsonBody(req))); }
    catch { sendJson(res, 400, { sent: false, message: 'The board could not read that. Refresh and try again.' }); }
    return;
  }
  res.writeHead(404, { 'Content-Type': 'text/plain' });
  res.end('Not found.');
});

function firstLanAddress() {
  const ifaces = networkInterfaces();
  for (const name of Object.keys(ifaces)) {
    for (const addr of ifaces[name] || []) {
      if (addr.family === 'IPv4' && !addr.internal) return addr.address;
    }
  }
  return null;
}

// Without this the start command dies on an uncaught Node stack trace - the
// only feedback the captain gets from the documented entry point, and full of
// exactly the internal vocabulary AGENTS.md section 9 keeps off this surface.
// The likeliest cause by far is a board already running from an earlier
// session (section 6.5: it outlives any one session, so that is the steady
// state, not an error), which deserves a sentence saying so.
server.on('error', (err) => {
  const say = err.code === 'EADDRINUSE'
    ? `Something is already using port ${PORT}. If the board is already running, open it there; otherwise pick another port with --port.`
    : (err.code === 'EACCES'
      ? `This machine would not let the board use port ${PORT}. Pick a port above 1024 with --port.`
      : (err.code === 'EADDRNOTAVAIL' || err.code === 'EINVAL'
        ? `The board cannot listen on ${BIND}. Check the address given to --bind.`
        : 'The board could not start listening.'));
  logOperator('listen failed', `${err.code || 'error'}: ${err.message}`);
  process.stderr.write(`${say}\n`);
  process.exit(1);
});

server.listen(PORT, BIND, () => {
  const host = (BIND === '0.0.0.0' || BIND === '::') ? (firstLanAddress() || BIND) : BIND;
  const url = `http://${host}:${PORT}/?token=${SECRET}`;
  process.stdout.write(`Fleet status board is up.\nOpen: ${url}\n`);
  if (BIND === '0.0.0.0' || BIND === '::') {
    process.stdout.write(`(bound on all interfaces; the URL above uses this machine's LAN address)\n`);
  }
});

process.on('SIGINT', () => { server.close(() => process.exit(0)); });
process.on('SIGTERM', () => { server.close(() => process.exit(0)); });
// Registering ANY listener is what matters here, not what it does: with none,
// Node resets SIGHUP to its default disposition on startup and the process
// dies the instant its controlling terminal goes away (closing the window,
// not just Ctrl-C) - confirmed to happen even under `nohup`, because Node's
// own startup resets the disposition regardless of what the launching shell
// inherited. A deliberate stop still goes through SIGINT/SIGTERM above.
process.on('SIGHUP', () => {});
// The same event that delivers that SIGHUP also severs fd 1/2: every later
// write to the dead terminal fails with EIO, and an unhandled stream 'error'
// takes the process down (the first failing snapshot or guarded write is
// enough - logOperator writes to stderr). That is WORSE than the original
// bug, because a process killed at some arbitrary later moment - or left
// frozen with a stalled event loop - still looks alive to every check the
// captain would make. Ignoring the write keeps the board serving; the
// operator log is a nice-to-have once nothing is reading it anyway.
process.stdout.on('error', () => {});
process.stderr.on('error', () => {});

// ---------------------------------------------------------------------------
// The page. Inline CSS/JS, phone-first, theme-aware. Everything the page
// renders comes from GET /api/board over plain HTTP - the page never
// assumes it shares a filesystem with the server (spec section 8.2).
// ---------------------------------------------------------------------------

// A plain (non-raw) template literal: the \` and \${ escapes inside the
// embedded client-side <script> below must be COOKED into single ` and $
// characters so the browser receives real template literals of its own -
// String.raw would instead ship the literal two-character escape sequences
// verbatim, which is exactly the bug this comment is here to stop someone
// from "fixing" back in.
const PAGE_HTML = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Fleet status</title>
<style>
:root {
  --bg: #f6f7f8; --card: #ffffff; --ink: #1b1f23; --muted: #6b7280;
  --line: #e2e5e9; --accent: #b45309; --accent-bg: #fff7ed; --good: #15803d;
  --stop: #b91c1c; --wait: #6b7280; --link: #1d4ed8;
}
@media (prefers-color-scheme: dark) {
  :root { --bg: #14161a; --card: #1c1f24; --ink: #eceef1; --muted: #9aa4b2;
    --line: #2b2f36; --accent: #f0b429; --accent-bg: #2a2312; --good: #4ade80;
    --stop: #f87171; --wait: #9aa4b2; --link: #7dabff; }
}
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--ink); font: 16px/1.45 -apple-system, system-ui, sans-serif; }
.wrap { max-width: 720px; margin: 0 auto; padding: 12px 14px 60px; }
h1 { font-size: 1.05rem; font-weight: 600; margin: 4px 0 14px; color: var(--muted); }
h2 { font-size: 1.15rem; margin: 22px 0 10px; }
.banner { background: var(--accent-bg); color: var(--accent); border-radius: 10px; padding: 10px 12px; margin-bottom: 12px; font-size: 0.92rem; }
.empty { color: var(--good); font-weight: 600; font-size: 1.1rem; padding: 14px 4px; }
.card { background: var(--card); border: 1px solid var(--line); border-radius: 12px; padding: 14px; margin-bottom: 12px; }
.card .kind { font-size: 0.78rem; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); }
.card .title { font-weight: 600; font-size: 1.02rem; margin: 2px 0 6px; }
.card .waiting { font-size: 0.82rem; color: var(--wait); margin-bottom: 8px; }
.card .reason { margin-bottom: 10px; white-space: pre-wrap; }
.row { display: flex; gap: 8px; flex-wrap: wrap; margin-top: 8px; }
button, .btn { font: inherit; border: 1px solid var(--line); background: var(--card); color: var(--ink);
  border-radius: 8px; padding: 10px 14px; cursor: pointer; min-height: 44px; }
button.primary { background: var(--link); border-color: var(--link); color: #fff; }
button.danger { background: var(--stop); border-color: var(--stop); color: #fff; }
a.btn { display: inline-flex; align-items: center; text-decoration: none; }
textarea { width: 100%; min-height: 72px; font: inherit; border: 1px solid var(--line); border-radius: 8px;
  padding: 10px; background: var(--bg); color: var(--ink); margin-top: 8px; }
.projrow { display: flex; justify-content: space-between; align-items: baseline; padding: 10px 4px; border-bottom: 1px solid var(--line); gap: 10px; }
.projrow.dormant { opacity: 0.55; }
/* Phone width is a day-one target, and at 390px a long one-task summary would
   otherwise take whatever width it wants and starve this column, wrapping the
   project's own name mid-word. The name/intent column takes the flexible half
   and the summary is capped, so both stay readable. */
.projrow .info { flex: 1; min-width: 0; }
.projrow .name { font-weight: 600; }
.projrow .intent { color: var(--muted); font-size: 0.85rem; display: block; }
.projrow .summary { font-size: 0.9rem; text-align: right; white-space: nowrap;
  flex: 0 1 auto; min-width: 0; max-width: 55%; display: flex; justify-content: flex-end; overflow: hidden; }
/* Whatever room is short comes out of the title; the six-word status never
   shrinks and never ellipsizes away. */
.projrow .summary .what { flex: 0 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; }
.projrow .summary .word { flex: 0 0 auto; margin-left: 0.35em; }
.projrow .summary .word::before { content: '—'; margin-right: 0.35em; }
/* At phone width the two columns cannot both be read, so the summary takes its
   own line under the name rather than being squeezed down to an ellipsis. */
@media (max-width: 520px) {
  .projrow { flex-wrap: wrap; }
  .projrow .info { flex-basis: 100%; }
  .projrow .summary { flex-basis: 100%; max-width: 100%; justify-content: flex-start; text-align: left; }
}
.word-Needs.you { color: var(--accent); font-weight: 600; }
.strip { font-size: 0.88rem; color: var(--muted); }
.strip div { padding: 4px 0; border-bottom: 1px dashed var(--line); }
.confirm { border: 1px dashed var(--accent); border-radius: 8px; padding: 10px; margin-top: 8px; background: var(--accent-bg); }
.status-msg { font-size: 0.85rem; margin-top: 6px; }
.status-msg.fail { color: var(--stop); }
.status-msg.ok { color: var(--good); }
.status-msg.pending { color: var(--muted); }
.stale-note { font-size: 0.78rem; color: var(--muted); margin-top: 2px; }
</style>
</head>
<body>
<div class="wrap">
  <h1 id="freshness">Loading…</h1>
  <div id="banner"></div>
  <h2>Needs you</h2>
  <div id="needsYou"></div>
  <h2>Projects</h2>
  <div id="projects"></div>
  <h2>What changed</h2>
  <div id="changed" class="strip"></div>
</div>
<script>
function esc(s) { return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }

var SIGNED_OUT = 'This device is no longer signed in, so nothing can be sent. Open the board again from the link you were given.';
var UNREACHABLE = 'The board could not be reached, so this did not go through. Try again in a moment.';

// Always resolves to a {sent, message} shape, whatever comes back. A dropped
// connection, a non-200 reply, or a body that is not the JSON this page
// expects must all end as an honest failure the caller can show - never a
// rejection left to escape into a click handler, which would strand the card
// on "Sending…" with no word to the captain either way.
async function postJson(path, body) {
  let response;
  try {
    response = await fetch(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
  } catch (err) {
    return { sent: false, message: UNREACHABLE };
  }
  let data = null;
  try { data = await response.json(); } catch (err) { data = null; }
  if (response.status === 401) return { sent: false, message: SIGNED_OUT };
  if (!response.ok || !data || typeof data.sent !== 'boolean') {
    return { sent: false, message: (data && data.message) || UNREACHABLE };
  }
  return data;
}

// A card the captain is part-way through belongs to that interaction, not to
// the background refresh. The poll below runs every few seconds; blowing the
// section away each time would erase a half-typed answer, an open confirm
// step, and the honest failure message that must stay on screen WITH the
// typed text (spec 6.4). So each card carries a stable identity, and a card
// that is being used is updated around rather than replaced - and never even
// detached, since detaching alone drops focus and closes a phone keyboard.
function cardKey(item) {
  if (item.kind === 'question') return 'q|' + item.taskId + '|' + item.key;
  if (item.kind === 'pending-captain-action') return 'p|' + item.taskId + '|' + item.key;
  if (item.kind === 'merge') return 'm|' + (item.prUrl || item.title);
  return item.kind + '|' + item.originId + '|' + item.decisionKey;
}

function cardBusy(card) {
  if (!card || card.dataset.settled === '1') return false;
  if (card.querySelector('.confirm')) return true;         // mid-confirm
  if (card.contains(document.activeElement)) return true;  // typing right now
  const ta = card.querySelector('[data-role="answer"]');
  if (ta && ta.value !== '') return true;                  // typed, not yet sent
  const st = card.querySelector('[data-role="status"]');
  if (st && (st.classList.contains('fail') || st.classList.contains('pending'))) return true;
  return false;
}

// Busy, or already sent successfully: either way its contents are the
// captain's, not the poll's. A settled card keeps its confirmation on screen
// until the underlying item actually leaves the list.
function cardOwned(card) {
  return cardBusy(card) || card.dataset.settled === '1';
}

function renderNeedsYou(items, ok) {
  const el = document.getElementById('needsYou');
  // "Nothing needs you" is a reassurance, not a fact about an empty array -
  // spec section 7 permits it ONLY on a fresh, complete read. An empty list
  // during a degraded read says nothing at all here; the banner above already
  // states plainly what is not known.
  const emptyHtml = ok ? '<div class="empty">Nothing needs you</div>' : '';
  const existing = new Map();
  for (const node of Array.from(el.children)) {
    if (node.dataset && node.dataset.key) existing.set(node.dataset.key, node);
  }
  const owned = Array.from(existing.values()).some(cardOwned);

  if (!owned) {
    // Nothing in flight: a full rebuild is safe, and this is the only moment
    // the longest-waiting-first ordering can be re-applied without moving a
    // card out from under the captain.
    if (!items.length) { el.innerHTML = emptyHtml; return; }
    el.replaceChildren.apply(el, items.map((item) => buildCard(item, cardKey(item))));
    return;
  }

  const wanted = items.map((item) => ({ item: item, key: cardKey(item) }));
  const wantedKeys = new Set(wanted.map((w) => w.key));
  for (const entry of existing) {
    // A card still being typed into stays even if its item has left the list:
    // an answer in progress is never yanked off the screen.
    if (!wantedKeys.has(entry[0]) && !cardBusy(entry[1])) entry[1].remove();
  }
  for (const w of wanted) {
    const prev = existing.get(w.key);
    if (!prev || !prev.isConnected) { el.appendChild(buildCard(w.item, w.key)); continue; }
    if (cardOwned(prev)) patchCard(prev, w.item);
    else el.replaceChild(buildCard(w.item, w.key), prev);
  }
  if (!el.children.length) el.innerHTML = emptyHtml;
}

function buildCard(item, key) {
  const card = document.createElement('div');
  card.className = 'card';
  card.dataset.key = key;
  card.innerHTML = cardBody(item);
  card._item = item;
  wireCard(card);
  return card;
}

// Refresh the surrounding data on a card that is in use, without touching the
// textarea, the confirm step, or the status line the captain is looking at.
function patchCard(card, item) {
  card._item = item;
  const project = item.project ? item.project + ' — ' : '';
  const set = (sel, text) => { const n = card.querySelector(sel); if (n && text != null) n.textContent = text; };
  set('.title', project + item.title);
  set('.waiting', item.waiting);
  const fromSummary = item.kind === 'question' || item.kind === 'pending-captain-action';
  set('.reason', fromSummary ? item.summary : item.reason);
}

function cardBody(item) {
  const project = item.project ? esc(item.project) + ' — ' : '';
  const head = \`<div class="title">\${project}\${esc(item.title)}</div>
      <div class="waiting">\${esc(item.waiting)}</div>\`;
  if (item.kind === 'question') {
    return \`<div class="kind">Question</div>
      \${head}
      <div class="reason">\${esc(item.summary)}</div>
      <textarea name="answer" placeholder="Type your answer…" data-role="answer"></textarea>
      <div class="row"><button class="primary" data-role="send">Send</button></div>
      <div class="status-msg" data-role="status"></div>\`;
  }
  if (item.kind === 'decision') {
    return \`<div class="kind">Decision needed</div>
      \${head}
      <div class="reason">\${esc(item.reason)}</div>
      <textarea name="decision" placeholder="Type the decision…" data-role="answer"></textarea>
      <div class="row"><button class="primary" data-role="send">Send</button></div>
      <div class="status-msg" data-role="status"></div>\`;
  }
  if (item.kind === 'pending-captain-action') {
    // Deliberately no control. This is a hands-on job seen before the queue
    // item that closes it exists, so there is nothing yet to mark done
    // against: a button here would fail, and a typed answer would not be what
    // closes it. It says what is waiting on the captain and nothing more.
    return \`<div class="kind">Hands-on job — being recorded</div>
      \${head}
      <div class="reason">\${esc(item.summary)}</div>\`;
  }
  if (item.kind === 'job') {
    return \`<div class="kind">Hands-on job</div>
      \${head}
      <div class="reason">\${esc(item.reason)}</div>
      <div class="row"><button class="primary" data-role="done">I’ve done this</button></div>
      <div class="status-msg" data-role="status"></div>\`;
  }
  if (item.kind === 'merge') {
    // No claim that this PR is green - nothing in the fleet contract says so.
    // It is waiting for the captain's approval, and its checks are on the PR
    // itself, which they see the moment they open it. A link, never a button.
    return \`<div class="kind">Waiting for your approval</div>
      \${head}
      <div class="reason">Its checks are on the PR itself — open it to see where they stand.</div>
      <div class="row"><a class="btn" href="\${esc(item.prUrl)}" target="_blank" rel="noopener">Open the PR</a></div>\`;
  }
  return '';
}

function wireCard(card) {
  const statusEl = card.querySelector('[data-role="status"]');
  const setStatus = (state, msg) => {
    if (!statusEl) return;
    statusEl.textContent = msg;
    statusEl.className = 'status-msg ' + state;
  };
  const ta = card.querySelector('[data-role="answer"]');
  const closeConfirm = () => { const open = card.querySelector('.confirm'); if (open) open.remove(); };
  // The confirm step promises to show EXACTLY what will be sent, so editing
  // the text behind it retires it rather than letting an older wording be
  // sent from under the visible one.
  if (ta) ta.addEventListener('input', closeConfirm);

  const send = async (payloadFor) => {
    setStatus('pending', 'Sending…');
    let result;
    try {
      result = await postJson(payloadFor.path, payloadFor.body);
    } catch (err) {
      result = { sent: false, message: UNREACHABLE };
    }
    if (result.sent) {
      card.dataset.settled = '1';
      setStatus('ok', result.message || 'Sent.');
      refresh();
    } else {
      // Honest, and the typed text stays exactly where it is. A card must
      // never be left sitting on "Sending…", which reads as optimism the
      // board has not earned.
      setStatus('fail', result.message || UNREACHABLE);
    }
  };

  const sendBtn = card.querySelector('[data-role="send"]');
  if (sendBtn) {
    sendBtn.addEventListener('click', () => {
      if (card.querySelector('.confirm')) return;
      const text = ta.value.trim();
      if (!text) return;
      const box = document.createElement('div');
      box.className = 'confirm';
      box.innerHTML = '<div>Send exactly this?</div><div style="margin:6px 0;white-space:pre-wrap">' + esc(text) + '</div>' +
        '<div class="row"><button class="primary" data-role="confirm">Yes, send</button><button data-role="cancel">Cancel</button></div>';
      card.appendChild(box);
      box.querySelector('[data-role="cancel"]').addEventListener('click', () => box.remove());
      box.querySelector('[data-role="confirm"]').addEventListener('click', () => {
        box.remove();
        const item = card._item;
        if (item.kind === 'question') {
          send({ path: '/api/answer', body: { taskId: item.taskId, key: item.key, text: text } });
        } else {
          send({ path: '/api/decide', body: { originId: item.originId, key: item.decisionKey, text: text, routedTo: (item.routedTo || []).map((r) => r.id) } });
        }
      });
    });
  }

  const doneBtn = card.querySelector('[data-role="done"]');
  if (doneBtn) {
    doneBtn.addEventListener('click', () => {
      const item = card._item;
      send({ path: '/api/attest', body: { originId: item.originId, key: item.decisionKey, text: 'Done from the fleet status board.', routedTo: (item.routedTo || []).map((r) => r.id) } });
    });
  }
}

function renderProjects(rows) {
  const el = document.getElementById('projects');
  el.innerHTML = rows.map((r) => \`
    <div class="projrow \${r.dormant ? 'dormant' : ''}">
      <div class="info"><span class="name">\${esc(r.name)}</span>\${r.intent ? '<span class="intent">' + esc(r.intent) + '</span>' : ''}</div>
      <div class="summary"><span class="what">\${esc(r.summaryLead)}</span>\${r.summaryWord ? '<span class="word">' + esc(r.summaryWord) + '</span>' : ''}</div>
    </div>\`).join('');
}

function renderChanged(rows) {
  const el = document.getElementById('changed');
  if (!rows.length) { el.innerHTML = '<div>Nothing yet.</div>'; return; }
  el.innerHTML = rows.map((r) => {
    if (r.kind === 'landed') {
      // A PR URL is tappable; a write-up path is only ever named, since this
      // page has no filesystem in common with the machine serving it.
      const tail = r.link
        ? ' — <a href="' + esc(r.link) + '" target="_blank" rel="noopener">open</a>'
        : (r.path ? ' — the write-up is saved at ' + esc(r.path) : '');
      return '<div>' + esc(r.date || '') + ' — ' + esc(r.label) + tail + '</div>';
    }
    return '<div>' + esc(r.date || '') + ' — ' + esc(r.label) + (r.detail ? ': ' + esc(r.detail) : '') + '</div>';
  }).join('');
}

function renderFreshness(view) {
  const el = document.getElementById('freshness');
  const banner = document.getElementById('banner');
  if (view.refreshing && !view.generatedAt) { el.textContent = 'Reaching the fleet…'; banner.innerHTML = ''; return; }
  el.textContent = view.refreshing ? 'Refreshing…' : 'Fleet status';
  if (view.ok) { banner.innerHTML = ''; return; }
  banner.innerHTML = view.reasons.map((r) => '<div>' + esc(r) + '</div>').join('');
}

// The Needs-you items from the last read that actually completed. A read the
// page could not finish leaves the rest of the board showing this, rather than
// emptying a section the board simply has no current word on.
var lastNeedsYou = [];

// A read the page could not complete is itself something the captain is not
// being told, so it gets the same plain treatment as any other degraded read
// (section 7): say what is not known, leave the rest of the board standing,
// and never throw - the interval below has to keep trying.
//
// Crucially it goes back through renderNeedsYou with ok=false, exactly like a
// server-side degraded read. "Nothing needs you" is a claim about right now,
// and a page that cannot reach the board does not know that; leaving a stale
// one on screen would be the one reassurance section 7 never allows.
function showUnreachable(message) {
  document.getElementById('freshness').textContent = 'Fleet status';
  document.getElementById('banner').innerHTML = '<div>' + esc(message) + '</div>';
  renderNeedsYou(lastNeedsYou, false);
}

async function refresh() {
  let view = null;
  let status = 0;
  try {
    const response = await fetch('/api/board');
    status = response.status;
    if (response.ok) view = await response.json();
  } catch (err) {
    view = null;
  }
  if (!view || typeof view !== 'object' || !Array.isArray(view.reasons)) {
    showUnreachable(status === 401
      ? 'This device is no longer signed in, so nothing below is up to date. Open the board again from the link you were given.'
      : 'The board cannot be reached right now, so nothing below is up to date. It will keep trying.');
    return;
  }
  renderFreshness(view);
  lastNeedsYou = Array.isArray(view.needsYou) ? view.needsYou : [];
  renderNeedsYou(lastNeedsYou, view.ok === true);
  renderProjects(Array.isArray(view.projects) ? view.projects : []);
  renderChanged(Array.isArray(view.changed) ? view.changed : []);
}

refresh();
setInterval(refresh, 4000);
</script>
</body>
</html>`;
