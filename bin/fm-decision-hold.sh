#!/usr/bin/env bash
# fm-decision-hold.sh - deterministic mechanics for durable captain decisions and
# captain hands-on actions.
#
# The semantic policy is owned once by
# .agents/skills/decision-hold-lifecycle/SKILL.md. This script never reads report,
# visual-review, chat, or terminal prose to guess whether a decision or action
# exists. The invoking agent inventories unresolved decisions/actions, assigns
# stable keys, and routes dependent work. This script supplies deterministic
# identities, creates and verifies structured tasks-axi captain holds, records
# completion attestation in the originating task's metadata, and closes a hold
# only after a durable decision or attestation record has been linked to existing
# dependent work.
#
# A hold identity is <origin-id>-decision-<decision-key>, shared by both a captain
# decision (needs-decision:) and a captain hands-on action (needs-captain-action:)
# raised by that origin - both are `kind captain` / `hold_kind captain` tasks-axi
# holds, and `hold` is the same command for either. They diverge only in how they
# close: a decision closes with `resolve` (a written decision), an action closes
# with `attest` (a done-attestation - "I clicked the button" is not a decision).
# Which close path applies is RECORDED at hold time by `--close-with`, never
# inferred: the hold body carries a `Close path:` stamp, `resolve` refuses an
# action hold, and `attest` refuses a decision hold. `--close-with` defaults to
# `resolve`, and a hold with no stamp is read as a decision, so the lower-bar
# attestation path can never close a captain decision.
# Origin ids and decision/action keys must already be privacy-safe slugs.
# Repeating `hold` with the same identity is idempotent. A different key creates a
# different backlog identity. All backlog mutations run in the active FM_HOME,
# which keeps main-home and secondmate-home ownership aligned with the work that
# discovered the decision or action.
#
# Usage:
#   fm-decision-hold.sh id <origin-id> <decision-key>
#   fm-decision-hold.sh hold <origin-id> <decision-key> \
#     --title <title> --reason <reason> [--repo <repo>] \
#     [--close-with <resolve|attest>]
#   fm-decision-hold.sh complete <origin-id> (--none | <decision-key>...)
#   fm-decision-hold.sh verify <origin-id>
#   fm-decision-hold.sh unheld-actions <origin-id>
#   fm-decision-hold.sh resolve <origin-id> <decision-key> \
#     --decision-file <path> --routed-to <task-id> [--routed-to <task-id>...]
#   fm-decision-hold.sh attest <origin-id> <decision-key> \
#     --attestation <text> [--routed-to <task-id> ...]
#
# `complete` is the shared investigation and visual-review completion gate.
# `--none` is an explicit semantic attestation that the just-reviewed surface has
# no unresolved captain decision or action. Later review passes may add keys; a
# live task's metadata inventory is unioned idempotently. A post-teardown visual
# review can complete against the surviving report and holds without recreating
# task state. `verify` is read-only and is called by scout teardown so teardown
# cannot erase a source before this gate has succeeded.
#
# A worker's own terminal done:/failed: line retires a still-open needs-decision
# or blocked entry, because that worker was told to STOP on it, so its later
# terminal line proves the gate went stale. It never retires a
# needs-captain-action: bin/fm-brief.sh rule 7 instructs that worker to keep
# working and finish while the captain has not yet acted, so a terminal line
# proves nothing about whether the captain acted. A captain action is discharged
# by HANDOFF instead - the durable hold firstmate registers, plus the
# `captain-held [key=...]` transfer line `complete` appends once that hold is
# durable - and that handoff belongs to whoever owns the backlog, never to the
# worker.
#
# So `complete` and `verify` treat a still-open needs-captain-action as ALREADY
# discharged: they never demand it in the reviewed inventory and never require a
# hold for it. That is a boundary, not leniency - those gates run for the crew,
# which is forbidden to register the item, so demanding one would stall a worker
# at its own definition of done with no supported way through. Naming an action
# key in `complete` stays the backlog owner's way to write the transfer line once
# its hold IS durable. The durability invariant is instead held by
# `unheld-actions`, at the one boundary that can act on it.
#
# `unheld-actions` is the read-only teardown guard for that handoff: it prints
# every still-open needs-captain-action key that has no durable captain hold yet.
# bin/fm-teardown.sh refuses while it prints anything, because the step that
# follows deletes state/<origin-id>.status - the only copy of the signal outside
# the backlog. It consults tasks-axi only when at least one action is open, so a
# teardown with no captain action costs one status-file read and nothing else.
#
# `resolve` requires every --routed-to task to exist and to be blocked by the hold.
# It writes the captain decision and routed identities into the hold body, clears
# those dependency edges, and only then marks the hold Done. A failure before the
# final step leaves the captain hold open.
#
# `attest` is `resolve`'s sibling for a captain hands-on action: it takes a
# one-line --attestation instead of a --decision-file (no decision text exists to
# hash and store), and --routed-to is optional rather than required, because a
# captain action frequently has no dependent task waiting on it. When routed tasks
# are given, it clears their dependency edges exactly like `resolve`. It writes the
# attestation and routed identities into the hold body and only then marks the
# hold Done. A failure before the final step leaves the hold open, same as
# `resolve`. Both commands are idempotent retries: repeating the exact same
# decision/attestation text and routed set against an already-closed hold succeeds
# without duplicating the write; a changed decision, attestation, or routed set
# against an already-closed hold is rejected.
#
# `resolve` and `attest` are one implementation (close_captain_hold) parameterized
# by close path, so identity construction, drift rejection, dependency-edge
# clearing, close ordering, and fail-safe-open-on-partial-failure cannot drift
# between them. Only the required inputs and the body labels differ.
set -eu

# Both close paths write their text into the same durable hold body in the shared
# data/backlog.md, so this bound belongs to that shared write rather than to one
# command's input handling.
CLOSE_TEXT_MAX_BYTES=8192

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-decision-hold: %s\n' "$*" >&2
  exit 1
}

validate_slug() {  # <label> <value>
  local label=$1 value=$2
  case "$value" in
    ''|*[!A-Za-z0-9._-]*) fail "$label must be a non-empty privacy-safe slug: $value" ;;
  esac
}

validate_one_line() {  # <label> <value>
  local label=$1 value=$2
  [ -n "$value" ] || fail "$label must not be empty"
  case "$value" in
    *$'\n'*|*$'\r'*) fail "$label must be one line" ;;
  esac
}

sha256_text() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    fail "shasum or sha256sum is required"
  fi
}

hold_id() {  # <origin-id> <decision-key>
  validate_slug origin-id "$1"
  validate_slug decision-key "$2"
  printf '%s-decision-%s\n' "$1" "$2"
}

tasks_axi() {
  (cd "$FM_HOME" && tasks-axi "$@")
}

require_tasks_axi() {
  fm_tasks_axi_compatible || fail "compatible tasks-axi is required"
  tasks-axi hold --help 2>&1 | grep -F -- '--kind captain' >/dev/null \
    || fail "tasks-axi does not expose the captain-hold contract"
}

task_show() {  # <id>
  tasks_axi show "$1" --full 2>/dev/null
}

show_field() {  # <show-output> <field>
  local output=$1 field=$2
  printf '%s\n' "$output" | sed -n "s/^  $field: //p" | head -1
}

origin_exists_here() {  # <origin-id>
  [ -f "$STATE/$1.meta" ] && return 0
  [ -f "$DATA/$1/report.md" ] && return 0
  task_show "$1" >/dev/null 2>&1
}

list_has_key() {  # <comma-list> <key>
  case ",$1," in
    *",$2,"*) return 0 ;;
    *) return 1 ;;
  esac
}

sorted_key_union() {  # <comma-list> <newline-or-space-separated-new-keys>
  local existing=$1 new=$2
  {
    printf '%s\n' "$existing" | tr ',' '\n'
    printf '%s\n' "$new" | tr ' ' '\n'
  } | sed '/^$/d' | LC_ALL=C sort -u | paste -sd, -
}

meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# The ONE place a folded open set is split into captain-action rows and ordinary
# decision rows. `keep` yields only the captain actions, `drop` yields everything
# else, so the readers of that distinction can never disagree about which rows
# they are looking at. Rows are returned verbatim; only the verb field is read.
#
# The two halves exist because a captain action is discharged by HANDOFF, and the
# handoff belongs to the agent that owns the backlog:
#   drop - `complete`/`verify` run for the CREW, which a crewmate brief forbids
#     from writing outside its worktree and this policy forbids from registering
#     the item. Demanding one there would stall a worker at its own definition of
#     done, so a signalled action is invisible to those gates.
#   keep - `unheld-actions` runs for teardown, on the side that CAN create the
#     item, and is where the durability invariant is actually held.
handoff_rows() {  # <keep|drop> <open-set>
  local mode=$1 line verb side out=''
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    verb=${line#*$'\t'}
    verb=${verb%%$'\t'*}
    side=drop
    [ "$verb" != needs-captain-action ] || side=keep
    [ "$side" = "$mode" ] || continue
    out="${out}${line}"$'\n'
  done <<EOF
$2
EOF
  printf '%s' "$out"
}

origin_open_decisions() {  # <origin-id>
  local meta="$STATE/$1.meta" status_file="$STATE/$1.status" open kind last verb
  open=$(status_open_decisions "$status_file")
  [ -n "$open" ] || return 0
  [ -f "$meta" ] || { printf '%s' "$open"; return 0; }
  kind=$(meta_value "$meta" kind)
  [ -n "$kind" ] || kind=ship
  if [ "$kind" != secondmate ]; then
    last=$(last_status_line "$status_file")
    verb=$(status_line_verb "$last")
    case "$verb" in
      done|failed) open=$(handoff_rows keep "$open") ;;
    esac
  fi
  printf '%s' "$open"
}

verify_hold_active() {  # <hold-id>
  local id=$1 show state held kind hold_kind
  show=$(task_show "$id") || fail "captain hold $id is absent from $FM_HOME/data/backlog.md"
  state=$(show_field "$show" state)
  held=$(show_field "$show" held)
  kind=$(show_field "$show" kind)
  hold_kind=$(show_field "$show" hold_kind)
  [ "$state" = queued ] || fail "captain hold $id is not queued (state=$state)"
  [ "$held" = yes ] || fail "captain hold $id is not active"
  [ "$kind" = captain ] || fail "backlog item $id is not kind captain"
  [ "$hold_kind" = captain ] || fail "backlog item $id is not held for the captain"
}

# The only place the two close paths differ in wording. Every other difference
# between `resolve` and `attest` is a required input, not behavior.
close_path_label() {  # <resolve|attest> <record|digest|text|noun|hold|past>
  case "$1:$2" in
    resolve:record) printf 'Resolution\n' ;;
    resolve:digest) printf 'Decision digest\n' ;;
    resolve:text)   printf 'Captain decision\n' ;;
    resolve:noun)   printf 'captain decision\n' ;;
    resolve:hold)   printf 'captain decision\n' ;;
    resolve:past)   printf 'resolved\n' ;;
    attest:record)  printf 'Attestation\n' ;;
    attest:digest)  printf 'Attestation digest\n' ;;
    attest:text)    printf 'Captain attestation\n' ;;
    attest:noun)    printf 'captain attestation\n' ;;
    attest:hold)    printf 'captain hands-on action\n' ;;
    attest:past)    printf 'attested\n' ;;
    *) fail "unknown captain-hold close path: $1" ;;
  esac
}

# The close path a hold was RAISED for, read from its body. `hold --close-with
# attest` stamps `Close path: attest`; anything else - including a hold created
# before the stamp existed - is a captain decision, so `attest` can never become a
# lower-bar close path for a genuine decision. Once a close path has written its
# own record that label is authoritative, which is what makes a partially-failed
# close resumable by its own command and only its own command.
hold_close_path() {  # <hold-body>
  case "$1" in
    *"Attestation recorded by fm-decision-hold."*) printf 'attest\n' ;;
    *"Resolution recorded by fm-decision-hold."*) printf 'resolve\n' ;;
    *"Close path: attest"*) printf 'attest\n' ;;
    *) printf 'resolve\n' ;;
  esac
}

verify_hold_closed() {  # <hold-id> <resolve|attest>
  local id=$1 path=$2 show state kind body record
  record=$(close_path_label "$path" record)
  show=$(task_show "$id") || return 1
  state=$(show_field "$show" state)
  kind=$(show_field "$show" kind)
  body=$(show_field "$show" body)
  [ "$state" = "done" ] || return 1
  [ "$kind" = captain ] || return 1
  case "$body" in
    *"$record recorded by fm-decision-hold."*"Routed work:"*) return 0 ;;
  esac
  return 1
}

verify_hold_durable() {  # <hold-id>
  local id=$1 show state held kind hold_kind body resolved_record attested_record
  show=$(task_show "$id") || fail "captain decision $id is absent from $FM_HOME/data/backlog.md"
  state=$(show_field "$show" state)
  held=$(show_field "$show" held)
  kind=$(show_field "$show" kind)
  hold_kind=$(show_field "$show" hold_kind)
  body=$(show_field "$show" body)
  if [ "$state" = queued ] && [ "$held" = yes ] && [ "$kind" = captain ] && [ "$hold_kind" = captain ]; then
    return 0
  fi
  resolved_record=$(close_path_label resolve record)
  attested_record=$(close_path_label attest record)
  if [ "$state" = "done" ] && [ "$kind" = captain ]; then
    case "$body" in
      *"$resolved_record recorded by fm-decision-hold."*"Routed work:"*) return 0 ;;
      *"$attested_record recorded by fm-decision-hold."*"Routed work:"*) return 0 ;;
    esac
  fi
  fail "captain decision $id is neither actively held nor durably resolved"
}

# verify_hold_durable as a predicate. The subshell is load-bearing: verify_hold_durable
# reports through `fail`, which exits, so a caller that needs a yes/no answer rather
# than a refusal must not run it in its own shell.
hold_is_durable() {  # <hold-id>
  ( verify_hold_durable "$1" ) >/dev/null 2>&1
}

verify_close_identity() {  # <hold-id> <hold-body> <resolve|attest> <digest> <routed-csv>
  local id=$1 hold_body=$2 path=$3 digest=$4 routed_csv=$5
  local record digest_label text_label record_noun record_prefix record_fields recorded_digest recorded_routes
  record=$(close_path_label "$path" record)
  digest_label=$(close_path_label "$path" digest)
  text_label=$(close_path_label "$path" text)
  record_noun=$(close_path_label "$path" noun)
  record_prefix="\"$record recorded by fm-decision-hold.\\n$digest_label: "
  case "$hold_body" in
    "$record_prefix"*) record_fields=${hold_body#"$record_prefix"} ;;
    *) fail "captain hold $id has no retry identity record" ;;
  esac
  case "$record_fields" in
    *'\nRouted identities: '*"\\n\\n$text_label:"*) : ;;
    *) fail "captain hold $id has an invalid retry identity record" ;;
  esac
  recorded_digest=${record_fields%%\\n*}
  record_fields=${record_fields#*\\nRouted identities: }
  recorded_routes=${record_fields%%\\n*}
  [ "$recorded_digest" = "$digest" ] \
    || fail "captain hold $id records a different $record_noun"
  [ "$recorded_routes" = "$routed_csv" ] \
    || fail "captain hold $id records different routed work"
}

command_id() {
  [ "$#" -eq 2 ] || { usage >&2; exit 2; }
  hold_id "$1" "$2"
}

command_hold() {
  local origin=${1:-} key=${2:-} title='' reason='' repo='' close_with=resolve id show state kind existing_title existing_body existing_path body
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title) shift; title=${1:-} ;;
      --reason) shift; reason=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      --close-with) shift; close_with=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug origin-id "$origin"
  validate_slug decision-key "$key"
  validate_one_line title "$title"
  validate_one_line reason "$reason"
  case "$reason" in *'('*|*')'*) fail "reason must not contain parentheses (tasks-axi hold contract)" ;; esac
  case "$close_with" in
    resolve|attest) : ;;
    *) fail "--close-with must be resolve or attest: $close_with" ;;
  esac
  require_tasks_axi
  origin_exists_here "$origin" || fail "origin $origin is not owned by the active home $FM_HOME"
  id=$(hold_id "$origin" "$key")
  if show=$(task_show "$id"); then
    state=$(show_field "$show" state)
    kind=$(show_field "$show" kind)
    existing_title=$(show_field "$show" title)
    existing_body=$(show_field "$show" body)
    [ "$state" != "done" ] || fail "captain decision $id is already durably resolved; use a new decision key for a new decision"
    [ "$kind" = captain ] || fail "existing backlog identity $id is not kind captain"
    [ "$existing_title" = "$title" ] || fail "existing captain hold $id has a different title"
    existing_path=$(hold_close_path "$existing_body")
    [ "$existing_path" = "$close_with" ] \
      || fail "existing captain hold $id was raised as a $(close_path_label "$existing_path" hold) hold closing with $existing_path, not $close_with"
  else
    if [ -z "$repo" ] && [ -f "$STATE/$origin.meta" ]; then
      repo=$(meta_value "$STATE/$origin.meta" project)
      repo=${repo%/}
      repo=${repo##*/}
    fi
    [ -n "$repo" ] || repo=firstmate
    validate_one_line repo "$repo"
    body=$(printf 'Origin: %s\nDecision key: %s\nClose path: %s\nState: awaiting %s.' \
      "$origin" "$key" "$close_with" "$(close_path_label "$close_with" hold)")
    tasks_axi add "$id" "$title" --kind captain --repo "$repo" --body "$body" >/dev/null \
      || fail "could not create captain decision item $id"
  fi
  tasks_axi hold "$id" --reason "$reason" --kind captain >/dev/null \
    || fail "could not activate captain hold $id"
  verify_hold_active "$id"
  printf '%s\n' "$id"
}

command_complete() {
  local origin=${1:-} meta previous='' supplied='' keys='' key status_file open raw_open key_seen=0 has_meta=0
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  shift
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] && has_meta=1
  require_tasks_axi
  origin_exists_here "$origin" || fail "origin $origin is not owned by the active home $FM_HOME"
  if [ "$#" -eq 1 ] && [ "$1" = --none ]; then
    supplied=''
  else
    while [ "$#" -gt 0 ]; do
      [ "$1" != --none ] || fail "--none cannot be combined with decision keys"
      validate_slug decision-key "$1"
      supplied="${supplied}${supplied:+ }$1"
      shift
    done
  fi
  if [ "$has_meta" = 1 ]; then
    previous=$(meta_value "$meta" decision_keys)
  fi
  keys=$(sorted_key_union "$previous" "$supplied")
  if [ -n "$keys" ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      verify_hold_durable "$(hold_id "$origin" "$key")"
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi

  status_file="$STATE/$origin.status"
  raw_open=$(status_open_decisions "$status_file")
  open=$(handoff_rows drop "$(origin_open_decisions "$origin")")
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    list_has_key "$keys" "$key" \
      || fail "open structured decision $origin/$key has no captain-held inventory entry"
  done <<EOF
$open
EOF

  if [ "$has_meta" = 1 ]; then
    if [ "$(meta_value "$meta" decisions_reviewed)" != 1 ] || [ "$previous" != "$keys" ]; then
      printf 'decisions_reviewed=1\ndecision_keys=%s\n' "$keys" >> "$meta"
    fi

    # Transfer any still-open status decision to its durable backlog owner so the
    # live status fold does not duplicate the same Captain's Call item.
    while IFS=$'\t' read -r key _verb _summary; do
      [ -n "$key" ] || continue
      list_has_key "$keys" "$key" || continue
      printf 'captain-held [key=%s]: tracked by %s\n' "$key" "$(hold_id "$origin" "$key")" >> "$status_file"
      key_seen=1
    done <<EOF
$raw_open
EOF
  fi
  : "$key_seen"
  printf 'complete: %s decision inventory reviewed%s\n' "$origin" "${keys:+ ($keys)}"
}

command_verify() {
  local origin=${1:-} meta reviewed keys key open
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] || fail "origin metadata is absent: $meta"
  require_tasks_axi
  reviewed=$(meta_value "$meta" decisions_reviewed)
  [ "$reviewed" = 1 ] || fail "origin $origin has no completed unresolved-decision inventory"
  keys=$(meta_value "$meta" decision_keys)
  if [ -n "$keys" ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      verify_hold_durable "$(hold_id "$origin" "$key")"
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi
  open=$(handoff_rows drop "$(origin_open_decisions "$origin")")
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    list_has_key "$keys" "$key" \
      || fail "open structured decision $origin/$key is outside the reviewed inventory"
    verify_hold_durable "$(hold_id "$origin" "$key")"
  done <<EOF
$open
EOF
  printf 'verified: %s unresolved-decision inventory\n' "$origin"
}

# Read-only handoff guard for bin/fm-teardown.sh. Prints one still-open
# needs-captain-action key per line for which no durable captain-gated hold
# exists yet, and nothing at all once every signalled action has been handed off.
# This is the ONE place that test lives, so teardown re-derives neither the status
# fold nor hold durability. Unlike `verify` it needs no origin metadata and makes
# no completion-inventory demand: it answers exactly "is this signal still only in
# the file teardown is about to delete", for a ship task as much as a scout.
command_unheld_actions() {
  local origin=${1:-} actions key
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  actions=$(handoff_rows keep "$(origin_open_decisions "$origin")")
  [ -n "$actions" ] || return 0
  require_tasks_axi
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    hold_is_durable "$(hold_id "$origin" "$key")" || printf '%s\n' "$key"
  done <<EOF
$actions
EOF
}

# The one close implementation behind both `resolve` and `attest`. The recorded
# close path of the hold must match the command being used, so a captain decision
# can only ever be closed by a durable decision routed through `resolve`, and an
# action hold can only be closed by `attest`.
close_captain_hold() {  # <resolve|attest> <origin-id> <key> <text> <routed-space-list>
  local path=$1 origin=$2 key=$3 text=$4 routed=$5
  local record digest_label text_label record_noun past_verb
  local id routed_csv='' digest body dep show blocked state hold_show hold_body recorded_path record_written=0
  record=$(close_path_label "$path" record)
  digest_label=$(close_path_label "$path" digest)
  text_label=$(close_path_label "$path" text)
  record_noun=$(close_path_label "$path" noun)
  past_verb=$(close_path_label "$path" past)
  if [ -n "$routed" ]; then
    routed=$(printf '%s\n' "$routed" | tr ' ' '\n' | sed '/^$/d' | LC_ALL=C sort -u | paste -sd' ' -)
    routed_csv=$(printf '%s\n' "$routed" | tr ' ' ',')
  fi
  [ "$(printf '%s' "$text" | LC_ALL=C wc -c | tr -d ' ')" -le "$CLOSE_TEXT_MAX_BYTES" ] \
    || fail "$record_noun exceeds $CLOSE_TEXT_MAX_BYTES bytes"
  digest=$(sha256_text "$text")
  require_tasks_axi
  id=$(hold_id "$origin" "$key")
  if verify_hold_closed "$id" "$path"; then
    hold_show=$(task_show "$id")
    hold_body=$(show_field "$hold_show" body)
    verify_close_identity "$id" "$hold_body" "$path" "$digest" "$routed_csv"
    printf '%s: %s\n' "$past_verb" "$id"
    return 0
  fi
  verify_hold_active "$id"
  hold_show=$(task_show "$id")
  hold_body=$(show_field "$hold_show" body)
  recorded_path=$(hold_close_path "$hold_body")
  [ "$recorded_path" = "$path" ] \
    || fail "captain hold $id is a $(close_path_label "$recorded_path" hold) hold; close it with $recorded_path, not $path"
  case "$hold_body" in
    *"$record recorded by fm-decision-hold."*)
      verify_close_identity "$id" "$hold_body" "$path" "$digest" "$routed_csv"
      record_written=1
      ;;
  esac

  for dep in $routed; do
    show=$(task_show "$dep") || fail "routed task $dep does not exist in the active home"
    state=$(show_field "$show" state)
    [ "$state" != "done" ] || [ "$record_written" = 1 ] \
      || fail "routed task $dep is already done"
    # tasks-axi quotes multi-entry blocked_by as "a,b,c"; strip so edge ids match.
    blocked=$(show_field "$show" blocked_by | tr -d '[:space:]')
    blocked=${blocked#\"}
    blocked=${blocked%\"}
    case ",$blocked," in
      *",$id,"*) : ;;
      *)
        case "$hold_body" in
          *"$record recorded by fm-decision-hold."*"- $dep"*) : ;;
          *) fail "routed task $dep is not durably blocked by $id" ;;
        esac
        ;;
    esac
  done

  body=$(printf '%s recorded by fm-decision-hold.\n%s: %s\nRouted identities: %s\n\n%s:\n%s\n\nRouted work:\n' \
    "$record" "$digest_label" "$digest" "$routed_csv" "$text_label" "$text")
  for dep in $routed; do
    body="${body}- ${dep}"$'\n'
  done
  tasks_axi update "$id" --body "$body" >/dev/null \
    || fail "could not record the $record_noun on $id"
  for dep in $routed; do
    show=$(task_show "$dep") || fail "routed task $dep disappeared before routing"
    blocked=$(show_field "$show" blocked_by | tr -d '[:space:]')
    blocked=${blocked#\"}
    blocked=${blocked%\"}
    case ",$blocked," in
      *",$id,"*)
        tasks_axi unblock "$dep" --by "$id" >/dev/null \
          || fail "could not route the recorded $record_noun to $dep"
        ;;
    esac
  done
  tasks_axi "done" "$id" >/dev/null || fail "could not close $past_verb captain hold $id"
  verify_hold_closed "$id" "$path" \
    || fail "captain hold $id did not retain its durable $record_noun record"
  printf '%s: %s%s\n' "$past_verb" "$id" "${routed:+ -> $routed}"
}

command_resolve() {
  local origin=${1:-} key=${2:-} decision_file='' decision='' routed=''
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision-file) shift; decision_file=${1:-} ;;
      --routed-to) shift; validate_slug routed-task "${1:-}"; routed="${routed}${routed:+ }${1:-}" ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug origin-id "$origin"
  validate_slug decision-key "$key"
  [ -n "$decision_file" ] || fail "--decision-file is required"
  [ -f "$decision_file" ] || fail "decision file does not exist: $decision_file"
  decision=$(cat "$decision_file")
  [ -n "$decision" ] || fail "decision file must not be empty"
  [ -n "$routed" ] || fail "at least one --routed-to task is required"
  close_captain_hold resolve "$origin" "$key" "$decision" "$routed"
}

command_attest() {
  local origin=${1:-} key=${2:-} attestation='' routed=''
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --attestation) shift; attestation=${1:-} ;;
      --routed-to) shift; validate_slug routed-task "${1:-}"; routed="${routed}${routed:+ }${1:-}" ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug origin-id "$origin"
  validate_slug decision-key "$key"
  validate_one_line attestation "$attestation"
  close_captain_hold attest "$origin" "$key" "$attestation" "$routed"
}

case "${1:-}" in
  id) shift; command_id "$@" ;;
  hold) shift; command_hold "$@" ;;
  complete) shift; command_complete "$@" ;;
  verify) shift; command_verify "$@" ;;
  unheld-actions) shift; command_unheld_actions "$@" ;;
  resolve) shift; command_resolve "$@" ;;
  attest) shift; command_attest "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
