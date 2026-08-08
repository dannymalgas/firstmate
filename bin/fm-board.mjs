#!/usr/bin/env node
// fm-board.mjs - the fleet status board's one process: watches this home's
// files, re-runs the canonical bin/fm-fleet-snapshot.sh --json, shapes it
// into the captain-facing board (docs/enhancements/01-fleet-status-board-spec.md),
// and serves the page. Node standard library only - no package.json, no
// npm install (spec section 6.1). Launched by bin/fm-board.sh, which owns
// argument parsing, FM_HOME resolution, and usage text; this file assumes a
// resolved FM_HOME and starts serving.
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
// reports its actual exit code and stderr back to the caller - this file
// never reimplements what fm-send.sh or fm-decision-hold.sh enforce, and
// never claims success it did not observe (section 6.4).
//
// Two structural gaps in today's canonical contract, both disclosed here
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

import { createServer } from 'node:http';
import { watch as fsWatch, existsSync, mkdirSync, readFileSync, writeFileSync, unlinkSync, chmodSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { networkInterfaces, tmpdir } from 'node:os';
import { join } from 'node:path';

// ---------------------------------------------------------------------------
// Configuration - all resolved by bin/fm-board.sh and passed through the
// environment, matching the FM_*_OVERRIDE convention every other script uses.
// ---------------------------------------------------------------------------

const SCRIPT_DIR = new URL('.', import.meta.url).pathname;
const FM_HOME = process.env.FM_HOME || process.cwd();
const STATE_DIR = process.env.FM_STATE_OVERRIDE || join(FM_HOME, 'state');
const DATA_DIR = process.env.FM_DATA_OVERRIDE || join(FM_HOME, 'data');
const SNAPSHOT_SH = join(SCRIPT_DIR, 'fm-fleet-snapshot.sh');
const SEND_SH = join(SCRIPT_DIR, 'fm-send.sh');
const HOLD_SH = join(SCRIPT_DIR, 'fm-decision-hold.sh');

const PORT = Number(process.env.FM_BOARD_PORT || 4756);
const BIND = process.env.FM_BOARD_BIND || '127.0.0.1';
// Anchored to the watcher's own FM_POLL default (docs/enhancements/01-fleet-status-board-spec.md 6.2).
const FALLBACK_POLL_MS = Number(process.env.FM_POLL || 15) * 1000;
const DEBOUNCE_MS = Number(process.env.FM_BOARD_DEBOUNCE_MS || 1500);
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
  lastError: null,       // most recent failure's message, if the LAST attempt failed
  lastAttemptOk: null,    // did the most recent attempt (good or bad) succeed?
  refreshing: false,
  measuredMs: null,      // wall-clock cost of the most recent snapshot run
};

function runSnapshot() {
  if (cache.refreshing) return; // a refresh is already in flight; the fallback poll and file watch share one cache
  cache.refreshing = true;
  const startedAt = Date.now();
  const child = spawn('bash', [SNAPSHOT_SH, '--json'], {
    env: { ...process.env, FM_HOME },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let stdout = '';
  let stderr = '';
  child.stdout.on('data', (chunk) => { stdout += chunk; });
  child.stderr.on('data', (chunk) => { stderr += chunk; });
  child.on('close', (code) => {
    cache.measuredMs = Date.now() - startedAt;
    cache.refreshing = false;
    if (code === 0) {
      try {
        const parsed = JSON.parse(stdout);
        cache.data = parsed;
        cache.goodAtMs = Date.now();
        cache.lastAttemptOk = true;
        cache.lastError = null;
      } catch (err) {
        cache.lastAttemptOk = false;
        cache.lastError = `snapshot returned invalid JSON: ${err.message}`;
      }
    } else {
      cache.lastAttemptOk = false;
      cache.lastError = stderr.trim() || `fm-fleet-snapshot.sh exited ${code}`;
    }
  });
  child.on('error', (err) => {
    cache.refreshing = false;
    cache.lastAttemptOk = false;
    cache.lastError = `could not start fm-fleet-snapshot.sh: ${err.message}`;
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

// A hold's close path is stamped into its own body at creation time and
// never inferred (bin/fm-decision-hold.sh header) - a hold with no stamp
// defaults to "resolve", matching that script's own documented default.
function holdClosePath(bodyLines) {
  if ((bodyLines || []).some((l) => l === 'Close path: attest')) return 'attest';
  return 'resolve';
}

function splitHoldId(id) {
  const marker = '-decision-';
  const at = id.indexOf(marker);
  if (at === -1) return null;
  return { originId: id.slice(0, at), key: id.slice(at + marker.length) };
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

function buildNeedsYou(snapshot) {
  const items = [];
  const backlog = snapshot.backlog?.records || [];
  const backlogById = new Map(backlog.map((r) => [r.id, r]));

  // 1. A live task's own open questions - answered directly through that
  // task, so it must still be live (present in tasks[]) to receive the
  // message (section 6.3, "Answer a question").
  for (const task of snapshot.tasks || []) {
    for (const d of task.hints?.open_decisions || []) {
      if (d.verb !== 'needs-decision' && d.verb !== 'blocked') continue;
      const since = task.backlog?.since ?? null;
      items.push({
        kind: 'question',
        title: task.backlog?.title || task.id,
        project: task.backlog?.repo || null,
        taskId: task.id,
        key: d.key,
        summary: d.summary,
        since,
        waiting: waitingLabel(since, snapshot.generated),
      });
    }
  }

  // 2. Durable captain holds that reached the queue (a decision or a
  // hands-on job) - answered without needing the originating task to still
  // be live (section 6.3, "Resolve a queued captain decision" / "Mark a
  // hands-on job done").
  for (const record of backlog) {
    if (!record.captain_actionable) continue;
    const split = splitHoldId(record.id);
    if (!split) continue; // an unrecognized hold identity is skipped, never guessed at
    const routedTo = backlog
      .filter((r) => (r.blocked_by_ids || []).includes(record.id))
      .map((r) => ({ id: r.id, title: r.title || r.id }));
    const closePath = holdClosePath(record.body_lines);
    items.push({
      kind: closePath === 'attest' ? 'job' : 'decision',
      title: record.title || record.id,
      project: record.repo || null,
      originId: split.originId,
      decisionKey: split.key,
      reason: record.hold_reason || record.title,
      routedTo,
      since: record.since,
      waiting: waitingLabel(record.since, snapshot.generated),
    });
  }

  // 3. A green PR still sitting in flight - shown as a link, never a button
  // (section 5.3.3; out of scope section 3 forbids a merge control here).
  for (const task of snapshot.tasks || []) {
    if (!task.pr?.url) continue;
    const backlogRecord = backlogById.get(task.id);
    if (backlogRecord && backlogRecord.state === 'done') continue; // already landed, not still waiting
    const since = task.backlog?.since ?? null;
    items.push({
      kind: 'merge',
      title: task.backlog?.title || task.id,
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

function buildProjectRows(snapshot, needsYouTaskIds) {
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
    if (!name) return null;
    if (!byName.has(name)) {
      byName.set(name, { name, description: null, intent: null, mode: null, yolo: null, tasks: [], unregistered: true });
    }
    return byName.get(name);
  };

  for (const task of snapshot.tasks || []) {
    const name = task.backlog?.repo;
    const row = ensure(name);
    if (!row) continue;
    row.tasks.push({
      id: task.id,
      title: task.backlog?.title || task.id,
      word: taskWord(task, needsYouTaskIds),
    });
  }

  const rows = [...byName.values()].map((row) => {
    const dormant = row.tasks.length === 0;
    return {
      name: row.name,
      description: row.description,
      intent: row.intent,
      unregistered: !!row.unregistered,
      dormant,
      summary: dormant
        ? 'Nothing running'
        : row.tasks.length === 1
          ? `${row.tasks[0].title} — ${row.tasks[0].word}`
          : `${row.tasks.length} in progress`,
      tasks: row.tasks,
    };
  });
  rows.sort((a, b) => (a.dormant === b.dormant ? a.name.localeCompare(b.name) : a.dormant ? 1 : -1));
  return rows;
}

function buildChanged(snapshot) {
  const done = (snapshot.backlog?.records || []).filter((r) => r.state === 'done');
  done.sort((a, b) => (b.completion?.date || '').localeCompare(a.completion?.date || ''));
  return done.slice(0, 8).map((r) => {
    const split = splitHoldId(r.id);
    if (split) {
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
      label: `${r.title || r.id} landed`,
      link: r.pr_url || r.report_path || null,
      date: r.completion?.date || null,
    };
  });
}

// "Nothing needs you" renders only when every condition in spec section 7
// holds; otherwise the section states plainly what is not known.
function degradedReasons(snapshot, now) {
  const reasons = [];
  if (!cache.lastAttemptOk) {
    reasons.push('The most recent attempt to reach the fleet did not succeed.');
  }
  if (cache.goodAtMs != null && now - cache.goodAtMs > FALLBACK_POLL_MS + STALE_GRACE_MS) {
    const ageMs = now - cache.goodAtMs;
    const label = ageMs < 60000
      ? `${Math.round(ageMs / 1000)} seconds`
      : `${Math.round(ageMs / 60000)} minute${Math.round(ageMs / 60000) === 1 ? '' : 's'}`;
    reasons.push(`Couldn’t reach the fleet ${label} ago — showing the last good read.`);
  }
  const anyUnknown = (snapshot.tasks || []).some((t) => t.current_state?.state === 'unknown');
  if (anyUnknown) reasons.push('One project’s status is unclear right now.');
  const unreadableHomes = snapshot.secondmate_landed?.unreadable?.length || 0;
  if (unreadableHomes > 0) reasons.push('A linked home could not be reached.');
  return reasons;
}

function buildBoardView() {
  const now = Date.now();
  if (!cache.data) {
    return {
      ok: false,
      generatedAt: null,
      ageMs: null,
      refreshing: cache.refreshing,
      reasons: [cache.lastError || 'The board has not completed a first read yet.'],
      needsYou: [],
      projects: [],
      changed: [],
      measuredMs: cache.measuredMs,
    };
  }
  const snapshot = cache.data;
  const { items, needsYouTaskIds } = buildNeedsYou(snapshot);
  const projects = buildProjectRows(snapshot, needsYouTaskIds);
  const changed = buildChanged(snapshot);
  const reasons = degradedReasons(snapshot, now);
  return {
    ok: reasons.length === 0,
    generatedAt: snapshot.generated,
    ageMs: cache.goodAtMs != null ? now - cache.goodAtMs : null,
    refreshing: cache.refreshing,
    reasons,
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

// bin/fm-send.sh also runs firstmate's own supervision guard on every call
// (worktree-tangle / stale-watcher checks) and prints its banner to stderr
// ahead of the command's own result line, even on an otherwise-unrelated
// failure. That banner is internal supervision language (AGENTS.md section
// 9 forbids "worktree", "watcher", etc. on a captain-facing surface), so the
// displayed failure is the LAST non-empty stderr line - both fm-send.sh's own
// "error: ..." line and fm-decision-hold.sh's "fm-decision-hold: ..." line are
// always the final thing either script prints - never the raw stderr blob.
function failureMessage(result, fallbackLabel) {
  const lines = result.stderr.split('\n').map((l) => l.trim()).filter(Boolean);
  return lines.length ? lines[lines.length - 1] : `${fallbackLabel} exited ${result.code}`;
}

async function answerQuestion(body) {
  const { taskId, key, text } = body;
  if (!taskId || !key || !text) return { sent: false, message: 'Missing task, key, or answer text.' };
  const oneLine = collapseToOneLine(text);
  const result = await runGuarded('bash', [SEND_SH, taskId, '--resolve-key', key, oneLine]);
  return { sent: result.ok, message: result.ok ? 'Sent.' : failureMessage(result, 'fm-send') };
}

async function resolveDecision(body) {
  const { originId, key, text, routedTo } = body;
  if (!originId || !key || !text || !Array.isArray(routedTo) || routedTo.length === 0) {
    return { sent: false, message: 'Missing origin, key, decision text, or the work it unblocks.' };
  }
  if (!existsSync(SCRATCH_DIR)) mkdirSync(SCRATCH_DIR, { recursive: true });
  const filePath = join(SCRATCH_DIR, `fm-board-decision-${process.pid}-${Date.now()}.txt`);
  writeFileSync(filePath, text, { mode: 0o600 });
  try {
    const args = [HOLD_SH, 'resolve', originId, key, '--decision-file', filePath];
    for (const id of routedTo) args.push('--routed-to', id);
    const result = await runGuarded('bash', args);
    return { sent: result.ok, message: result.ok ? 'Recorded.' : failureMessage(result, 'fm-decision-hold.sh') };
  } finally {
    try { unlinkSync(filePath); } catch { /* best-effort scratch cleanup */ }
  }
}

async function attestJob(body) {
  const { originId, key, text, routedTo } = body;
  if (!originId || !key || !text) return { sent: false, message: 'Missing origin, key, or what was done.' };
  const args = [HOLD_SH, 'attest', originId, key, '--attestation', collapseToOneLine(text)];
  for (const id of routedTo || []) args.push('--routed-to', id);
  const result = await runGuarded('bash', args);
  return { sent: result.ok, message: result.ok ? 'Recorded.' : failureMessage(result, 'fm-decision-hold.sh') };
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
    catch { sendJson(res, 400, { sent: false, message: 'Malformed request.' }); }
    return;
  }
  if (req.method === 'POST' && url.pathname === '/api/decide') {
    try { sendJson(res, 200, await resolveDecision(await readJsonBody(req))); }
    catch { sendJson(res, 400, { sent: false, message: 'Malformed request.' }); }
    return;
  }
  if (req.method === 'POST' && url.pathname === '/api/attest') {
    try { sendJson(res, 200, await attestJob(await readJsonBody(req))); }
    catch { sendJson(res, 400, { sent: false, message: 'Malformed request.' }); }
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
.projrow .name { font-weight: 600; }
.projrow .intent { color: var(--muted); font-size: 0.85rem; display: block; }
.projrow .summary { font-size: 0.9rem; text-align: right; white-space: nowrap; }
.word-Needs.you { color: var(--accent); font-weight: 600; }
.strip { font-size: 0.88rem; color: var(--muted); }
.strip div { padding: 4px 0; border-bottom: 1px dashed var(--line); }
.confirm { border: 1px dashed var(--accent); border-radius: 8px; padding: 10px; margin-top: 8px; background: var(--accent-bg); }
.status-msg { font-size: 0.85rem; margin-top: 6px; }
.status-msg.fail { color: var(--stop); }
.status-msg.ok { color: var(--good); }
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

async function postJson(path, body) {
  const r = await fetch(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
  return r.json();
}

function renderNeedsYou(items, ok) {
  const el = document.getElementById('needsYou');
  if (!items.length) {
    // "Nothing needs you" is a reassurance, not a fact about an empty array -
    // spec section 7 permits it ONLY on a fresh, complete read. An empty list
    // during a degraded read says nothing at all here; the banner above
    // already states plainly what is not known.
    el.innerHTML = ok ? '<div class="empty">Nothing needs you</div>' : '';
    return;
  }
  el.innerHTML = items.map((item, i) => cardFor(item, i)).join('');
  items.forEach((item, i) => wireCard(item, i));
}

function cardFor(item, i) {
  const project = item.project ? esc(item.project) + ' — ' : '';
  if (item.kind === 'question') {
    return \`<div class="card" data-i="\${i}">
      <div class="kind">Question</div>
      <div class="title">\${project}\${esc(item.title)}</div>
      <div class="waiting">\${esc(item.waiting)}</div>
      <div class="reason">\${esc(item.summary)}</div>
      <textarea name="answer" placeholder="Type your answer…" data-role="answer"></textarea>
      <div class="row"><button class="primary" data-role="send">Send</button></div>
      <div class="status-msg" data-role="status"></div>
    </div>\`;
  }
  if (item.kind === 'decision') {
    return \`<div class="card" data-i="\${i}">
      <div class="kind">Decision needed</div>
      <div class="title">\${project}\${esc(item.title)}</div>
      <div class="waiting">\${esc(item.waiting)}</div>
      <div class="reason">\${esc(item.reason)}</div>
      <textarea name="decision" placeholder="Type the decision…" data-role="answer"></textarea>
      <div class="row"><button class="primary" data-role="send">Send</button></div>
      <div class="status-msg" data-role="status"></div>
    </div>\`;
  }
  if (item.kind === 'job') {
    return \`<div class="card" data-i="\${i}">
      <div class="kind">Hands-on job</div>
      <div class="title">\${project}\${esc(item.title)}</div>
      <div class="waiting">\${esc(item.waiting)}</div>
      <div class="reason">\${esc(item.reason)}</div>
      <div class="row"><button class="primary" data-role="done">I’ve done this</button></div>
      <div class="status-msg" data-role="status"></div>
    </div>\`;
  }
  if (item.kind === 'merge') {
    return \`<div class="card" data-i="\${i}">
      <div class="kind">Waiting for your word to merge</div>
      <div class="title">\${project}\${esc(item.title)}</div>
      <div class="waiting">\${esc(item.waiting)}</div>
      <div class="row"><a class="btn" href="\${esc(item.prUrl)}" target="_blank" rel="noopener">Open the PR</a></div>
    </div>\`;
  }
  return '';
}

function wireCard(item, i) {
  const card = document.querySelector('.card[data-i="' + i + '"]');
  if (!card) return;
  const statusEl = card.querySelector('[data-role="status"]');
  const setStatus = (ok, msg) => { statusEl.textContent = msg; statusEl.className = 'status-msg ' + (ok ? 'ok' : 'fail'); };

  const sendBtn = card.querySelector('[data-role="send"]');
  if (sendBtn) {
    sendBtn.addEventListener('click', () => {
      const ta = card.querySelector('[data-role="answer"]');
      const text = ta.value.trim();
      if (!text) return;
      if (!card.querySelector('.confirm')) {
        const box = document.createElement('div');
        box.className = 'confirm';
        box.innerHTML = '<div>Send exactly this?</div><div style="margin:6px 0;white-space:pre-wrap">' + esc(text) + '</div>' +
          '<div class="row"><button class="primary" data-role="confirm">Yes, send</button><button data-role="cancel">Cancel</button></div>';
        card.appendChild(box);
        box.querySelector('[data-role="cancel"]').addEventListener('click', () => box.remove());
        box.querySelector('[data-role="confirm"]').addEventListener('click', async () => {
          box.remove();
          setStatus(true, 'Sending…');
          let result;
          if (item.kind === 'question') {
            result = await postJson('/api/answer', { taskId: item.taskId, key: item.key, text });
          } else {
            result = await postJson('/api/decide', { originId: item.originId, key: item.decisionKey, text, routedTo: (item.routedTo || []).map((r) => r.id) });
          }
          if (result.sent) { setStatus(true, result.message); refresh(); }
          else { setStatus(false, 'Did not land: ' + result.message); /* typed text stays on screen */ }
        });
      }
    });
  }

  const doneBtn = card.querySelector('[data-role="done"]');
  if (doneBtn) {
    doneBtn.addEventListener('click', async () => {
      setStatus(true, 'Sending…');
      const result = await postJson('/api/attest', { originId: item.originId, key: item.decisionKey, text: 'Done from the fleet status board.', routedTo: (item.routedTo || []).map((r) => r.id) });
      if (result.sent) { setStatus(true, result.message); refresh(); }
      else setStatus(false, 'Did not land: ' + result.message);
    });
  }
}

function renderProjects(rows) {
  const el = document.getElementById('projects');
  el.innerHTML = rows.map((r) => \`
    <div class="projrow \${r.dormant ? 'dormant' : ''}">
      <div><span class="name">\${esc(r.name)}</span>\${r.intent ? '<span class="intent">' + esc(r.intent) + '</span>' : ''}</div>
      <div class="summary">\${esc(r.summary)}</div>
    </div>\`).join('');
}

function renderChanged(rows) {
  const el = document.getElementById('changed');
  if (!rows.length) { el.innerHTML = '<div>Nothing yet.</div>'; return; }
  el.innerHTML = rows.map((r) => {
    if (r.kind === 'landed') {
      return '<div>' + esc(r.date || '') + ' — ' + esc(r.label) + (r.link ? ' — <a href="' + esc(r.link) + '" target="_blank" rel="noopener">open</a>' : '') + '</div>';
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

async function refresh() {
  const view = await (await fetch('/api/board')).json();
  renderFreshness(view);
  renderNeedsYou(view.needsYou, view.ok);
  renderProjects(view.projects);
  renderChanged(view.changed);
}

refresh();
setInterval(refresh, 4000);
</script>
</body>
</html>`;
