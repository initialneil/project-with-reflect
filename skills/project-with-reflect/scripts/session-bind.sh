#!/usr/bin/env bash
# session-bind.sh — tie the running agent session to a project workstream, so the hooks reload the RIGHT
# lane after a compaction (cwd alone is ambiguous: a project root with many active lanes).
#
#   session-bind.sh [--guest] <project-state-dir> [<workstream>]   no workstream = project home
#   session-bind.sh --owner-pid                           print the owning claude/codex process id
#
# Codex exposes CODEX_THREAD_ID to shell tools. Bind by thread ID because desktop threads can share
# a process. For Claude Code, the hook pins the owner PID binding to the hook's session_id on first use.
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

MODE=work
if [ "${1:-}" = "--guest" ]; then MODE=guest; shift; fi
PDIR="${1:-}"; WS="${2:-}"
[ -n "$PDIR" ] || exit 0
PDIR="${PDIR/#\~/$HOME}"
[ -d "$PDIR" ] || exit 0
SID="${CODEX_THREAD_ID:-}"
PID=""
if [ -n "$SID" ]; then
  case "$SID" in *[!a-zA-Z0-9_-]*) exit 0 ;; esac
  KEY="$SID"
else
  PID="$(owner_pid)" || exit 0
  KEY="pid-$PID"
fi
[ -n "$WS" ] && [ ! -f "$PDIR/workstreams/$WS/stream.json" ] && { echo "session-bind: no workstream '$WS' in $PDIR" >&2; exit 0; }

POINTER="${XDG_CONFIG_HOME:-$HOME/.config}/project-with-reflect/root"
if [ -n "${PROJECT_WITH_REFLECT_ROOT:-}" ]; then ROOT="$PROJECT_WITH_REFLECT_ROOT"
elif [ -f "$POINTER" ]; then ROOT="$(cat "$POINTER" 2>/dev/null)"
else ROOT="$HOME/.project-with-reflect"; fi
ROOT="${ROOT/#\~/$HOME}"
mkdir -p "$ROOT/.sessions" 2>/dev/null || exit 0
python3 - "$ROOT/.sessions/$KEY.json" "$(basename "$PDIR")" "$WS" "$PID" "$PWD" "$SID" "$MODE" <<'PY' 2>/dev/null || true
import json, os, sys, datetime
out, project, ws, pid, cwd, sid, mode = sys.argv[1:]
b = {"project": project, "workstream": ws or None, "how": "checkin", "cwd": cwd, "owner_pid": pid,
     "session_id": sid, "mode": mode, "at": datetime.datetime.now().isoformat()}
tmp = out + ".tmp"
json.dump(b, open(tmp, "w"), indent=1)
os.replace(tmp, out)
PY
exit 0
