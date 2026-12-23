#!/usr/bin/env python3
"""Post realistic Claude Code hook inputs to the bridge and print the hook output (no live session needed).

usage: simulate.py <scenario> [--url http://127.0.0.1:8765/hook] [--abort-after S] [--session ID] [--cwd DIR]
scenarios:
  permission     PermissionRequest for Bash (Allow / Always / Deny)
  edit           PermissionRequest for Edit (Allow / Deny, no suggestion)
  question       PreToolUse AskUserQuestion, one question with 3 options
  questions2     PreToolUse AskUserQuestion, two questions (asked one after the other)
  multiselect    PreToolUse AskUserQuestion with multiSelect (goes to the terminal: {})
  stop           Stop with a last assistant message (only shown when stop_enabled)
  notify         Notification idle_prompt (no card: the session row shows "waiting for you")
  notify-perm    Notification permission_prompt (notice, no answer)
  start / prompt / end   SessionStart / UserPromptSubmit / SessionEnd (session list only)
--abort-after S closes the connection after S seconds, as Claude Code does when the user answers in the
terminal or presses Esc; the bridge must then cancel the request on the device.
Prints one JSON line: {"scenario","elapsed_s","output"} (output null when aborted).
"""
import argparse
import json
import socket
import sys
import time
import urllib.parse

BASE = {"transcript_path": "/Users/me/.claude/projects/-Users-me-dev-ttn-node/abc.jsonl", "permission_mode": "default"}


def payload(sc, sid, cwd):
    p = dict(BASE, session_id=sid, cwd=cwd)
    if sc == "permission":
        p.update(hook_event_name="PermissionRequest", tool_name="Bash",
                 tool_input={"command": "pio run -e tbeam-1w -t upload --upload-port /dev/cu.usbserial-0001",
                             "description": "Flash the T-Beam firmware"},
                 permission_suggestions=[{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "pio run:*"}],
                                          "behavior": "allow", "destination": "localSettings"}])
    elif sc == "edit":
        p.update(hook_event_name="PermissionRequest", tool_name="Edit",
                 tool_input={"file_path": cwd + "/src/main.cpp", "old_string": "scanGuard = 200;", "new_string": "scanGuard = 60;"})
    elif sc in ("question", "questions2", "multiselect"):
        q1 = {"question": "Which spreading factor should the join use?", "header": "Join SF", "multiSelect": sc == "multiselect",
              "options": [{"label": "SF12", "description": "Longest range, slow"}, {"label": "SF10", "description": "Balanced"},
                          {"label": "SF7", "description": "Fast, short range"}]}
        qs = [q1]
        if sc == "questions2":
            qs.append({"question": "Run the bench test afterwards?", "header": "Bench", "multiSelect": False,
                       "options": [{"label": "Yes"}, {"label": "No"}]})
        p.update(hook_event_name="PreToolUse", tool_name="AskUserQuestion", tool_input={"questions": qs},
                 tool_use_id="toolu_01SIM")
    elif sc == "stop":
        p.update(hook_event_name="Stop", stop_hook_active=False, background_tasks=[], session_crons=[],
                 last_assistant_message="I changed the Rx1 window and rebuilt the firmware. The join now succeeds on "
                                        "SF12 in 3 of 3 attempts on the bench. Next step would be a longer soak test.")
    elif sc == "notify":
        p.update(hook_event_name="Notification", notification_type="idle_prompt", message="Claude is waiting for your input")
    elif sc == "notify-perm":
        p.update(hook_event_name="Notification", notification_type="permission_prompt", message="Claude needs your permission to use Bash")
    elif sc == "start":
        p.update(hook_event_name="SessionStart", source="startup")
    elif sc == "prompt":
        p.update(hook_event_name="UserPromptSubmit", prompt="run the join test again")
    elif sc == "end":
        p.update(hook_event_name="SessionEnd", reason="other")
    else:
        raise SystemExit("unknown scenario " + sc)
    return p


def post(url, body, abort_after):
    u = urllib.parse.urlparse(url)
    data = json.dumps(body).encode()
    s = socket.create_connection((u.hostname, u.port or 80), timeout=700)
    s.sendall((f"POST {u.path} HTTP/1.1\r\nHost: {u.hostname}:{u.port}\r\nContent-Type: application/json\r\n"
               f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n").encode() + data)
    if abort_after is not None:
        s.settimeout(abort_after)
    buf = b""
    try:
        while True:
            c = s.recv(65536)
            if not c:
                break
            buf += c
            head, _, rest = buf.partition(b"\r\n\r\n")
            if _ and b"content-length:" in head.lower():
                n = int([l for l in head.split(b"\r\n") if l.lower().startswith(b"content-length:")][0].split(b":")[1])
                if len(rest) >= n:
                    break
    except socket.timeout:
        s.close()
        return None
    s.close()
    head, _, rest = buf.partition(b"\r\n\r\n")
    return json.loads(rest) if rest.strip() else {}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("scenario")
    ap.add_argument("--url", default="http://127.0.0.1:8765/hook")
    ap.add_argument("--abort-after", type=float)
    ap.add_argument("--session", default="sim-0001-session")
    ap.add_argument("--cwd", default="/Users/me/development/ttn-node")
    a = ap.parse_args()
    t = time.time()
    out = post(a.url, payload(a.scenario, a.session, a.cwd), a.abort_after)
    print(json.dumps({"scenario": a.scenario, "elapsed_s": round(time.time() - t, 2), "output": out}))


if __name__ == "__main__":
    sys.exit(main())
