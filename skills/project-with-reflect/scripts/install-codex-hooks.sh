#!/bin/sh
# Install the global hooks for a user-scope Codex skill installation.
set -eu
CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
ADAPTER="$CODEX_DIR/skills/project-with-reflect/scripts/codex-hook-adapter.sh"
if [ ! -f "$ADAPTER" ]; then
  echo "Install the project-with-reflect skill in $CODEX_DIR/skills first." >&2
  exit 1
fi

python3 - "$CODEX_DIR/hooks.json" "$ADAPTER" <<'PY'
import json
import os
from pathlib import Path
from shlex import quote
import sys
from tempfile import NamedTemporaryFile

path, adapter = map(Path, sys.argv[1:])
path = path.resolve()
config = json.loads(path.read_text()) if path.exists() else {}
hooks = config.setdefault("hooks", {})
before = json.dumps(config)

for event, context, matcher, status in (
    ("UserPromptSubmit", "userprompt", None, None),
    ("PreCompact", "precompact", None, "Checkpointing project memory"),
    ("SessionStart", "sessionstart", "compact", "Re-grounding project memory after compaction"),
    ("Stop", "stop", None, None),
):
    command = f"sh {quote(str(adapter.absolute()))} {context}"
    groups = hooks.setdefault(event, [])
    if any(group.get("matcher") == matcher and any(
        handler.get("command") == command for handler in group["hooks"]
    ) for group in groups):
        continue
    handler = {"type": "command", "command": command, "timeout": 15 if status else 10}
    if status:
        handler["statusMessage"] = status
    if event == "SessionStart":
        handler["additionalContextLimit"] = 5000
    group = {"hooks": [handler]}
    if matcher:
        group["matcher"] = matcher
    groups.append(group)

if json.dumps(config) != before:
    with NamedTemporaryFile(mode="w", dir=path.parent, prefix=".pwr-hooks-", delete=False) as f:
        json.dump(config, f, indent=2)
        f.write("\n")
    os.replace(f.name, path)
    print(f"Installed project-with-reflect hooks in {path}")
else:
    print(f"project-with-reflect hooks already installed in {path}")
PY
