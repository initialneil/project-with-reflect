#!/usr/bin/env bash
# project-with-reflect — the hook core. ALWAYS exits 0; never breaks a tool call, a turn or a compaction.
# Gated on registry.json: speaks only inside a registered project (its repo, a lane worktree, or its vault
# state dir), silent everywhere else. Platform output shaping lives in hook.sh (Claude Code) and
# codex-hook-adapter.sh (Codex); this script prints plain text (or, for `stop`, a JSON decision).
#
#   --context=userprompt   UserPromptSubmit: bind this session to a lane when the prompt invokes one
#                          (checkin or guest-checkin, including aliases and Codex/Kimi forms).
#   --context=precompact   PreCompact: write .compact-checkpoint.json; print summarizer instructions
#                          (Claude Code feeds PreCompact stdout to the compaction summarizer).
#   --context=sessionstart SessionStart(compact): the recovery gate — tidy the summary's carry-over to
#                          disk, head-first checkin with the lane head INLINED, then resume.
#   --context=stop         Stop: round-done check — at most once per lane per day, when the head is
#                          clearly behind the work, ask for one short head refresh (JSON block).
#   --context=pretool|postwrite|posttool   legacy per-tool nudges (kept for Kimi Code's config.toml).
# POSIX sh entry (invoked via `sh`); no `set -e` so a hiccup can never break the tool.
[ "${PROJECT_WITH_REFLECT_HOOKS_DISABLED:-}" = "1" ] && exit 0
CTX="${1#--context=}"
INPUT="$(cat)"   # consume the hook's stdin JSON once

# Fast paths — these events fire constantly; bail before python unless there is something to do.
case "$CTX" in
  posttool)   printf '%s' "$INPUT" | grep -q 'git commit' || exit 0 ;;
  userprompt) printf '%s' "$INPUT" | grep -q '[/$]' || exit 0 ;;
esac

# Root resolution: env > saved pointer > legacy default (mirrors common.sh, inlined).
POINTER="${XDG_CONFIG_HOME:-$HOME/.config}/project-with-reflect/root"
if [ -n "${PROJECT_WITH_REFLECT_ROOT:-}" ]; then ROOT="$PROJECT_WITH_REFLECT_ROOT"
elif [ -f "$POINTER" ]; then ROOT="$(cat "$POINTER" 2>/dev/null)"
else ROOT="$HOME/.project-with-reflect"; fi
case "$ROOT" in "~"*) ROOT="$HOME${ROOT#\~}" ;; esac

command -v python3 >/dev/null 2>&1 || exit 0
OWNER_PID=""
if [ "${PWR_HOOK_AGENT:-}" != codex ]; then
  OWNER_PID="$(bash "$(dirname "$0")/session-bind.sh" --owner-pid 2>/dev/null || true)"
fi
# Pass the payload as an argv, NOT via stdin: `python3 -` reads its program from the heredoc on stdin.
python3 - "$CTX" "$ROOT" "$INPUT" "$OWNER_PID" <<'PY' 2>/dev/null || true
import sys, json, os, re, time, datetime
ctx, root, raw, owner_pid = (sys.argv[1:5] + ["", "", "", ""])[:4]
try:
    data = json.loads(raw)
except Exception:
    sys.exit(0)
cwd = (data.get("cwd") or os.getcwd() or "").rstrip("/")
session_id = data.get("session_id") or ""
if not re.fullmatch(r"[A-Za-z0-9_-]+", session_id):
    session_id = ""
is_codex = os.environ.get("PWR_HOOK_AGENT") == "codex"
try:
    reg = json.load(open(os.path.join(root, "registry.json")))
except Exception:
    sys.exit(0)
projects = reg.get("projects") or {}
sessions_dir = os.path.join(root, ".sessions")
today = datetime.date.today()

def state_of(name, meta):
    # legacy registries carry an absolute "dir" (maybe another machine's); new ones derive it
    d = os.path.expanduser(meta.get("dir") or "")
    return d if d and os.path.isdir(d) else os.path.join(root, "projects", name)

def streams_of(state_dir):
    out = {}
    wdir = os.path.join(state_dir, "workstreams")
    try:
        names = sorted(os.listdir(wdir))
    except Exception:
        return out
    for s in names:
        try:
            out[s] = json.load(open(os.path.join(wdir, s, "stream.json")))
        except Exception:
            pass
    return out

def under(path, base):
    base = (base or "").rstrip("/")
    return bool(base) and (path == base or path.startswith(base + "/"))

def read(p, limit=None):
    try:
        with open(p, encoding="utf-8", errors="replace") as f:
            return f.read() if limit is None else f.read(limit)
    except Exception:
        return ""

# ---- session binding (deterministic lane resolution) -------------------------------------------
def load_binding():
    """Newest of the session_id binding and the owner-pid binding (a mid-session checkin to another
    lane writes the pid one); a pid binding is then pinned under the session_id so resume keeps it."""
    found = []
    for key in ([session_id] if session_id else []) + ([f"pid-{owner_pid}"] if owner_pid else []):
        try:
            b = json.load(open(os.path.join(sessions_dir, key + ".json")))
            if b.get("project") in projects:
                found.append((b.get("at") or "", key, b))
        except Exception:
            pass
    if not found:
        return None
    at, key, b = max(found, key=lambda t: t[0])
    if session_id and key != session_id:
        try:
            os.makedirs(sessions_dir, exist_ok=True)
            b2 = dict(b, session_id=session_id)
            json.dump(b2, open(os.path.join(sessions_dir, session_id + ".json"), "w"), indent=1)
        except Exception:
            pass
    return b

def save_binding(project, stream, mode):
    try:
        os.makedirs(sessions_dir, exist_ok=True)
        b = {"project": project, "workstream": stream, "how": "prompt", "mode": mode, "cwd": cwd,
             "session_id": session_id, "owner_pid": owner_pid,
             "at": datetime.datetime.now().isoformat()}
        for key in ([session_id] if session_id else []) + ([f"pid-{owner_pid}"] if owner_pid else []):
            tmp = os.path.join(sessions_dir, key + ".json.tmp")
            with open(tmp, "w") as f:
                json.dump(b, f, indent=1)
            os.replace(tmp, os.path.join(sessions_dir, key + ".json"))
        # prune bindings older than 30 days (cheap, bounded)
        cutoff = time.time() - 30 * 86400
        for n in os.listdir(sessions_dir):
            p = os.path.join(sessions_dir, n)
            if os.path.getmtime(p) < cutoff:
                os.remove(p)
    except Exception:
        pass

if ctx == "userprompt":
    prompt = (data.get("prompt") or "").strip()
    # Project, workstream alias or meta-skill. Only the command position can change modes.
    first = prompt.splitlines()[0] if prompt else ""
    if first.startswith("/skill:"):  # Kimi Code
        first = "/" + first[len("/skill:"):]
    if is_codex:
        # Desktop also sends skill mentions as [$name](path).
        first = re.sub(r"^\[(\$[A-Za-z0-9][A-Za-z0-9._-]*)\]\([^\n]*?\)(?=\s|$)", r"\1", first)
    m = re.match(r"^([/$])([A-Za-z0-9][A-Za-z0-9._-]*)(?:\s+(.*))?$", first)
    if not m or (m.group(1) == "$" and not is_codex):
        sys.exit(0)
    cmd, rest = m.group(2), (m.group(3) or "").split()
    actions = ("checkin", "guest-checkin")
    if cmd == "project-with-reflect" and len(rest) >= 2 and rest[0] in actions:
        cmd, rest = rest[1], [rest[0]] + rest[2:]
    hit = None
    action = None
    for name in sorted(projects, key=len, reverse=True):
        if cmd != name and not cmd.startswith(name + "-"):
            continue
        st = streams_of(state_of(name, projects[name]))
        if cmd == name:
            if rest and rest[0] in actions:
                action = rest[0]
                ws = next((w for w in rest[1:] if not w.startswith("-")), None)
                hit = (name, ws if ws in st else None)     # bare checkin = project home
            elif rest and rest[0] in st:
                hit = (name, rest[0])
                action = rest[1] if len(rest) > 1 else None
            break
        if cmd[len(name) + 1:] in st:
            hit = (name, cmd[len(name) + 1:])
            action = rest[0] if rest else None
            break
    if hit:
        # A guest asking /<p>-<ws> status (or for an edit) stays a guest. Older bindings
        # without a mode continue to work as before. An explicit checkin switches back.
        if action in actions:
            mode = "guest" if action == "guest-checkin" else "work"
        else:
            mode = (load_binding() or {}).get("mode", "work")
        save_binding(*hit, mode)
    sys.exit(0)   # userprompt never prints

# ---- which project / lane is this session in? --------------------------------------------------
binding = load_binding()
guest = bool(binding and binding.get("mode") == "guest")
if guest and ctx not in ("precompact", "sessionstart"):
    # Leave the owner's daily Stop marker and legacy per-tool logging nudges alone.
    sys.exit(0)
match = meta = None
stream = None
if binding:
    match = binding["project"]; meta = projects[match]; stream = binding.get("workstream")
else:
    cwd_real = os.path.realpath(cwd) if cwd else cwd
    best = -1
    for name, m in projects.items():
        sd = state_of(name, m)
        bases = [os.path.expanduser(b) for b in (m.get("repo"), sd) if b]
        for st in streams_of(sd).values():
            if st.get("worktree_path"):
                bases.append(os.path.expanduser(st["worktree_path"]))
        bases += [os.path.realpath(b) for b in bases]   # root is often reached via a symlink
        for base in bases:
            base = base.rstrip("/")
            if len(base) > best and (under(cwd, base) or under(cwd_real, base)):
                match, meta, best = name, m, len(base)
    if not match:
        sys.exit(0)   # not in a registered project → stay silent
state_dir = state_of(match, meta or {})
streams = streams_of(state_dir)
if not binding:
    cwd_real = os.path.realpath(cwd) if cwd else cwd
    for s, st in streams.items():                     # cwd inside a lane's vault folder or worktree
        wt = os.path.expanduser(st.get("worktree_path") or "")
        lane_dir = os.path.join(state_dir, "workstreams", s)
        if any(under(c, b) for c in (cwd, cwd_real) for b in (wt, lane_dir, os.path.realpath(lane_dir))):
            stream = s; break
    if not stream:
        active = [s for s, st in streams.items() if st.get("status") == "active"]
        if len(active) == 1:
            stream = active[0]
if stream and stream not in streams:
    stream = None

stream_dir = os.path.join(state_dir, "workstreams", stream) if stream else ""
head_p = os.path.join(stream_dir, f"{stream}.md") if stream else ""
log_p = os.path.join(stream_dir, "log.md") if stream else ""
plan_p = os.path.join(stream_dir, "plan-log.md") if stream else ""
checkpoint = os.path.join(stream_dir, ".compact-checkpoint.json") if stream else ""
head = read(head_p) if head_p else ""

def head_stamp():
    m = re.search(r"Last updated:[^0-9]*(\d{4}-\d{2}-\d{2})", head)
    try:
        return datetime.date.fromisoformat(m.group(1)) if m else None
    except Exception:
        return None

def mdate(p):
    try:
        return datetime.date.fromtimestamp(os.path.getmtime(p))
    except Exception:
        return None

def section(text, pat):
    """Body of the first `## <pat>` section (any localization), without the header."""
    m = re.search(rf"^## [^\n]*(?:{pat})[^\n]*\n(.*?)(?=^## |\Z)", text, re.M | re.S)
    return m.group(1).strip() if m else ""

def pwf_plan_files():
    """The lane's OWN live pwf plan only: under the lane's code dir, or the plan the head's
    `plan: .planning/<id>` names. A stray plan elsewhere (e.g. an old one at the project root) is
    never offered — pointing a recovered session at another task's plan is how drift starts."""
    roots = []
    st = streams.get(stream) or {}
    for r in (st.get("worktree_path"), st.get("code_dir")):
        r = os.path.expanduser(r or "")
        if r and os.path.isdir(r):
            roots.append(r)
    named = None
    m = re.search(r"plan:\s*`?(\.planning/[A-Za-z0-9._-]+)", head)
    if m:
        named = m.group(1)
    for r in roots + ([cwd] if named else []):
        pd = None
        if named and os.path.isfile(os.path.join(r, named, "task_plan.md")):
            pd = os.path.join(r, named)
        elif r in roots:
            pid = read(os.path.join(r, ".planning", ".active_plan")).strip()
            if pid and os.path.isfile(os.path.join(r, ".planning", pid, "task_plan.md")):
                pd = os.path.join(r, ".planning", pid)
        if pd:
            return [p for p in (os.path.join(pd, "task_plan.md"), os.path.join(pd, "progress.md")) if os.path.isfile(p)]
    return []

def automemory_lines():
    """Claude Code's auto-memory index for this cwd — it loads only the first 200 lines."""
    slug = re.sub(r"[^A-Za-z0-9]", "-", cwd)
    p = os.path.expanduser(f"~/.claude/projects/{slug}/memory/MEMORY.md")
    t = read(p)
    return (t.count("\n"), p) if t else (0, p)

def warnings():
    w = []
    s, lg = head_stamp(), mdate(log_p) if log_p else None
    if head and s and (today - s).days >= 3:
        w.append(f"head last updated {s} ({(today - s).days} days ago)" + (f"; log.md touched {lg}" if lg and lg > s else "")
                 + " → refresh its ## Now / ## Next Step / ## Built & settled in the tidy step")
    try:
        kb = os.path.getsize(log_p) // 1024 if log_p else 0
        if kb > 256:
            w.append(f"log.md is {kb} KB — nobody re-reads that; run `/{match} reflect` soon to distill + archive it")
    except Exception:
        pass
    if not is_codex:
        n, p = automemory_lines()
        if n > 200:
            w.append(f"Claude auto-memory index {p} has {n} lines; only the first 200 load — "
                     f"newer rules are invisible. Dedupe it / fold lane facts into the head or lessons (reflect does this)")
    return w

# ---- precompact: checkpoint + summarizer instructions ------------------------------------------
if ctx == "precompact":
    if guest:
        # The per-lane checkpoint belongs to the working session. The guest's own
        # binding already survives compaction, including when Codex has no summary API.
        if not is_codex:
            print(f"Keep guest-checkin for project '{match}', {stream or 'project home'}. "
                  "Preserve the user's request to this guest, its progress and any outstanding questions. "
                  "The lane plan and jobs belong to the working session. Resume only the guest request or wait.")
        sys.exit(0)
    if checkpoint:
        payload = {"schema": 2, "project": match, "workstream": stream, "cwd": cwd,
                   "trigger": data.get("trigger"), "session_id": session_id,
                   "transcript_path": data.get("transcript_path"),
                   "at": datetime.datetime.now().isoformat(timespec="seconds"),
                   "durable_memory": [p for p in (head_p, plan_p, log_p,
                                      os.path.join(state_dir, "decisions.md")) if p] + pwf_plan_files()}
        try:
            tmp = checkpoint + ".tmp"
            with open(tmp, "w") as f:
                json.dump(payload, f, indent=2); f.write("\n")
            os.replace(tmp, checkpoint)
        except Exception:
            pass
    if is_codex:
        sys.exit(0)
    lane = f"workstream '{stream}'" if stream else "no workstream bound yet"
    settled = section(head, r"Built|已建|定案")[:1500] if head else ""
    out = [f"Summary instructions from project-with-reflect (project '{match}', {lane}).",
           "End the summary with a section titled \"PWR carry-over\". Keep these items without dropping any, "
           "verbatim where the wording matters:",
           "- project, workstream, cwd, code dir and branch;",
           "- every decision made in this conversation, with its reason;",
           "- every rule, preference or correction the user stated (exact wording);",
           "- every artifact built or polished (UI page, board, service, report, script, doc) with its path or URL. "
           "Later work must extend these, never rebuild them;",
           "- options or questions put to the user that still await an answer (exact wording);",
           "- session-only watches, crons, monitors and background jobs (ids and what they watch);",
           "- failed attempts not to repeat;",
           "- the exact next step."]
    if settled:
        out.append("Already settled for this workstream (keep these in the summary too):\n" + settled)
    print("\n".join(out))
    sys.exit(0)

# ---- sessionstart(compact): the recovery gate -------------------------------------------------
if ctx == "sessionstart":
    carry_over = "the compaction summary and surviving context" if is_codex else "the summary's \"PWR carry-over\""
    if not stream and not guest:
        active = [s for s, st in streams.items() if st.get("status") == "active"]
        print(f"[project-with-reflect] COMPACTION RECOVERY for project '{match}' — no workstream is bound to this "
              f"session, so the lane memory could not be reloaded. Before continuing: if this conversation was working "
              f"on a workstream, run `/{match} checkin <workstream>` (head-first; it binds the session so the next "
              f"compaction reloads it automatically). Active workstreams: {', '.join(active) or '—'}. "
              f"Then persist anything from {carry_over} that is not on disk yet.")
        sys.exit(0)
    budget = 6000
    body = head.strip()
    if len(body) > budget:
        body = body[:budget].rsplit("\n", 1)[0] + f"\n… (head truncated — read {head_p} for the rest)"
    if guest:
        target = f"{match} guest-checkin" + (f" {stream}" if stream else "")
        print(f"[project-with-reflect] GUEST — /{target}. Stay a guest until an explicit checkin. "
              "Reload context and relevant lessons. The lane's instructions, plan, handoffs, teammates and jobs "
              "are background only. Do not tidy shared state, adopt tasks, acknowledge handoffs or restart monitors. "
              "Resume only this guest's explicit request (including edits), otherwise wait for the user.")
        if body:
            print(f"--- lane head for reference: {head_p} ---\n{body}\n--- end of head ---")
        else:
            print(f"Re-ground from {state_dir} with /{target}. Report missing or stale state without repairing it.")
        sys.exit(0)
    w = warnings()
    plan = pwf_plan_files()
    lines = [
        f"[project-with-reflect] COMPACTION RECOVERY — project '{match}', workstream '{stream}'. "
        "Disk is authoritative; the summary above is a lossy cache. One short pass before resuming:",
        f"1. TIDY. Write to disk whatever {carry_over} holds that is not there yet: decisions → "
        f"the lane log.md (one line each; settled ones also → decisions.md); artifacts built or polished → the head's "
        "\"## Built & settled\" (name + path/URL, one line each); user rules → the right lesson; open questions to the "
        "user + the next step → the head's ## Now / ## Next Step. Bump the head stamp `by compact-tidy`.",
        "2. CHECKIN, head-first. The lane head is inlined below. Adopt its Basics/working pattern; open the 1–2 lessons "
        "its Read-when routes the current step to. Before creating any UI, page, service or doc, check \"Built & settled\" "
        "and extend what exists.",
        "3. Say a 3-line reboot (where · next step · risks), then resume the exact interrupted step. Do not redo finished work.",
    ]
    if w:
        lines.append("Warnings: " + " | ".join(w))
    if plan:
        lines.append("Live task plan (pwf) for this lane: " + ", ".join(plan))
    lines.append(f"Also on disk if needed: {plan_p} (goal/plan + 📥 handoffs), {os.path.join(state_dir, 'decisions.md')}.")
    lines.append(f"--- lane head: {head_p} ---\n{body}\n--- end of head ---")
    print("\n".join(lines))
    sys.exit(0)

# ---- stop: round-done check (once per lane per day, only when clearly behind) ------------------
if ctx == "stop":
    if data.get("stop_hook_active") or not stream or not head:
        sys.exit(0)
    s = head_stamp()
    lg = mdate(log_p)
    tp = data.get("transcript_path") or ""
    active_today = mdate(tp) == today if tp else True
    behind = s is not None and ((lg and (lg - s).days >= 1) or ((today - s).days >= 3 and active_today))
    if not behind:
        sys.exit(0)
    marker = os.path.join(stream_dir, ".round-done-nudge")
    if read(marker).strip() == today.isoformat():
        sys.exit(0)
    try:
        with open(marker, "w") as f:
            f.write(today.isoformat() + "\n")
    except Exception:
        sys.exit(0)
    print(json.dumps({"decision": "block", "reason":
        f"project-with-reflect round-done check (at most once a day): the '{stream}' head ({head_p}) was last updated "
        f"{s}" + (f", log.md {lg}" if lg else "") + ". Before stopping, in one short step: refresh the head's ## Now, "
        "## Next Step and ## Built & settled (artifacts built or polished, with paths), log any unlogged decisions to "
        "log.md, and bump the stamp `by round-done`. If nothing changed since the stamp, just bump it. Then stop."}))
    sys.exit(0)

# ---- legacy per-tool nudges (Kimi Code wires these) --------------------------------------------
if ctx == "pretool":
    cmd = ((data.get("tool_input") or {}).get("command")) or ""
    risky = ("git rebase", "git reset", "git merge", "git push", "rm ", "mv ", "python", "npm ", "pnpm ",
             "yarn ", "pytest", "make", "cargo", "gh pr", "scripts/publish.sh")
    if any(t in cmd for t in risky):
        print(f"[project-with-reflect] Before this action in '{match}', make sure the current plan/decisions "
              f"are fresh in context. If it fails, log the attempt and change the next approach.")
elif ctx == "postwrite":
    print(f"[project-with-reflect] File changed in '{match}'. If this completed a step or surfaced a finding, "
          f"update disk memory now: `/{match} note \"<progress/error/finding>\"` or `/{match} record \"<durable result>\"`.")
elif ctx == "posttool":
    cmd = ((data.get("tool_input") or {}).get("command")) or ""
    if "git commit" in cmd:
        print(f"[project-with-reflect] Committed in '{match}'. Log one line now — "
              f"`/{match} note \"<what this commit accomplished + why>\"`.")
PY
exit 0
