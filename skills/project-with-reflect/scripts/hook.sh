#!/bin/sh
# hook.sh <event> — the single entry point the plugin's hooks/hooks.json calls, for every agent.
# Detects the agent and shapes hook-autolog.sh's plain output into that agent's hook protocol.
# Codex sets PLUGIN_ROOT and also exports CLAUDE_PLUGIN_ROOT for compatibility.
# Always exits 0.
EV="$1"
[ -n "$EV" ] || exit 0
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)"
SH="$HERE/hook-autolog.sh"
[ -f "$SH" ] || exit 0

if [ -n "${PLUGIN_ROOT:-}" ] || { [ -z "${CLAUDE_PLUGIN_ROOT:-}" ] && [ "${CLAUDECODE:-}" != "1" ]; }; then
  exec sh "$HERE/codex-hook-adapter.sh" "$EV"
fi

case "$EV" in
  sessionstart)
    # additionalContext reaches the model right after the compaction summary.
    OUT="$(sh "$SH" --context=sessionstart 2>/dev/null || true)"
    [ -n "$OUT" ] || exit 0
    python3 -c 'import json,sys; print(json.dumps({"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":sys.argv[1]}}))' "$OUT"
    ;;
  precompact)
    # Claude Code uses PreCompact stdout as instructions for the compaction summarizer: print plain text.
    sh "$SH" --context=precompact 2>/dev/null || true
    ;;
  stop)
    # hook-autolog prints a JSON {"decision":"block",...} or nothing.
    sh "$SH" --context=stop 2>/dev/null || true
    ;;
  userprompt)
    sh "$SH" --context=userprompt >/dev/null 2>&1 || true
    ;;
  *) cat >/dev/null ;;
esac
exit 0
