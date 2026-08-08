#!/usr/bin/env bash
# fm-project-registry-lib.sh - the one grammar for data/projects.md's
# hand-edited registry: a "- <name> [<mode> [+yolo]] - <desc> (added <date>)"
# entry line, with an optional indented "intent: <text>" continuation line
# beneath it. bin/fm-project-mode.sh's header owns this format's
# documentation; this file owns only the shared parsing implementation, so
# the two callers below cannot drift into two dialects of the same file.
#
# Two callers, one dialect:
#   - bin/fm-project-mode.sh resolves a single project's registered <mode>
#     <yolo> for mechanical delivery-posture consumers.
#   - bin/fm-fleet-snapshot.sh dumps every registered project (name, mode,
#     yolo, description, added, intent) into the snapshot's project_registry
#     field (docs/enhancements/01-fleet-status-board-spec.md section 2.2/5.1;
#     GitHub issue dannymalgas/firstmate#11).
# Both run through the same awk parse (fm_project_registry_parse) so the
# bracket/mode/yolo grammar cannot diverge between a single lookup and a full
# dump.
#
# fm_project_registry_lookup <registry-file> <name>
#   Prints "<mode> <yolo>" for an exact registry match, or nothing when the
#   name is absent from the file - the caller's contract, unchanged from the
#   inline awk this replaced (fm-project-mode.sh maps empty output to its own
#   "not in registry" warning and no-mistakes/off default).
# fm_project_registry_dump <registry-file>
#   Prints one record per registered project, in registry order, as fields
#   joined by ASCII unit separator 0x1F: name, mode, yolo, description,
#   added, intent. A field the registry line never wrote (no mode bracket, no
#   added date, no intent line) prints empty between its separators; the
#   caller decides how to render that absence (bin/fm-fleet-snapshot.sh maps
#   it to a JSON null).
# Either function on a missing registry file prints nothing.
#
# Grammar assumptions (matching the pre-extraction parser this replaces):
# whitespace-separated tokens on the entry line, a mode bracket that is the
# first token after the name when present, and an intent continuation line is
# any indented line beginning "intent:" that appears before the next
# "- <name>" entry line - blank lines and other prose between them are
# skipped, never treated as ending the association, matching the owner's
# documented lenience: a continuation line is invisible to the parser only
# because it does not itself begin with a dash.
#
# Spacing is not part of the grammar. data/projects.md is hand-edited, so an
# indented entry or a double space after the dash must parse exactly like the
# canonical form - the pre-extraction parser tested the bracket by FIELD
# ($3 ~ /^\[/), which awk's default splitting already makes spacing-agnostic.
# The parse below therefore locates the name and the bracket by token, never
# by a byte offset into $0 (which still carries the line's original
# whitespace); a fixed-offset read silently mis-parsed such a line as an
# unbracketed no-mistakes/off entry and swallowed the bracket into <desc>.
#
# set -u / set -e safe. No side effects on source.

fm_project_registry_parse() {  # <registry-file> <lookup|dump> [<name>]
  local reg=$1 want_mode=$2 want_name=${3:-}
  [ -f "$reg" ] || return 0
  awk -v want_mode="$want_mode" -v want_name="$want_name" '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    BEGIN { fs31 = sprintf("%c", 31); n = 0; current = "" }
    $1 == "-" && NF >= 2 {
      name = $2
      # Everything after the name token, found by stripping the leading
      # whitespace and the "- " lead-in rather than by a fixed offset, so an
      # indented or loosely spaced entry parses identically.
      rest = $0
      sub(/^[ \t]+/, "", rest)
      sub(/^-[ \t]+/, "", rest)
      rest = substr(rest, length(name) + 1)
      sub(/^[ \t]+/, "", rest)
      mode = "no-mistakes"; yolo = "off"
      if ($3 ~ /^\[/) {
        inner = ""
        for (i = 3; i <= NF; i++) {
          inner = inner (inner == "" ? "" : " ") $i
          if ($i ~ /\]$/) break
        }
        gsub(/^\[|\]$/, "", inner)
        k = split(inner, a, " ")
        if (a[1] != "" && a[1] != "+yolo") mode = a[1]
        for (j = 1; j <= k; j++) if (a[j] == "+yolo") yolo = "on"
        # The bracket ends at its closing "]" in the line itself, wherever the
        # hand-written spacing put it - not at length(joined-tokens).
        close_at = index(rest, "]")
        rest = close_at > 0 ? substr(rest, close_at + 1) : ""
        sub(/^[ \t]+/, "", rest)
      }
      sub(/^-[ \t]+/, "", rest)
      added = ""; desc = rest
      if (match(rest, /\(added [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)[ \t]*$/)) {
        added = substr(rest, RSTART + 7, 10)
        desc = substr(rest, 1, RSTART - 1)
      }
      desc = trim(desc)
      if (!(name in seen)) {
        seen[name] = 1
        n++
        order[n] = name
        pmode[name] = mode; pyolo[name] = yolo
        pdesc[name] = desc; padded[name] = added
        pintent[name] = ""
      }
      current = name
      next
    }
    {
      t = trim($0)
      if (current != "" && t ~ /^intent:[ \t]*/) {
        v = t
        sub(/^intent:[ \t]*/, "", v)
        pintent[current] = v
      }
    }
    END {
      if (want_mode == "lookup") {
        if (want_name in seen) print pmode[want_name], pyolo[want_name]
      } else {
        for (i = 1; i <= n; i++) {
          nm = order[i]
          printf "%s%s%s%s%s%s%s%s%s%s%s\n", nm, fs31, pmode[nm], fs31, pyolo[nm], fs31, pdesc[nm], fs31, padded[nm], fs31, pintent[nm]
        }
      }
    }
  ' "$reg"
}

fm_project_registry_lookup() {  # <registry-file> <name>
  fm_project_registry_parse "$1" lookup "$2"
}

fm_project_registry_dump() {  # <registry-file>
  fm_project_registry_parse "$1" dump
}
