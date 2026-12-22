"""Run with python3. Exercise installed skill surfaces and two sessions sharing one lane."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
scripts = repo / "skills/project-with-reflect/scripts"


def check(home):
    root = home / "Shared vault"
    code = home / "code"
    code.mkdir()
    env = dict(PATH=os.environ["PATH"], HOME=str(home), PROJECT_WITH_REFLECT_ROOT=str(root),
               DAIMON_SKILLS_DIR=str(home / "desktop-skills"))

    def run(*args, payload=None, **extra):
        result = subprocess.run(args, env={**env, **extra}, cwd=code, input=json.dumps(payload),
                                capture_output=True, text=True, check=True)
        assert not result.stderr, result.stderr
        return result.stdout.strip()

    project = root / "projects/my-app"
    lane = project / "workstreams/main"
    run("bash", scripts / "register-project.sh", "my-app", code)
    run("bash", scripts / "gen-command.sh", "my-app", "main", "workstream", project)
    for base in (".claude", ".codex", ".agents", ".kimi-code", "desktop-skills"):
        skills = home / base if base == "desktop-skills" else home / base / "skills"
        alias = (home / ".claude/commands/my-app-main.md" if base == ".claude"
                 else skills / "my-app-main/SKILL.md")
        assert "guest-checkin" in alias.read_text(), alias
        assert "session-bind.sh --guest" in (skills / "my-app/SKILL.md").read_text(), base
    print("OK generated project and alias on Claude, Codex, Kimi Code and Kimi Work")
    for entry in ("AGENTS.md", ".cursor/rules/project-with-reflect.mdc", ".gemini/GEMINI.md",
                  ".opencode/AGENTS.md", ".continue/prompts/project-with-reflect.md",
                  ".github/copilot-instructions.md"):
        instructions = (repo / entry).read_text()
        assert "guest-checkin" in instructions and "skills/project-with-reflect/SKILL.md" in instructions
    print("OK guest instructions for generic agents, Cursor, Gemini, OpenCode, Continue and Copilot")

    (lane / "main.md").write_text("# main\nLast updated: 2000-01-01\n## Jobs\nowner-only-monitor\n")
    (lane / "plan-log.md").write_text("### 2026-01-01 📥 from research\n- [ ] pending task\n")
    checkpoint = lane / ".compact-checkpoint.json"
    marker = lane / ".round-done-nudge"

    def snapshot():
        return {p.name: p.read_bytes() for p in lane.iterdir() if p.is_file()}

    def binding(sid):
        return json.loads((root / ".sessions" / (sid + ".json")).read_text())

    for agent, prefix in (("codex", "$"), ("claude", "/"), ("kimi", "/skill:")):
        owner, guest = agent + "-A", agent + "-B"
        hook = repo / ".kimi-code/hooks/project-with-reflect.sh" if agent == "kimi" else scripts / "hook.sh"
        plugin = {"PLUGIN_ROOT" if agent == "codex" else "CLAUDE_PLUGIN_ROOT": str(repo)}

        def event(sid, kind, prompt="", **kw):
            pid = "100" if sid == owner or agent == "codex" else "200"
            return run("sh", hook, kind, payload=dict(session_id=sid, cwd=str(code), prompt=prompt, **kw),
                       PWR_OWNER_PID=pid, **plugin)

        if marker.exists():
            marker.unlink()
        event(owner, "userprompt", prefix + "my-app checkin main")
        event(owner, "precompact", trigger="manual")
        assert json.loads(checkpoint.read_text())["session_id"] == owner
        before = snapshot()
        for cmd in ("my-app guest-checkin main", "my-app-main guest-checkin",
                    "project-with-reflect guest-checkin my-app main"):
            event(guest, "userprompt", prefix + cmd)
            b = binding(guest)
            assert (b["project"], b["workstream"], b["mode"]) == ("my-app", "main", "guest")
            event(guest, "userprompt", prefix + "my-app-main status")
            event(guest, "userprompt", prefix + "my-app-main fix the log")
            assert binding(guest)["mode"] == "guest"
        assert binding(owner)["mode"] == "work"
        summary = event(guest, "precompact", trigger="auto")
        assert ("guest-checkin" in summary if agent != "codex" else not summary)
        assert not event(guest, "stop")
        if agent == "kimi":
            assert not event(guest, "postwrite")
            assert not event(guest, "posttool", tool_input={"command": "git commit"})
            assert json.loads(event(guest, "pretool", tool_input={"command": "git push"})) == {"decision": "allow"}
        else:
            def recovery(sid):
                return json.loads(event(sid, "sessionstart", source="compact"))["hookSpecificOutput"]["additionalContext"]
            restored = recovery(guest)
            assert "guest-checkin main" in restored and "owner-only-monitor" in restored
            assert "TIDY" not in restored and "TIDY" in recovery(owner)
            event(guest, "userprompt", prefix + "my-app guest-checkin")
            assert binding(guest)["workstream"] is None and "GUEST" in recovery(guest)
        assert before == snapshot()
        assert json.loads(event(owner, "stop"))["decision"] == "block" and marker.exists()
        event(guest, "userprompt", prefix + "my-app-main checkin")
        assert binding(guest)["mode"] == "work"
        print("OK", agent, "guest isolation, follow-ups and return to work")

    # Natural language checkins bind explicitly. A resumed Claude session has a different PID.
    bind = scripts / "session-bind.sh"
    run("bash", bind, "--guest", project, "main", PWR_OWNER_PID="301")
    run("sh", scripts / "hook.sh", "precompact", CLAUDE_PLUGIN_ROOT=str(repo),
        payload={"session_id": "resume"}, PWR_OWNER_PID="301")
    assert "GUEST" in run("sh", scripts / "hook.sh", "sessionstart", CLAUDE_PLUGIN_ROOT=str(repo),
                          payload={"session_id": "resume"}, PWR_OWNER_PID="302")
    run("bash", bind, "--guest", project, "main", CODEX_THREAD_ID="desktop")
    assert binding("desktop")["mode"] == "guest"
    run("bash", bind, project, "main", CODEX_THREAD_ID="desktop")
    assert binding("desktop")["mode"] == "work"
    run("sh", scripts / "codex-hook-adapter.sh", "userprompt",
        payload={"session_id": "desktop", "prompt": "[$my-app](path with spaces) guest-checkin main"})
    assert binding("desktop")["mode"] == "guest"
    print("OK explicit binding, Claude resume and Codex Desktop mentions")

    # Bindings written before v1.1.0 have no mode. A missing head must not promote a guest.
    legacy = root / ".sessions/legacy.json"
    legacy.write_text(json.dumps({"project": "my-app", "workstream": "main"}))
    adapter = scripts / "codex-hook-adapter.sh"
    assert "TIDY" in run("sh", adapter, "sessionstart", payload={"session_id": "legacy"})
    (lane / "main.md").unlink()
    out = run("sh", adapter, "sessionstart", payload={"session_id": "desktop"})
    assert "GUEST" in out and "guest-checkin main" in out and "TIDY" not in out
    assert not (lane / "main.md").exists()
    print("OK legacy working session and missing head")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp))
