#!/usr/bin/env bash
# session-bind.sh — tie the running agent session to a project workstream, so the hooks reload the RIGHT
# lane after a compaction (cwd alone is ambiguous: a project root with many active lanes).
#
#   session-bind.sh <project-state-dir> [<workstream>]   checkin calls this (no workstream = project home)
#   session-bind.sh --owner-pid                           print the owning claude/codex process id
#
# Binding = $ROOT/.sessions/pid-<owner-pid>.json. The Bash tool and every hook are children of the same
# claude/codex process, so both resolve the same owner pid. hook-autolog.sh copies the binding under the
# hook's session_id the first time it sees it, so a resumed session (new pid) keeps its lane.
# A prompt that invokes a lane (`/<p>-<ws>`, `/<p> checkin <ws>`) is bound by the UserPromptSubmit hook
# directly. NEVER errors, prints nothing on success.
set -u

owner_pid() {
  [ -n "${PWR_OWNER_PID:-}" ] && { echo "$PWR_OWNER_PID"; return 0; }   # tests / wrappers
  local a="$PPID" i=0 c
  while [ -n "$a" ] && [ "$a" != 0 ] && [ "$a" != 1 ] && [ "$i" -lt 12 ]; do
    c=$(ps -o comm= -p "$a" 2>/dev/null)
    case "${c##*/}" in
      claude|claude-code|codex|codex-*|kimi|kimi-code) echo "$a"; return 0 ;;
    esac
    a=$(ps -o ppid= -p "$a" 2>/dev/null | tr -d ' ')
    i=$((i + 1))
  done
  return 1
}

if [ "${1:-}" = "--owner-pid" ]; then owner_pid; exit 0; fi

PDIR="${1:-}"; WS="${2:-}"
[ -n "$PDIR" ] || exit 0
PDIR="${PDIR/#\~/$HOME}"
[ -d "$PDIR" ] || exit 0
PID="$(owner_pid)" || exit 0
[ -n "$WS" ] && [ ! -f "$PDIR/workstreams/$WS/stream.json" ] && { echo "session-bind: no workstream '$WS' in $PDIR" >&2; exit 0; }

POINTER="${XDG_CONFIG_HOME:-$HOME/.config}/project-with-reflect/root"
if [ -n "${PROJECT_WITH_REFLECT_ROOT:-}" ]; then ROOT="$PROJECT_WITH_REFLECT_ROOT"
elif [ -f "$POINTER" ]; then ROOT="$(cat "$POINTER" 2>/dev/null)"
else ROOT="$HOME/.project-with-reflect"; fi
ROOT="${ROOT/#\~/$HOME}"
mkdir -p "$ROOT/.sessions" 2>/dev/null || exit 0
python3 - "$ROOT/.sessions/pid-$PID.json" "$(basename "$PDIR")" "$WS" "$PID" "$PWD" <<'PY' 2>/dev/null || true
import json, os, sys, datetime
out, project, ws, pid, cwd = sys.argv[1:6]
b = {"project": project, "workstream": ws or None, "how": "checkin", "cwd": cwd, "owner_pid": pid,
     "at": datetime.datetime.now().isoformat(timespec="seconds")}
tmp = out + ".tmp"
json.dump(b, open(tmp, "w"), indent=1)
os.replace(tmp, out)
PY
exit 0
