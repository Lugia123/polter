#!/usr/bin/env python3
"""One-shot Codex launcher and trusted hook receiver for a dispatched Polter task."""
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
import tempfile
import tomllib


def rpc(method, params=None):
    # Native Polter line RPC, not an MCP tool call attributed to the model.
    with socket.socket(socket.AF_UNIX) as conn:
        conn.settimeout(10)
        conn.connect(os.environ["GHOSTTY_POLTER_SOCKET"])
        with conn.makefile("rwb") as stream:
            def request(name, args):
                stream.write(json.dumps({"method": name, "params": args}).encode() + b"\n")
                stream.flush()
                reply = json.loads(stream.readline(8 * 1024 * 1024))
                if reply.get("ok") is not True:
                    raise ValueError("Polter refused " + name)
                return reply

            request("auth", {"token": os.environ["GHOSTTY_POLTER_TOKEN"], "kind": "hook"})
            return request(method, params or {})


def launch_args(args, state_path, base_url):
    # Appended options are specific to this invocation, not persisted.
    if "--" in args or any(a in ("resume", "exec", "fork", "-p", "--profile") or a.startswith("--profile=") for a in args):
        raise ValueError("requires a fresh interactive Codex launch")
    if any(re.match(r"^(?:notify|model_provider|model_providers(?:\.polter_web)?)(?:\.[^=]+)?\s*=", a)
           for a in args):
        raise ValueError("conflicting launcher config")
    # The adapter may have selected the role's normal model with -m.
    # Keep every hook/approval argument, replace only that model choice.
    filtered = []
    i = 0
    while i < len(args):
        arg = args[i]
        if arg in ("-m", "--model"):
            if i + 1 >= len(args):
                raise ValueError("missing model argument")
            i += 2
            continue
        if arg.startswith(("--model=", "-m=")):
            i += 1
            continue
        filtered.append(arg)
        i += 1
    args = filtered
    if "--no-daemon" not in args:
        args = [*args, "--no-daemon"]
    args = append_hooks(args, state_path)
    config = [
        'model_provider="polter_web"',
        'model_providers.polter_web={name="Polter Web",base_url=' + json.dumps(base_url)
        + ',wire_api="responses",requires_openai_auth=false}',
    ]
    return ["codex", *args, "-m", "gemini-web", *[part for item in config for part in ("-c", item)]]


def append_hooks(args, state_path):
    """Append one group per event, preserving every original group and trust."""
    args = list(args)
    events = {"UserPromptSubmit": "user_prompt_submit", "Stop": "stop"}
    trust = {}
    for event, label in events.items():
        prefix = "hooks." + event + "="
        indices = [i for i, arg in enumerate(args) if arg.startswith(prefix)]
        if len(indices) != 1:
            raise ValueError("expected one adapter " + event + " config")
        i = indices[0]
        groups = tomllib.loads(args[i])["hooks"][event]
        if not isinstance(groups, list) or len(groups) != 1:
            raise ValueError("unexpected adapter hook group count")
        command = shlex.join([sys.executable, str(Path(__file__).resolve()),
                              "--hook", str(state_path), event])
        handler = {"type": "command", "command": command, "timeout": 45, "async": False}
        identity = {"event_name": label, "hooks": [handler]}
        digest = hashlib.sha256(json.dumps(identity, sort_keys=True, separators=(",", ":"),
                                           ensure_ascii=False).encode()).hexdigest()
        key = "/<session-flags>/config.toml:" + label + ":1:0"
        trust[key] = "sha256:" + digest
        # Leave the adapter's already-trusted group byte-for-byte unchanged.
        args[i] = args[i].rstrip()[:-1] + ',{hooks=[{type="command",command=' + json.dumps(
            command, ensure_ascii=False) + ',timeout=45}]}]'
    indices = [i for i, arg in enumerate(args) if arg.startswith("hooks.state=")]
    if len(indices) != 1:
        raise ValueError("expected adapter hooks.state")
    i = indices[0]
    existing = tomllib.loads(args[i])["hooks"]["state"]
    if any(key in existing for key in trust):
        raise ValueError("receipt trust key collision")
    addition = ",".join(json.dumps(k) + "={trusted_hash=" + json.dumps(v) + "}"
                        for k, v in trust.items())
    args[i] = args[i].rstrip()[:-1] + ("," if existing else "") + addition + "}"
    return args


def diagnostic(path, stage):
    # Only fixed stage names/reasons, never payload, values, tokens or paths.
    with path.with_name("diagnostic.log").open("a") as log:
        log.write(stage + "\n")


def hook(path, name, event, call=rpc):
    if name not in ("UserPromptSubmit", "Stop"):
        raise ValueError("unexpected hook name")
    diagnostic(path, name + " invoked")
    if not isinstance(event, dict):
        raise ValueError("hook payload is not an object")
    if name == "UserPromptSubmit":
        path.with_name("active.json").unlink(missing_ok=True)
    fields = ("hook_event_name", "session_id", "turn_id", "model", "prompt",
              "stop_hook_active", "last_assistant_message")
    diagnostic(path, "fields: " + ",".join(k for k in fields if k in event))
    if event.get("hook_event_name") != name or event.get("model") != "gemini-web":
        diagnostic(path, "ignored: event or model mismatch")
        return False
    thread, turn = event.get("session_id"), event.get("turn_id")
    if not all(isinstance(x, str) and x for x in (thread, turn)):
        diagnostic(path, "ignored: missing session or turn")
        return False
    binding = json.loads(path.read_text())
    active = path.with_name("active.json")
    if name == "UserPromptSubmit":
        if event.get("prompt") != binding["prompt"]:
            diagnostic(path, "ignored: prompt mismatch")
            return False
        # Store only the trusted hook's session/turn IDs, never prompt text.
        temp = path.with_name("active.tmp")
        temp.write_text(json.dumps({"session": thread, "turn": turn}))
        temp.replace(active)
        diagnostic(path, "prompt bound")
        return False
    if name != "Stop" or event.get("stop_hook_active") is not False:
        diagnostic(path, "ignored: not initial Stop")
        return False
    if not active.exists() or json.loads(active.read_text()) != {"session": thread, "turn": turn}:
        diagnostic(path, "ignored: no matching prompt turn")
        return False
    diagnostic(path, "stop matched")
    return receipt(path, thread, turn, event.get("last_assistant_message"), call)

def launch(args):
    group = os.environ["POLTER_WEB_GROUP"]
    task = int(os.environ["POLTER_WEB_TASK"])
    prompt = os.environ["POLTER_WEB_PROMPT"]
    url = os.environ.get("POLTER_WEB_BASE_URL", "http://127.0.0.1:8731/v1")
    if not re.fullmatch(r"[a-z0-9-]+", group) or task <= 0 or not prompt.strip():
        raise ValueError("invalid group, task or dispatch text")
    if not re.fullmatch(r"http://127\.0\.0\.1:[0-9]{1,5}/v1", url):
        raise ValueError("only an explicit loopback shim URL is allowed")
    me = rpc("me")["me"]
    if me["role"] == "supervisor":
        raise ValueError("launcher must start in a worker terminal")
    with tempfile.TemporaryDirectory(prefix="polter-web-receipt-") as folder:
        path = Path(folder) / "binding.json"
        path.write_text(json.dumps(dict(group=group, task=task, prompt=prompt, terminal=me["id"])))
        path.chmod(0o600)
        command = launch_args(args, path, url)
        diagnostic(path, "launcher ready: trusted prompt and Stop hooks")
        return subprocess.call(command)


def receipt(path, thread, turn, answer, call=rpc):
    # The two trusted hooks matched one turn; text is never interpreted.
    binding = json.loads(path.read_text())
    if not isinstance(answer, str) or not answer:
        diagnostic(path, "ignored: missing answer")
        return False
    if not answer.strip() or len(answer.encode()) > 8192:
        raise ValueError("empty or oversized answer; nothing posted")
    marker = path.with_name("attempted")
    if marker.exists():
        return False
    diagnostic(path, "verifying worker and task")
    me = call("me")["me"]
    agent = me.get("agent", {})
    group, task = binding["group"], binding["task"]
    if (me["id"] != binding["terminal"] or me["role"] == "supervisor"
            or group not in me.get("groups", []) or agent.get("cli") != "codex"
            or agent.get("session_id") != thread):
        raise ValueError("worker identity or Codex session no longer matches")
    # before is an existing visible cursor, NOT a numeric upper bound:
    # Tasks.walk waits until it visits that exact row. Start at newest.
    query = {"group": group, "state": "open"}
    row = None
    while True:
        page = call("task_list", query)
        tasks = page["tasks"]
        row = next((t for t in tasks if t["task"] == task and t["state"] == "open"), None)
        if row is not None or not page.get("more"):
            break
        if not tasks or tasks[-1]["task"] == query.get("before"):
            raise ValueError("invalid task_list cursor")
        query = {**query, "before": tasks[-1]["task"]}
    if row is None:
        raise ValueError("bound task is not open")
    if row["seats"]:
        seat = next((s["alias"] for s in row["seats"]
                     if s["terminal"] == me["id"] and s["slot"] == "filled"), None)
    else:
        seat = "" if row["owner"] == me["id"] else None
    if seat is None:
        raise ValueError("worker no longer holds bound task")
    detail = call("task_detail", {"task": task, "history_limit": 200})["result"]
    dispatches = [d for d in detail["dispatches"] if d["seat"] == seat]
    if not dispatches:
        raise ValueError("no visible dispatch for the worker")
    dispatch = dispatches[-1]
    session = dispatch["session"]
    if (dispatch["sent"] is not True or dispatch["text"] != binding["prompt"]
            or (session and not (session.startswith("codex ") and
                                 thread.startswith(session.split(" ", 1)[1])))):
        raise ValueError("latest dispatch does not match bound prompt or session")
    # Claim *before* sending; an uncertain RPC result must never be retried
    # automatically. Exclusive creation also handles duplicate notifications.
    try:
        with marker.open("x") as out:
            out.write(turn)
    except FileExistsError:
        return False
    diagnostic(path, "posting")
    result = call("group_post", {"group": group, "task": task, "text": answer})
    if result.get("text"):
        raise ValueError("Polter returned a post warning; inspect task channel")
    diagnostic(path, "posted")
    return True


def main():
    path = None
    try:
        if len(sys.argv) >= 2 and sys.argv[1] == "--hook":
            if len(sys.argv) != 4:
                raise ValueError("hook requires binding path and event name")
            path = Path(sys.argv[2])
            hook(path, sys.argv[3], json.load(sys.stdin))
            return 0
        if len(sys.argv) >= 2 and sys.argv[1] == "--receipt":
            # An already-running old CLI may still notify. Do not emit a
            # receipt; let its pre-existing user notify command run normally.
            path = Path(sys.argv[2])
            diagnostic(path, "legacy notify invoked; relaunch required")
            previous = json.loads(path.read_text()).get("previous_notify", [])
            if previous and len(sys.argv) == 4:
                subprocess.run([*previous, sys.argv[3]], check=True, timeout=30)
            return 0
        return launch(sys.argv[1:])
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        reason = str(exc) if type(exc) is ValueError else type(exc).__name__
        if path is not None:
            try:
                diagnostic(path, "error: " + reason)
            except OSError:
                pass
            # Empty stdout and exit 0 mean no hook decision.
            return 0
        print("Polter Web receipt/launch failed: " + reason, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
