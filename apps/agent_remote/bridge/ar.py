#!/usr/bin/env python3
"""ar.py: talk to the agent remote display through the bridge (Python standard library only).

  ar.py say  --title T [--body B | --body - | body on stdin] [--source S] [--ttl S]
        an info card on the display (kept in its inbox); returns at once. exit 0 shown, 1 not shown
  ar.py ask  --title T [--body B] --option A --option B [...] [--wait 120] [--source S]
        an info card with choice buttons (+ Dismiss); waits for a tap and prints the chosen option.
        exit 0 option printed, 2 no tap in time, 3 dismissed, 1 not shown (bridge / device down)
  ar.py pending        what the bridge knows is pending (same text as "Pending?" on the display)
  ar.py inquire --session <id prefix> --inquiry <id>   as if the owner tapped that inquiry on the display
  ar.py wait-inquiry [--max-s S]
        for a Claude Code command hook with "asyncRewake": true (SessionStart and Stop): reads the hook
        input on stdin, long-polls the bridge for an inquiry for this session; when one arrives it prints the
        prompt on stderr and exits 2 (Claude Code wakes the session with it as a system reminder). Exits 0
        (silently) when a newer hook of the same session took over, the session ended, or after --max-s.

The bridge URL: --url, else $AR_URL, else http://127.0.0.1:8765. A Claude session can call `ar.py say` or
`ar.py ask` through Bash to put a summary or a decision in front of the owner.
"""
import argparse
import json
import os
import select
import sys
import tempfile
import time
import urllib.error
import urllib.request

DEFAULT_URL = "http://127.0.0.1:8765"


def call(url, path, body=None, timeout=10):
    """-> (http status, dict); (0, {"error"}) when the bridge cannot be reached"""
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url.rstrip("/") + path, data=data, method="GET" if body is None else "POST",
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
            return e.code, {"error": f"HTTP {e.code}"}
    except (OSError, ValueError) as e:
        return 0, {"error": f"bridge not reachable at {url}: {e}"}


def read_body(a):
    if a.body == "-":
        return sys.stdin.read()
    if a.body is not None:
        return a.body
    if not sys.stdin.isatty():
        r, _, _ = select.select([sys.stdin], [], [], 1.0)   # do not hang on an open, silent stdin
        if r:
            return sys.stdin.read()
    return ""


def source_of(a):
    return a.source or os.path.basename(os.getcwd()) or "agent"


def cmd_say(a):
    st, r = call(a.url, "/say", {"title": a.title, "body": read_body(a), "source": source_of(a), "ttl": a.ttl})
    if r.get("ok"):
        return 0
    print("ar.py say: " + str(r.get("error", r)), file=sys.stderr)
    return 1


def cmd_ask(a):
    if not a.option:
        print("ar.py ask: give at least one --option", file=sys.stderr)
        return 1
    st, r = call(a.url, "/say", {"title": a.title, "body": read_body(a), "source": source_of(a),
                                  "options": a.option, "wait": a.wait}, timeout=a.wait + 30)
    if r.get("ok") and "option" in r:
        print(r["option"])
        return 0
    if r.get("dismissed"):
        print("(dismissed)", file=sys.stderr)
        return 3
    if r.get("timeout"):
        print(f"(no tap within {a.wait:g} s)", file=sys.stderr)
        return 2
    print("ar.py ask: " + str(r.get("error", r)), file=sys.stderr)
    return 1


def cmd_pending(a):
    st, r = call(a.url, "/pending")
    if "text" in r:
        print(r["text"])
        return 0
    print("ar.py pending: " + str(r.get("error", r)), file=sys.stderr)
    return 1


def cmd_inquire(a):
    st, r = call(a.url, "/inquire", {"session": a.session, "inquiry": a.inquiry})
    print(json.dumps(r))
    return 0 if r.get("ok") else 1


# ------------------------------------------------------------------ hook: wait for an inquiry
def arm_file(sid):
    d = os.path.join(tempfile.gettempdir(), f"agent-remote-{os.getuid()}")
    os.makedirs(d, mode=0o700, exist_ok=True)
    return os.path.join(d, "arm-" + "".join(c for c in sid if c.isalnum() or c in "-_")[:64])


def newest_arm(path):
    try:
        with open(path) as f:
            return float(f.read().split()[0])
    except (OSError, ValueError, IndexError):
        return 0.0


def cmd_wait_inquiry(a):
    """exit 2 + prompt on stderr when an inquiry arrives, else exit 0 without output"""
    try:
        r, _, _ = select.select([sys.stdin], [], [], 2.0)
        inp = json.loads(sys.stdin.read() or "{}") if r else {}
    except (ValueError, OSError):
        inp = {}
    sid = str(inp.get("session_id") or os.environ.get("AR_SESSION_ID") or "")
    if not sid:
        return 0
    t0 = time.time()
    path = arm_file(sid)
    with open(path, "w") as f:           # one hook per session: an older one sees a newer t0 and leaves
        f.write(f"{t0} {os.getpid()}\n")
    end = t0 + a.max_s
    while time.time() < end:
        if newest_arm(path) > t0:
            return 0
        st, r = call(a.url, "/inquiry/wait", {"session_id": sid, "cwd": inp.get("cwd"), "t0": t0,
                                              "timeout": min(a.poll_s, max(1, end - time.time()))},
                     timeout=a.poll_s + 15)
        if st == 200 and r.get("inquiry"):
            print(r["inquiry"]["text"], file=sys.stderr)
            return 2
        if st == 200 and (r.get("superseded") or r.get("end")):
            return 0
        if st != 200:                     # bridge down or refusing: try again later, quietly
            for _ in range(int(a.retry_s)):
                if newest_arm(path) > t0 or time.time() >= end:
                    return 0
                time.sleep(1)
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", default=os.environ.get("AR_URL", DEFAULT_URL))
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("say", "ask"):
        p = sub.add_parser(name)
        p.add_argument("--title", required=True)
        p.add_argument("--body", help="text, or - for stdin (default: stdin when it is not a terminal)")
        p.add_argument("--source", help="shown in the card header (default: name of the current directory)")
        if name == "say":
            p.add_argument("--ttl", type=int, help="seconds on the screen before it waits in the inbox")
        else:
            p.add_argument("--option", action="append", help="a choice button (1..5)")
            p.add_argument("--wait", type=float, default=120)
    sub.add_parser("pending")
    p = sub.add_parser("inquire")
    p.add_argument("--session", required=True, help="session id (or its first characters)")
    p.add_argument("--inquiry", required=True, help="inquiry id from the bridge config, or 'pending'")
    p = sub.add_parser("wait-inquiry")
    p.add_argument("--max-s", type=float, default=82800, help="give up after this long (below the hook timeout)")
    p.add_argument("--poll-s", type=float, default=25)
    p.add_argument("--retry-s", type=float, default=15)
    a = ap.parse_args()
    return {"say": cmd_say, "ask": cmd_ask, "pending": cmd_pending, "inquire": cmd_inquire,
            "wait-inquiry": cmd_wait_inquiry}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
