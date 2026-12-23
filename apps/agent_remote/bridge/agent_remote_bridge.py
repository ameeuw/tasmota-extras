#!/usr/bin/env python3
"""Agent remote bridge: Claude Code hooks <-> the agent_remote Tasmota app on a touch display.

One process, Python standard library only.
  * 127.0.0.1:<hook_port>/hook  Claude Code "http" hooks POST their JSON input here (every event to the
    same URL; the event name is in hook_event_name). The answer is the hook's JSON output.
  * 127.0.0.1:<hook_port>/say   any script or agent puts an info card on the display (ar.py say / ask)
  * 127.0.0.1:<hook_port>/inquiry/wait   long-poll of the asyncRewake command hook (ar.py wait-inquiry):
    returns an inquiry the owner tapped on the display for that session; the hook prints it and exits 2,
    which wakes the session; the session's answer comes back with its next Stop hook (last_assistant_message)
  * <lan ip>:<callback_port>/answer  the device POSTs the tapped choice / an inquiry here (header X-Ar-Token).
  * the bridge POSTs requests to <device>/ar (token inside the JSON body: Tasmota's web server does not
    collect custom request headers) and polls the device state while it waits (fallback for the callback).

Never auto-allows or auto-denies: when the device cannot be reached, nobody answers in time, the hook
connection closes (answered in the terminal / Esc), or the request cannot be shown, the hook gets {}
(no decision) and Claude Code shows its normal terminal prompt.

usage:
  agent_remote_bridge.py install [--device HOST] [...]   set up config, pairing, service and hooks (install.py)
  agent_remote_bridge.py status | uninstall [...]        (install.py; --help for the options)
  agent_remote_bridge.py [--config FILE] [--wait S] [-v] [--log-file FILE]   run the bridge (foreground)
  agent_remote_bridge.py --init [--device HOST]          only create the config file (mode 600, new token)
"""
import argparse
import collections
import json
import logging
import logging.handlers
import os
import re
import secrets
import select
import socket
import sys
import threading
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONFIG_PATH = os.path.expanduser("~/.config/agent-remote/config.json")

DEFAULTS = {
    "device_url": "",               # the display, e.g. http://192.0.2.10 (set by `install --device`)
    "token": "",
    "hook_port": 8765,
    "callback_port": 8766,
    "callback_host": "",            # LAN address the device can reach; "" = the one routing to the device
    "wait_s": 120,                  # permission / question: wait this long for a tap, then terminal
    "stop_enabled": False,          # Stop: offer canned replies when a session finishes
    "stop_wait_s": 120,
    "stop_replies": [
        {"label": "Done", "reply": None},
        {"label": "Continue", "reply": "Continue."},
        {"label": "Run the tests", "reply": "Run the tests and fix what fails."},
        {"label": "Commit", "reply": "Commit the changes with a clear message."},
    ],
    "notice_ttl_s": 30,
    "notice_types": ["idle_prompt", "permission_prompt", "elicitation_dialog", "agent_needs_input"],
    "idle_as_notice": False,        # idle_prompt: no notice, the session row shows "waiting for you" (wins
                                    # over "idle_prompt" in notice_types unless set to true)
    "info_ttl_s": 600,              # an info card stays on the screen this long, then waits in the inbox
    "ask_wait_s": 120,              # ar.py ask: default wait for a tap
    "inquiries": [
        {"id": "decisions", "label": "Decisions for me?",
         "prompt": "Are there any decisions, approvals or answers you need from me right now? List each as one "
                   "short line with the options you see. If there are none, say so in one line."},
        {"id": "status", "label": "Status?",
         "prompt": "What is your current status: what are you working on, what is done, is anything blocked?"},
        {"id": "next", "label": "What's next?",
         "prompt": "What will you do next, and what would you suggest as the next step?"},
        {"id": "summary", "label": "Summarize",
         "prompt": "Summarize what happened in this session so far."},
    ],
    "inquiry_suffix": "Answer in plain text of at most about 600 characters: short lines, no markdown tables, "
                      "no headings, no code blocks. Your reply is shown on the small display. Answer only; do "
                      "not start new work because of this question.",
    "inquiry_hold_s": 1800,         # an inquiry for a busy session waits this long for the session to be idle
    "inquiry_answer_s": 1800,       # the next Stop within this time is the answer
    "arm_seen_s": 60,               # a session counts as reachable if its inquiry hook polled within this time
    "device_timeout_s": 4,
    "poll_s": 1.0,
    "heartbeat_s": 20,
}

MAX_OPTIONS = 6
BODY_MAX = 1400
BODY_MAX_INFO = 4000
CMD_MAX = 1400
INQ_MARK = "[agent-remote inquiry"
VERBOSE = False
LOGGER = None                       # set by --log-file: a size-capped log file instead of stderr
LOG_MAX_BYTES = 1000000
LOG_BACKUPS = 3


def log(*a):
    line = " ".join(str(x) for x in a)
    if LOGGER is not None:
        LOGGER.info(line)
    else:
        print(time.strftime("%H:%M:%S"), line, file=sys.stderr, flush=True)


def setup_log_file(path, max_bytes=LOG_MAX_BYTES, backups=LOG_BACKUPS):
    """log to path, rotated at max_bytes (path.1 .. path.<backups> kept); returns the logger"""
    global LOGGER
    d = os.path.dirname(os.path.abspath(path))
    os.makedirs(d, exist_ok=True)
    lg = logging.getLogger("agent_remote_bridge")
    lg.setLevel(logging.INFO)
    lg.propagate = False
    for h in list(lg.handlers):
        lg.removeHandler(h)
        h.close()
    h = logging.handlers.RotatingFileHandler(path, maxBytes=max_bytes, backupCount=backups)
    h.setFormatter(logging.Formatter("%(asctime)s %(message)s", "%Y-%m-%d %H:%M:%S"))
    lg.addHandler(h)
    LOGGER = lg
    return lg


def vlog(*a):
    if VERBOSE:
        log(*a)


# ----------------------------------------------------------------------------- text helpers
_ASCII_MAP = {"‘": "'", "’": "'", "“": '"', "”": '"', "–": "-", "—": "-",
              "…": "...", "→": "->", "←": "<-", "•": "*", " ": " ", "✓": "v",
              "ß": "ss", "ä": "ae", "ö": "oe", "ü": "ue", "Ä": "Ae", "Ö": "Oe", "Ü": "Ue"}


def ascii_text(s):
    """The display fonts carry ASCII only: map common typography, strip accents, '?' for the rest."""
    s = "".join(_ASCII_MAP.get(c, c) for c in str(s))
    s = unicodedata.normalize("NFKD", s)
    out = []
    for c in s:
        if unicodedata.combining(c):
            continue
        o = ord(c)
        out.append(c if (32 <= o < 127 or c in "\n\t") else "?")
    return "".join(out).replace("\t", "  ")


def clip(s, n, tail=False):
    s = ascii_text(s)
    if len(s) <= n:
        return s
    return "..." + s[-(n - 3):] if tail else s[: n - 3] + "..."


def project_name(cwd):
    return os.path.basename(os.path.normpath(cwd or "")) or "?"


# ----------------------------------------------------------------------------- mapping (pure, tested)
def tool_preview(tool_name, ti):
    """title, command (shown prominently: command, file path, URL; or None), body for a tool call"""
    ti = ti if isinstance(ti, dict) else {}
    if tool_name == "Bash":
        return "Bash", str(ti.get("command", "")), str(ti.get("description") or "")
    if tool_name in ("Edit", "MultiEdit"):
        body = ""
        if "old_string" in ti:
            body = "- " + str(ti.get("old_string", ""))[:500] + "\n+ " + str(ti.get("new_string", ""))[:500]
        return "Edit a file", str(ti.get("file_path", "")), body
    if tool_name == "Write":
        return "Write a file", str(ti.get("file_path", "")), str(ti.get("content", ""))[:800]
    if tool_name in ("WebFetch", "WebSearch"):
        return tool_name, str(ti.get("url") or ti.get("query") or ""), str(ti.get("prompt") or "")
    if tool_name == "Read":
        return "Read a file", str(ti.get("file_path", "")), ""
    return tool_name or "Tool", None, json.dumps(ti, indent=1, ensure_ascii=False)


def always_suggestion(inp):
    """the first permission suggestion that adds an allow rule, or None"""
    for s in inp.get("permission_suggestions") or []:
        if isinstance(s, dict) and s.get("type") == "addRules" and s.get("behavior") == "allow":
            return s
    return None


def suggestion_label(s):
    rules = s.get("rules") or []
    if rules and isinstance(rules[0], dict) and rules[0].get("ruleContent"):
        return "Always: " + rules[0]["ruleContent"]
    return "Always allow"


def permission_request(inp, rid):
    """PermissionRequest input -> device request (None = not shown, terminal handles it)"""
    tool = inp.get("tool_name", "")
    if tool in ("AskUserQuestion", "ExitPlanMode"):
        return None
    title, cmd, body = tool_preview(tool, inp.get("tool_input"))
    opts = [{"id": "allow", "label": "Allow", "style": "allow"}]
    sug = always_suggestion(inp)
    if sug is not None:
        opts.append({"id": "always", "label": clip(suggestion_label(sug), 36), "style": "primary"})
    opts.append({"id": "deny", "label": "Deny", "style": "deny"})
    req = {"id": rid, "kind": "permission", "source": clip(project_name(inp.get("cwd")), 40),
           "title": clip(title, 110), "body": clip(body, BODY_MAX), "options": opts}
    if cmd:
        req["cmd"] = clip(cmd, CMD_MAX)
    return req


def permission_output(inp, option):
    """device answer -> PermissionRequest hook output ({} = no decision)"""
    if option == "allow":
        d = {"behavior": "allow"}
    elif option == "always":
        sug = always_suggestion(inp)
        d = {"behavior": "allow"}
        if sug is not None:
            d["updatedPermissions"] = [sug]
    elif option == "deny":
        d = {"behavior": "deny", "message": "Denied by the user on the agent remote."}
    else:
        return {}
    return {"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": d}}


def question_requests(inp, rid):
    """AskUserQuestion (PreToolUse) -> list of device requests, one per question; None = terminal"""
    ti = inp.get("tool_input") or {}
    qs = ti.get("questions")
    if not isinstance(qs, list) or not qs:
        return None
    out = []
    for i, q in enumerate(qs):
        if not isinstance(q, dict) or q.get("multiSelect"):
            return None                   # several choices per question: terminal
        opts = q.get("options") or []
        if not opts or len(opts) > MAX_OPTIONS:
            return None
        ol = []
        for j, o in enumerate(opts):
            label = o.get("label") if isinstance(o, dict) else None
            if not label:
                return None
            ol.append({"id": str(j), "label": clip(label, 36), "style": "neutral"})
        body = ascii_text(q.get("question", ""))
        descs = ["- " + clip(o.get("label", ""), 36) + ": " + ascii_text(o.get("description", ""))
                 for o in opts if isinstance(o, dict) and o.get("description")]
        if descs:
            body += "\n\n" + "\n".join(descs)
        n = f" ({i + 1}/{len(qs)})" if len(qs) > 1 else ""
        out.append({"id": f"{rid}-q{i}", "kind": "question", "source": clip(project_name(inp.get("cwd")), 40),
                    "title": clip((q.get("header") or "Question") + n, 110), "body": clip(body, BODY_MAX), "options": ol})
    return out


def question_output(inp, chosen):
    """chosen: list of option indices (str), one per question -> PreToolUse output"""
    ti = dict(inp.get("tool_input") or {})
    answers = {}
    for q, c in zip(ti.get("questions") or [], chosen):
        answers[q["question"]] = q["options"][int(c)]["label"]
    ti["answers"] = answers
    return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow", "updatedInput": ti}}


def stop_request(inp, rid, replies):
    """Stop (stop_enabled): info card with the end of the last message and the canned replies (the reply
    null one, "Done", plays the part of Dismiss)"""
    msg = inp.get("last_assistant_message") or "(no message)"
    opts = []
    for i, r in enumerate(replies[:MAX_OPTIONS]):
        opts.append({"id": str(i), "label": clip(r.get("label", "?"), 36),
                     "style": "allow" if r.get("reply") is None else "neutral"})
    return {"id": rid, "kind": "info", "source": clip(project_name(inp.get("cwd")), 40), "dismiss": False,
            "title": "Finished" + (" (continued)" if inp.get("stop_hook_active") else ""),
            "body": clip(msg, BODY_MAX_INFO, tail=True), "options": opts}


def info_request(rid, title, body, source, options=None, ttl=None, quiet=False):
    """info card; options: list of labels (a Dismiss button is added by the device); quiet: nobody waits for
    the answer (the device keeps none)"""
    opts = [{"id": f"o{i}", "label": clip(l, 36), "style": "primary" if i == 0 else "neutral"}
            for i, l in enumerate((options or [])[:MAX_OPTIONS - 1])]
    req = {"id": rid, "kind": "info", "source": clip(source or "", 40), "title": clip(title or "Info", 110),
           "body": clip(body or "", BODY_MAX_INFO), "options": opts}
    if ttl:
        req["ttl"] = int(ttl)
    if quiet:
        req["quiet"] = True
    return req


def inquiry_text(inq, suffix):
    """what the woken session reads (the asyncRewake hook's stderr, delivered as a system reminder)"""
    return (f"{INQ_MARK} {inq['id']}] The user asked from the agent remote (a small touch display next to them): "
            f"\"{inq['label']}\"\n{inq['prompt']}\n{suffix}")


def stop_output(option, replies):
    try:
        r = replies[int(option)]
    except (ValueError, IndexError, TypeError):
        return {}
    if r.get("reply") is None:
        return {}
    return {"decision": "block", "reason": "The user replied from the agent remote: " + r["reply"]}


def notice_request(inp, rid, ttl):
    return {"id": rid, "kind": "notice", "source": clip(project_name(inp.get("cwd")), 40),
            "title": clip(inp.get("title") or inp.get("notification_type") or "Notification", 110),
            "body": clip(inp.get("message", ""), BODY_MAX), "options": [], "ttl": ttl}


# ----------------------------------------------------------------------------- device link
class Device:
    def __init__(self, cfg):
        self.url = cfg["device_url"].rstrip("/") + "/ar"
        self.token = cfg["token"]
        self.timeout = cfg["device_timeout_s"]
        self.ok = None

    def call(self, op, **kw):
        """-> response dict, or None when the device cannot be reached / refuses"""
        body = dict(kw, op=op, token=self.token)
        req = urllib.request.Request(self.url, data=json.dumps(body).encode(), method="POST",
                                     headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                res = json.loads(r.read() or b"{}")
            self.ok = True
            return res
        except urllib.error.HTTPError as e:
            try:
                err = json.loads(e.read()).get("err")
            except Exception:
                err = None
            log(f"device refused {op}: HTTP {e.code} {err}")
            self.ok = True
            return None
        except Exception as e:
            if self.ok is not False:
                log(f"device unreachable ({op}): {e}")
            self.ok = False
            return None


class Waiter:
    def __init__(self, rid, req):
        self.rid = rid
        self.req = req
        self.ev = threading.Event()
        self.option = None
        self.resent = 0


class Bridge:
    def __init__(self, cfg):
        self.cfg = cfg
        self.dev = Device(cfg)
        self.lock = threading.Lock()
        self.cond = threading.Condition(self.lock)   # wakes inquiry long-polls
        self.waiters = {}                 # rid -> Waiter
        self.sessions = {}                # session_id -> {"name","state","t"}
        self.sessions_dirty = threading.Event()
        self.cb_url = None
        self.stop_flag = threading.Event()
        self.arms = {}                    # session_id -> {"t0": start of the newest inquiry hook, "seen": last poll}
        self.inq_queue = {}               # session_id -> [inquiry] waiting for the session to be idle
        self.inflight = {}                # session_id -> inquiry handed to the session (its next Stop answers it)
        self.inq_seen = collections.deque(maxlen=64)   # device inquiry ids already handled (callback + poll)
        self.unread = 0                   # unread cards on the device (from its state)

    # --------------------------------------------------------------- answers
    def deliver(self, rid, option, via):
        with self.lock:
            w = self.waiters.get(rid)
        if w is None or w.ev.is_set():
            return False
        w.option = option
        w.ev.set()
        log(f"answer {rid}: {option} (via {via})")
        return True

    def device_answers(self, st, pend, via):
        """answers in a device state: deliver ours, handle inquiries, ack only what we know"""
        acked = []
        for a in (st or {}).get("answers") or []:
            if not isinstance(a, dict):
                continue
            if a.get("type") == "inquiry":
                self.handle_inquiry(a, via)
                acked.append(a.get("id"))
            elif a.get("id") in pend:
                self.deliver(a["id"], a.get("option"), via)
                acked.append(a.get("id"))
        if acked:
            self.dev.call("ack", ids=acked)
        if st and isinstance(st.get("unread"), int):
            self.unread = st["unread"]

    def poller(self):
        """while requests wait: poll the device state (fallback for a lost callback), re-show lost requests"""
        while not self.stop_flag.is_set():
            with self.lock:
                pend = dict(self.waiters)
            if pend:
                st = self.dev.call("state")
                if st:
                    self.device_answers(st, pend, "poll")
                    q = set(st.get("queue") or [])
                    for rid, w in pend.items():
                        if rid not in q and not w.ev.is_set() and w.resent < 3:
                            w.resent += 1  # the device lost it (restart): show it again
                            log(f"request {rid} missing on the device, showing it again")
                            self.dev.call("show", **w.req)
            self.stop_flag.wait(self.cfg["poll_s"])

    def heartbeat(self):
        """session list (+ inquiry menu, callback URL) to the device on change and every heartbeat_s (also
        shows the bridge as online); picks up inquiries the callback could not deliver; expires inquiries"""
        last = 0
        while not self.stop_flag.is_set():
            self.sessions_dirty.wait(1.0)
            if self.sessions_dirty.is_set() or time.time() - last >= self.cfg["heartbeat_s"]:
                self.sessions_dirty.clear()
                last = time.time()
                if self.cfg.get("_no_heartbeat"):
                    self.expire_inquiries()
                    continue
                st = self.dev.call("sessions", list=self.session_list(), cb=self.cb_url,
                                   inquiries=[{"id": i["id"], "label": i["label"]} for i in self.cfg["inquiries"]][:4])
                if st:
                    with self.lock:
                        pend = dict(self.waiters)
                    self.device_answers(st, pend, "heartbeat")
            self.expire_inquiries()

    # --------------------------------------------------------------- sessions
    def session_list(self):
        with self.lock:
            items = sorted(self.sessions.items(), key=lambda kv: -kv[1]["t"])[:6]
        names = {}
        out = []
        for sid, s in items:
            n = s["name"]
            names[n] = names.get(n, 0) + 1
            out.append({"id": sid[:12], "name": n if names[n] == 1 else f"{n} ({sid[:4]})", "state": s["state"]})
        return out

    def track(self, inp):
        sid = inp.get("session_id")
        ev = inp.get("hook_event_name")
        if not sid:
            return
        state = {"SessionStart": "done", "UserPromptSubmit": "working", "PreToolUse": "working",
                 "PostToolUse": "working", "PermissionRequest": "waiting", "Stop": "done"}.get(ev)
        if ev == "Notification" and inp.get("notification_type") in ("idle_prompt",):
            state = "input"               # "waiting for you" on the idle screen until the next prompt
        elif ev == "Notification" and inp.get("notification_type") in ("permission_prompt", "elicitation_dialog", "agent_needs_input"):
            state = "waiting"
        with self.cond:
            if ev == "SessionEnd":
                if self.sessions.pop(sid, None) is not None:
                    self.sessions_dirty.set()
                self.arms.pop(sid, None)
                self.inq_queue.pop(sid, None)
                self.inflight.pop(sid, None)
                self.cond.notify_all()
                return
            old = self.sessions.get(sid)
            name = ascii_text(project_name(inp.get("cwd")))[:24]
            if old is None or (state and old["state"] != state) or old["name"] != name:
                self.sessions_dirty.set()
            s = self.sessions.setdefault(sid, {"name": name, "state": state or "working", "t": 0})
            s["name"] = name
            if state:
                s["state"] = state
            s["t"] = time.time()
            if state in ("done", "input"):
                self.cond.notify_all()    # an inquiry held for a busy session may go now

    def resolve(self, prefix):
        """device session id (first 12 characters) -> full session id"""
        if not prefix:
            return None
        with self.lock:
            for sid in list(self.sessions) + list(self.arms):
                if sid.startswith(prefix):
                    return sid
        return None

    def name_of(self, sid):
        with self.lock:
            s = self.sessions.get(sid)
        return s["name"] if s else (sid or "?")[:8]

    # --------------------------------------------------------------- ask the device and wait
    def ask(self, req, wait_s, closed, why=None):
        """show req, wait for a tap -> option id, or None (timeout, closed hook connection, no device);
        why (list) gets the reason for None: "device", "closed", "timeout\""""
        rid = req["id"]
        req = dict(req, ttl=int(wait_s) + 5)
        if self.cb_url:
            req["cb"] = self.cb_url
        w = Waiter(rid, req)
        with self.lock:
            self.waiters[rid] = w
        try:
            if self.dev.call("show", **req) is None:
                log(f"request {rid} not shown (device unreachable or refused): terminal")
                why is not None and why.append("device")
                return None
            log(f"request {rid} shown: {req['kind']} {req['title']!r}")
            end = time.time() + wait_s
            while time.time() < end:
                if w.ev.wait(0.25):
                    return w.option
                if closed():
                    log(f"request {rid}: connection closed (answered in the terminal?), cancelling")
                    self.dev.call("cancel", id=rid)
                    why is not None and why.append("closed")
                    return None
            log(f"request {rid}: no answer within {wait_s} s, cancelling")
            self.dev.call("cancel", id=rid)
            why is not None and why.append("timeout")
            return None
        finally:
            with self.lock:
                self.waiters.pop(rid, None)

    def show_card(self, title, body, source, ttl=None):
        """info card without an answer (goes to the inbox) -> True if the device took it"""
        req = info_request("c" + uuid.uuid4().hex[:9], title, body, source, ttl=ttl or self.cfg["info_ttl_s"], quiet=True)
        return self.dev.call("show", **req) is not None

    def show_card_async(self, *a, **kw):
        threading.Thread(target=self.show_card, args=a, kwargs=kw, daemon=True).start()

    # --------------------------------------------------------------- inquiries (owner -> session)
    def armed(self, sid):
        with self.lock:
            a = self.arms.get(sid)
        return a is not None and time.time() - a["seen"] < self.cfg["arm_seen_s"]

    def handle_inquiry(self, a, via):
        """an inquiry the owner tapped on the device: {"id","session","inquiry","unread"}"""
        did = str(a.get("id"))
        with self.lock:
            if did in self.inq_seen:
                return "duplicate"
            self.inq_seen.append(did)
        if isinstance(a.get("unread"), int):
            self.unread = a["unread"]
        iid = str(a.get("inquiry") or "")
        log(f"inquiry {iid} for session {a.get('session')!r} (via {via})")
        if iid == "pending":
            self.show_card_async("Pending", self.pending_text(), "bridge", ttl=300)
            return "pending"
        conf = next((i for i in self.cfg["inquiries"] if i.get("id") == iid), None)
        sid = self.resolve(str(a.get("session") or ""))
        if conf is None or sid is None:
            self.show_card_async("Not asked", "The bridge does not know " + ("this inquiry." if conf is None else "this session any more."), "bridge", ttl=60)
            return "unknown"
        name = self.name_of(sid)
        if not self.armed(sid):
            self.show_card_async("Not asked: " + conf["label"],
                                 f"{name} cannot be asked from here: its inquiry hook is not running. It needs the "
                                 "SessionStart/Stop command hook with asyncRewake (bridge/hooks.example.json); the hook "
                                 "starts with the session and again at the end of each turn.", name, ttl=120)
            return "not armed"
        inq = {"id": uuid.uuid4().hex[:8], "iid": iid, "label": conf["label"], "prompt": conf.get("prompt", ""), "t": time.time()}
        with self.cond:
            self.inq_queue.setdefault(sid, []).append(inq)
            busy = sid in self.sessions and self.sessions[sid]["state"] not in ("done", "input")
            self.cond.notify_all()
        if busy:
            self.dev_notice(f"Queued for {name}", f"{name} is busy. \"{conf['label']}\" is asked when it finishes its turn.", name)
        return "queued"

    def dev_notice(self, title, body, source, ttl=8):
        req = {"id": "n" + uuid.uuid4().hex[:9], "kind": "notice", "source": clip(source, 40), "title": clip(title, 110),
               "body": clip(body, BODY_MAX), "options": [], "ttl": ttl}
        threading.Thread(target=self.dev.call, args=("show",), kwargs=req, daemon=True).start()

    def wait_inquiry(self, sid, t0, timeout, cwd, closed):
        """long-poll of one session's inquiry hook -> {"inquiry": {...,"text"}} | {"superseded": True} | {}"""
        end = time.time() + max(1.0, min(float(timeout), 60.0))
        with self.cond:
            a = self.arms.get(sid)
            if a is not None and t0 < a["t0"]:
                return {"superseded": True}
            if a is None or t0 > a["t0"]:
                self.arms[sid] = a = {"t0": t0, "seen": time.time()}
                if sid not in self.sessions and cwd:   # bridge restarted: the hook tells us the session exists
                    self.sessions[sid] = {"name": ascii_text(project_name(cwd))[:24], "state": "done", "t": time.time()}
                    self.sessions_dirty.set()
            while True:
                a["seen"] = time.time()
                if self.arms.get(sid) is not a:
                    return {"superseded": True}
                q = self.inq_queue.get(sid)
                s = self.sessions.get(sid)
                if q and (s is None or s["state"] in ("done", "input")) and not closed():
                    inq = q.pop(0)
                    inq["delivered"] = time.time()
                    self.inflight[sid] = inq
                    if s is not None:
                        s["state"] = "working"
                        self.sessions_dirty.set()
                    log(f"inquiry {inq['id']} ({inq['label']}) handed to session {sid[:8]}")
                    return {"inquiry": dict(inq, text=inquiry_text(inq, self.cfg["inquiry_suffix"]))}
                left = end - time.time()
                if left <= 0:
                    return {}
                self.cond.wait(min(left, 1.0))

    def requeue(self, sid, inq):
        """the hook vanished before it got the inquiry: put it back"""
        with self.cond:
            if (self.inflight.get(sid) or {}).get("id") == inq.get("id"):
                self.inflight.pop(sid, None)
            inq.pop("delivered", None)
            self.inq_queue.setdefault(sid, []).insert(0, inq)

    def expire_inquiries(self):
        now = time.time()
        gone = []
        with self.lock:
            for sid, q in list(self.inq_queue.items()):
                for inq in [i for i in q if now - i["t"] > self.cfg["inquiry_hold_s"]]:
                    q.remove(inq)
                    gone.append((sid, inq))
            for sid, inq in list(self.inflight.items()):
                if now - inq["delivered"] > self.cfg["inquiry_answer_s"]:
                    self.inflight.pop(sid, None)
        for sid, inq in gone:
            name = self.name_of(sid)
            self.show_card_async("Not asked: " + inq["label"], f"{name} stayed busy (or its hook stopped) for "
                                 f"{self.cfg['inquiry_hold_s'] // 60} min; the inquiry was dropped.", name, ttl=120)

    def pending_text(self):
        """the built-in "Pending?" inquiry, answered from the bridge's own state"""
        with self.lock:
            reqs = [w.req for w in self.waiters.values()]
            sess = [(s["name"], s["state"], sid) for sid, s in sorted(self.sessions.items(), key=lambda kv: -kv[1]["t"])]
            queued = [(sid, i["label"]) for sid, q in self.inq_queue.items() for i in q]
            infl = [(sid, i["label"]) for sid, i in self.inflight.items()]
        lines = []
        if reqs:
            lines.append(f"Open requests: {len(reqs)}")
            lines += [f"- {r.get('source', '?')}: {r.get('kind', '?')} {r.get('title', '')}" for r in reqs]
        for label, st in (("Waiting for your input", "input"), ("Need approval", "waiting"),
                          ("Finished, idle", "done"), ("Working", "working")):
            names = [n for n, s, _ in sess if s == st]
            if names:
                lines.append(f"{label}: " + ", ".join(names))
        for title, l in (("Asked, answer pending", infl), ("Queued inquiries", queued)):
            if l:
                lines.append(title + ": " + ", ".join(f"{self.name_of(sid)} ({lab})" for sid, lab in l))
        if self.unread:
            lines.append(f"Unread cards in the inbox: {self.unread}")
        return "\n".join(lines) if lines else "Nothing pending: no open requests, no session waiting."

    # --------------------------------------------------------------- /say (ar.py say / ask)
    def say(self, p, closed):
        title, body = p.get("title"), p.get("body") or ""
        if not title and not body:
            return 400, {"ok": False, "error": "title or body needed"}
        source = p.get("source") or "agent"
        options = [str(o) for o in (p.get("options") or []) if str(o).strip()]
        if not options and not p.get("wait"):
            ok = self.show_card(title, body, source, ttl=p.get("ttl"))
            return (200, {"ok": True}) if ok else (503, {"ok": False, "error": "device unreachable or refused"})
        if len(options) > MAX_OPTIONS - 1:
            return 400, {"ok": False, "error": f"at most {MAX_OPTIONS - 1} options (Dismiss is added)"}
        wait = float(p.get("wait") or self.cfg["ask_wait_s"])
        req = info_request("a" + uuid.uuid4().hex[:9], title, body, source, options)
        why = []
        opt = self.ask(req, wait, closed, why)
        if opt is None:
            r = why[0] if why else "timeout"
            return 200, {"ok": False, "timeout": r == "timeout", "error": r}
        if opt == "dismiss":
            return 200, {"ok": True, "dismissed": True}
        try:
            i = int(str(opt)[1:])
            return 200, {"ok": True, "option": options[i], "index": i}
        except (ValueError, IndexError):
            return 200, {"ok": False, "error": "unknown option " + str(opt)}

    # --------------------------------------------------------------- hook events
    def handle_hook(self, inp, closed):
        ev = inp.get("hook_event_name")
        sid = inp.get("session_id")
        if ev == "UserPromptSubmit" and sid:
            with self.lock:
                inq = self.inflight.get(sid)
                # the user typed something else: the next Stop answers that, not the inquiry. Not within 5 s of
                # handing the inquiry over: whether the woken turn itself fires UserPromptSubmit (and with which
                # prompt) is not documented
                if inq and INQ_MARK not in str(inp.get("prompt", "")) and time.time() - inq.get("delivered", 0) > 5:
                    self.inflight.pop(sid, None)
        self.track(inp)
        rid = uuid.uuid4().hex[:10]
        if ev == "PermissionRequest":
            req = permission_request(inp, rid)
            if req is None:
                return {}
            opt = self.ask(req, self.cfg["wait_s"], closed)
            if opt is not None:
                with self.lock:
                    if inp.get("session_id") in self.sessions:
                        self.sessions[inp["session_id"]]["state"] = "working"
                        self.sessions_dirty.set()
            return permission_output(inp, opt)
        if ev == "PreToolUse" and inp.get("tool_name") == "AskUserQuestion":
            reqs = question_requests(inp, rid)
            if reqs is None:
                return {}
            chosen = []
            for r in reqs:
                opt = self.ask(r, self.cfg["wait_s"], closed)
                if opt is None:
                    return {}
                chosen.append(opt)
            return question_output(inp, chosen)
        if ev == "Stop":
            with self.lock:
                inq = self.inflight.pop(sid, None) if sid else None
            if inq is not None:           # the answer to an inquiry from the display
                name = clip(project_name(inp.get("cwd")), 40)
                msg = inp.get("last_assistant_message") or "(no text in the answer)"
                log(f"inquiry {inq['id']} answered by session {sid[:8]} ({len(msg)} chars)")
                self.show_card_async("Answer: " + inq["label"], msg, name)
                return {}
            if self.cfg["stop_enabled"]:
                replies = self.cfg["stop_replies"]
                opt = self.ask(stop_request(inp, rid, replies), self.cfg["stop_wait_s"], closed)
                return stop_output(opt, replies)
            return {}
        if ev == "Notification":
            nt = inp.get("notification_type")
            if nt == "idle_prompt" and not self.cfg.get("idle_as_notice"):
                return {}                 # shown as "waiting for you" in the session list (track)
            if nt in self.cfg["notice_types"]:
                with self.lock:
                    busy = any(w.req.get("kind") == "permission" for w in self.waiters.values())
                if not (nt == "permission_prompt" and busy):
                    req = notice_request(inp, rid, self.cfg["notice_ttl_s"])
                    threading.Thread(target=self.dev.call, args=("show",), kwargs=req, daemon=True).start()
            return {}
        return {}


# ----------------------------------------------------------------------------- HTTP servers
def connection_closed(sock):
    """True if the peer closed the connection (readable with EOF)"""
    try:
        r, _, _ = select.select([sock], [], [], 0)
        if not r:
            return False
        return sock.recv(1, socket.MSG_PEEK) == b""
    except (OSError, ValueError):
        return True


def make_hook_handler(bridge):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *a):
            vlog("hook http:", fmt % a)

        def reply(self, code, obj):
            """-> False if the client is gone"""
            data = json.dumps(obj).encode()
            try:
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                self.wfile.flush()
                return True
            except OSError:
                return False

        def body(self):
            n = int(self.headers.get("Content-Length") or 0)
            inp = json.loads(self.rfile.read(n) or b"{}")
            if not isinstance(inp, dict):
                raise ValueError("not an object")
            return inp

        def closed(self):
            return connection_closed(self.connection)

        def do_GET(self):
            if self.path == "/health":
                with bridge.lock:
                    arms = {sid[:12]: round(time.time() - a["seen"], 1) for sid, a in bridge.arms.items()}
                return self.reply(200, {"ok": True, "device_ok": bridge.dev.ok, "waiting": len(bridge.waiters),
                                        "sessions": bridge.session_list(), "armed": arms,
                                        "queued": sum(len(q) for q in bridge.inq_queue.values()),
                                        "inflight": len(bridge.inflight)})
            if self.path == "/pending":
                return self.reply(200, {"ok": True, "text": bridge.pending_text()})
            self.reply(404, {})

        def do_POST(self):
            path = self.path.split("?")[0]
            if path == "/hook":
                return self.hook()
            if path not in ("/say", "/inquiry/wait", "/inquire"):
                return self.reply(404, {})
            # scripts only: a web page in a browser cannot send application/json without a CORS preflight
            if not (self.headers.get("Content-Type") or "").startswith("application/json"):
                return self.reply(415, {"ok": False, "error": "Content-Type application/json required"})
            try:
                p = self.body()
            except Exception as e:
                return self.reply(400, {"ok": False, "error": "bad json: " + str(e)})
            try:
                if path == "/say":
                    code, out = bridge.say(p, self.closed)
                    return self.reply(code, out)
                if path == "/inquire":         # what a tap in the inquiry menu does (tests, scripts)
                    r = bridge.handle_inquiry({"id": "h" + uuid.uuid4().hex[:9], "session": p.get("session", ""),
                                               "inquiry": p.get("inquiry", "")}, "http")
                    return self.reply(200, {"ok": True, "result": r})
                sid = str(p.get("session_id") or "")
                if not sid:
                    return self.reply(400, {"ok": False, "error": "session_id missing"})
                out = bridge.wait_inquiry(sid, float(p.get("t0") or 0), float(p.get("timeout") or 25),
                                          p.get("cwd"), self.closed)
                if not self.reply(200, out) and out.get("inquiry"):
                    bridge.requeue(sid, {k: v for k, v in out["inquiry"].items() if k != "text"})
            except Exception as e:
                log(f"{path} failed:", repr(e))
                self.reply(500, {"ok": False, "error": "internal error"})

        def hook(self):
            try:
                inp = self.body()
            except Exception as e:
                log("bad hook input:", e)
                return self.reply(200, {})
            vlog("hook in:", inp.get("hook_event_name"), inp.get("tool_name", ""))
            try:
                out = bridge.handle_hook(inp, self.closed)
            except Exception as e:  # never break the session: no decision
                log("hook handling failed:", repr(e))
                out = {}
            vlog("hook out:", json.dumps(out)[:300])
            self.reply(200, out)
    return H


def make_answer_handler(bridge):
    class H(BaseHTTPRequestHandler):
        def log_message(self, fmt, *a):
            vlog("device http:", fmt % a)

        def reply(self, code, obj):
            data = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            if self.path != "/answer":
                return self.reply(404, {})
            if not secrets.compare_digest(self.headers.get("X-Ar-Token", ""), bridge.cfg["token"]):
                log("answer with a bad token from", self.client_address[0])
                return self.reply(403, {"err": "bad token"})
            try:
                n = int(self.headers.get("Content-Length") or 0)
                a = json.loads(self.rfile.read(min(n, 4096)))
                if a.get("type") == "probe":     # install / status: can the device reach this port?
                    log("callback probe from the device", self.client_address[0])
                    return self.reply(200, {"ok": True, "probe": True})
                if a.get("type") == "inquiry":
                    threading.Thread(target=bridge.handle_inquiry, args=(a, "callback"), daemon=True).start()
                    return self.reply(200, {"ok": True})
                ok = bridge.deliver(str(a["id"]), str(a["option"]), "callback")
            except Exception:
                return self.reply(400, {"err": "bad json"})
            self.reply(200, {"ok": ok})
    return H


def local_ip_for(host):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect((host, 80))
        return s.getsockname()[0]
    finally:
        s.close()


# ----------------------------------------------------------------------------- config
def load_config(path, need_device=True):
    with open(path) as f:
        user = json.load(f)
    cfg = dict(DEFAULTS)
    cfg.update(user)
    if len(cfg.get("token") or "") < 16:
        raise SystemExit(f"{path}: token missing or shorter than 16 characters (run `agent_remote_bridge.py install`)")
    if need_device and not cfg.get("device_url"):
        raise SystemExit(f"{path}: device_url is not set (run `agent_remote_bridge.py install --device <display address>`)")
    return cfg


INIT_KEYS = ("device_url", "hook_port", "callback_port", "callback_host", "wait_s", "stop_enabled", "stop_wait_s",
             "stop_replies", "notice_ttl_s", "notice_types")


def new_config(device_url=""):
    """the keys a new config file gets (the rest come from DEFAULTS), with a new token"""
    cfg = {k: DEFAULTS[k] for k in INIT_KEYS}
    cfg["device_url"] = device_url or ""
    cfg["token"] = secrets.token_hex(16)
    return cfg


def init_config(path, device_url=""):
    if os.path.exists(path):
        raise SystemExit(f"{path} exists; not overwritten")
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    cfg = new_config(device_url)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(cfg, f, indent=2)
    print(f"created {path} (mode 600) with a new token.")
    print("Pair the display: `agent_remote_bridge.py install` (confirm on the touch screen), or set the token by")
    print(f"hand in the Tasmota console: ArToken <the \"token\" value from {path}>")


def main():
    global VERBOSE
    if len(sys.argv) > 1 and sys.argv[1] in ("install", "uninstall", "status"):
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import install
        return install.main(sys.argv[1:])
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default=CONFIG_PATH)
    ap.add_argument("--init", action="store_true", help="create the config file with a new token")
    ap.add_argument("--wait", type=float, help="override wait_s (and stop_wait_s)")
    ap.add_argument("--device", help="override device_url (tests)")
    ap.add_argument("--hook-port", type=int, help="override hook_port (tests)")
    ap.add_argument("--callback-port", type=int, help="override callback_port (tests)")
    ap.add_argument("--no-callback", action="store_true", help="no callback URL to the device: answers by polling only (tests)")
    ap.add_argument("--no-heartbeat", action="store_true",
                    help="never send the session list to the device (a second instance next to a live one, tests)")
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--log-file", help="log to this file (rotated at 1 MB, 3 old files kept) instead of stderr")
    a = ap.parse_args()
    if a.init:
        dev = (a.device or "").strip().rstrip("/")
        return init_config(a.config, dev if not dev or "://" in dev else "http://" + dev)
    VERBOSE = a.verbose
    if a.log_file:
        setup_log_file(a.log_file)
    cfg = load_config(a.config, need_device=not a.device)
    if a.wait:
        cfg["wait_s"] = cfg["stop_wait_s"] = a.wait
    for k, v in (("device_url", a.device), ("hook_port", a.hook_port), ("callback_port", a.callback_port)):
        if v:
            cfg[k] = v
    cfg["_no_heartbeat"] = a.no_heartbeat
    b = Bridge(cfg)
    dev_host = urllib.parse.urlparse(cfg["device_url"]).hostname
    lan = cfg["callback_host"] or local_ip_for(dev_host)
    b.cb_url = None if a.no_callback else f"http://{lan}:{cfg['callback_port']}/answer"
    hook_srv = ThreadingHTTPServer(("127.0.0.1", cfg["hook_port"]), make_hook_handler(b))
    ans_srv = ThreadingHTTPServer((lan, cfg["callback_port"]), make_answer_handler(b))
    hook_srv.daemon_threads = ans_srv.daemon_threads = True
    for t in (hook_srv.serve_forever, ans_srv.serve_forever, b.poller, b.heartbeat):
        threading.Thread(target=t, daemon=True).start()
    log(f"hooks on http://127.0.0.1:{cfg['hook_port']}/hook, device callback on {b.cb_url}, device {cfg['device_url']}")
    st = b.dev.call("state")
    log("device answers" if st else "device not reachable now (requests go to the terminal until it is)")
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass
    finally:
        b.stop_flag.set()


if __name__ == "__main__":
    sys.exit(main())
