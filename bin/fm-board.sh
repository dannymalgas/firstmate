#!/usr/bin/env bash
# fm-board.sh - start the fleet status board beside this firstmate home.
#
# Started on demand, in the style of firstmate's other scripts (docs/enhancements/
# 01-fleet-status-board-spec.md section 6.5). It keeps running independently of
# any firstmate session - closing this terminal does not stop it, because
# bin/fm-board.mjs explicitly ignores SIGHUP (the signal a closed terminal
# sends its foreground process); without that, Node resets SIGHUP to its
# default disposition on startup and the process dies the moment its
# controlling terminal goes away, even under nohup. Stop it yourself (Ctrl-C,
# or kill the printed PID) when you are done. Session start never mentions it
# and never starts it for you.
#
# All logic lives in the single node script bin/fm-board.mjs (node standard
# library only - no package.json, no npm install). This wrapper only resolves
# FM_HOME the same way every other command does, validates the runtime, and
# execs the node process so `bin/fm-board.sh` is the same shape of entry point
# as every other captain-facing command in this repo.
#
# Usage:
#   fm-board.sh [--port <n>] [--bind <addr>]
#
# --port defaults to 4756 (env FM_BOARD_PORT).
# --bind defaults to 127.0.0.1 (env FM_BOARD_BIND) - loopback-only until you
#   choose to expose it further (a private tunnel to this machine, per section
#   8.3); 0.0.0.0 binds every interface, which the printed URL then reports
#   using this machine's own LAN address for convenience.
#
# The printed URL carries a secret, generated once and persisted under this
# home's state/board-secret (mode 0600, gitignored, never committed). Nothing
# reads or answers without it (section 6.6). Delete that file to rotate it.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export FM_HOME="${FM_HOME:-$FM_ROOT}"

usage() {
  cat <<'EOF'
usage: fm-board.sh [--port <n>] [--bind <addr>]

Start the fleet status board for this firstmate home (FM_HOME).
Prints a URL carrying the login secret, then serves the page until stopped.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --port) shift; export FM_BOARD_PORT=${1:?--port requires a value}; shift ;;
    --bind) shift; export FM_BOARD_BIND=${1:?--bind requires a value}; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

if [ ! -d "$FM_HOME" ]; then
  echo "error: FM_HOME '$FM_HOME' is not a directory" >&2
  exit 1
fi
command -v node >/dev/null 2>&1 || { echo "fm-board: node not found" >&2; exit 1; }

exec node "$SCRIPT_DIR/fm-board.mjs"
