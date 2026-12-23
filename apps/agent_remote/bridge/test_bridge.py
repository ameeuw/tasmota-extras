#!/usr/bin/env python3
"""Unit tests of the bridge mapping and wait logic (no device, no network). Run: python3 test_bridge.py"""
import json
import threading
import time
import unittest

import agent_remote_bridge as B

PERM = {"session_id": "s1", "cwd": "/Users/me/dev/ttn-node", "hook_event_name": "PermissionRequest", "tool_name": "Bash",
        "tool_input": {"command": "rm -rf node_modules", "description": "Remove node_modules"},
        "permission_suggestions": [{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "rm -rf node_modules"}],
                                    "behavior": "allow", "destination": "localSettings"}]}
Q = {"session_id": "s1", "cwd": "/x/proj", "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
     "tool_input": {"questions": [{"question": "Which framework?", "header": "Framework", "multiSelect": False,
                                   "options": [{"label": "React", "description": "Component library"}, {"label": "Vue"}, {"label": "Svelte"}]},
                                  {"question": "Tests?", "header": "Tests", "options": [{"label": "Yes"}, {"label": "No"}]}]}}


class FakeDevice:
    def __init__(self, up=True):
        self.up = up
        self.calls = []
        self.ok = up

    def call(self, op, **kw):
        self.calls.append((op, kw))
        return {"ok": True, "queue": [], "answers": []} if self.up else None


def bridge(up=True, **cfg):
    c = dict(B.DEFAULTS, token="t" * 32, **cfg)
    b = B.Bridge(c)
    b.dev = FakeDevice(up)
    b.cb_url = "http://192.0.2.1:8766/answer"
    return b


def answer_later(b, option, delay=0.2, idx=0):
    def run():
        time.sleep(delay)
        rids = [w for w in list(b.waiters)]
        b.deliver(rids[idx] if rids else "none", option, "test")
    threading.Thread(target=run, daemon=True).start()


class Mapping(unittest.TestCase):
    def test_permission_request(self):
        r = B.permission_request(PERM, "r1")
        self.assertEqual(r["kind"], "permission")
        self.assertEqual(r["source"], "ttn-node")
        self.assertEqual([o["id"] for o in r["options"]], ["allow", "always", "deny"])
        self.assertEqual([o["style"] for o in r["options"]], ["allow", "primary", "deny"])
        self.assertEqual(r["cmd"], "rm -rf node_modules")
        self.assertEqual((r["title"], r["body"]), ("Bash", "Remove node_modules"))
        e = B.permission_request(dict(PERM, tool_name="Edit", tool_input={"file_path": "/a/b.c", "old_string": "x", "new_string": "y"}), "r")
        self.assertEqual(e["cmd"], "/a/b.c")
        self.assertNotIn("cmd", B.permission_request(dict(PERM, tool_name="Mystery", tool_input={"a": 1}), "r"))
        self.assertTrue(r["options"][1]["label"].startswith("Always"))

    def test_permission_no_suggestion(self):
        p = dict(PERM, permission_suggestions=[{"type": "setMode", "mode": "acceptEdits", "destination": "session"}])
        self.assertEqual([o["id"] for o in B.permission_request(p, "r")["options"]], ["allow", "deny"])

    def test_permission_skips_interactive_tools(self):
        self.assertIsNone(B.permission_request(dict(PERM, tool_name="AskUserQuestion"), "r"))
        self.assertIsNone(B.permission_request(dict(PERM, tool_name="ExitPlanMode"), "r"))

    def test_permission_outputs(self):
        self.assertEqual(B.permission_output(PERM, "allow"),
                         {"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": {"behavior": "allow"}}})
        a = B.permission_output(PERM, "always")["hookSpecificOutput"]["decision"]
        self.assertEqual(a["behavior"], "allow")
        self.assertEqual(a["updatedPermissions"], PERM["permission_suggestions"])
        d = B.permission_output(PERM, "deny")["hookSpecificOutput"]["decision"]
        self.assertEqual(d["behavior"], "deny")
        self.assertTrue(d["message"])
        self.assertEqual(B.permission_output(PERM, None), {})
        self.assertEqual(B.permission_output(PERM, "ok"), {})

    def test_question_requests(self):
        rs = B.question_requests(Q, "r")
        self.assertEqual(len(rs), 2)
        self.assertEqual([o["label"] for o in rs[0]["options"]], ["React", "Vue", "Svelte"])
        self.assertEqual(rs[0]["title"], "Framework (1/2)")
        self.assertIn("Component library", rs[0]["body"])
        self.assertNotEqual(rs[0]["id"], rs[1]["id"])

    def test_question_output(self):
        out = B.question_output(Q, ["1", "0"])["hookSpecificOutput"]
        self.assertEqual(out["permissionDecision"], "allow")
        self.assertEqual(out["updatedInput"]["answers"], {"Which framework?": "Vue", "Tests?": "Yes"})
        self.assertEqual(out["updatedInput"]["questions"], Q["tool_input"]["questions"])

    def test_question_fallthrough(self):
        many = json.loads(json.dumps(Q))
        many["tool_input"]["questions"][0]["options"] = [{"label": str(i)} for i in range(7)]
        self.assertIsNone(B.question_requests(many, "r"))
        ms = json.loads(json.dumps(Q))
        ms["tool_input"]["questions"][1]["multiSelect"] = True
        self.assertIsNone(B.question_requests(ms, "r"))
        self.assertIsNone(B.question_requests(dict(Q, tool_input={}), "r"))

    def test_stop(self):
        rep = B.DEFAULTS["stop_replies"]
        r = B.stop_request({"cwd": "/a/b", "last_assistant_message": "x" * 3000}, "r", rep)
        self.assertEqual((r["kind"], r["dismiss"]), ("info", False))
        r = B.stop_request({"cwd": "/a/b", "last_assistant_message": "x" * 5000}, "r", rep)
        self.assertTrue(r["body"].startswith("...") and len(r["body"]) == B.BODY_MAX_INFO)
        self.assertEqual(B.stop_output("0", rep), {})                 # Done: let it stop
        self.assertEqual(B.stop_output("2", rep)["decision"], "block")
        self.assertIn("Run the tests", B.stop_output("2", rep)["reason"])
        self.assertEqual(B.stop_output(None, rep), {})

    def test_ascii(self):
        self.assertEqual(B.ascii_text("Größe – “ok” …"), 'Groesse - "ok" ...')
        self.assertEqual(B.ascii_text("café 日本"), "cafe ??")


class Waiting(unittest.TestCase):
    def test_allow_via_tap(self):
        b = bridge()
        answer_later(b, "allow")
        out = b.handle_hook(PERM, lambda: False)
        self.assertEqual(out["hookSpecificOutput"]["decision"]["behavior"], "allow")
        show = [k for op, k in b.dev.calls if op == "show"][0]
        self.assertEqual(show["cb"], "http://192.0.2.1:8766/answer")
        self.assertEqual(show["ttl"], 125)

    def test_deny_via_tap(self):
        b = bridge()
        answer_later(b, "deny")
        self.assertEqual(b.handle_hook(PERM, lambda: False)["hookSpecificOutput"]["decision"]["behavior"], "deny")

    def test_timeout_is_neutral_and_cancels(self):
        b = bridge(wait_s=0.6)
        t = time.time()
        self.assertEqual(b.handle_hook(PERM, lambda: False), {})
        self.assertLess(time.time() - t, 2)
        self.assertEqual(b.dev.calls[-1][0], "cancel")

    def test_device_down_is_neutral_at_once(self):
        b = bridge(up=False)
        t = time.time()
        self.assertEqual(b.handle_hook(PERM, lambda: False), {})
        self.assertLess(time.time() - t, 0.5)

    def test_closed_connection_cancels(self):
        b = bridge()
        t0 = time.time()
        self.assertEqual(b.handle_hook(PERM, lambda: time.time() - t0 > 0.4), {})
        self.assertEqual(b.dev.calls[-1][0], "cancel")

    def test_two_questions(self):
        b = bridge()
        answer_later(b, "2", 0.2)
        def second():
            time.sleep(0.8)
            b.deliver(list(b.waiters)[0], "1", "test")
        threading.Thread(target=second, daemon=True).start()
        out = b.handle_hook(Q, lambda: False)
        self.assertEqual(out["hookSpecificOutput"]["updatedInput"]["answers"], {"Which framework?": "Svelte", "Tests?": "No"})

    def test_question_timeout_neutral(self):
        b = bridge(wait_s=0.3)
        self.assertEqual(b.handle_hook(Q, lambda: False), {})

    def test_stop_disabled_by_default(self):
        b = bridge()
        self.assertEqual(b.handle_hook({"hook_event_name": "Stop", "session_id": "s", "cwd": "/p"}, lambda: False), {})
        self.assertFalse([c for c in b.dev.calls if c[0] == "show"])
        self.assertEqual(b.sessions["s"]["state"], "done")

    def test_notification_is_notice(self):
        b = bridge()
        b.handle_hook({"hook_event_name": "Notification", "notification_type": "permission_prompt", "message": "needs permission",
                       "session_id": "s", "cwd": "/p"}, lambda: False)
        time.sleep(0.1)
        show = [k for op, k in b.dev.calls if op == "show"][0]
        self.assertEqual((show["kind"], show["options"]), ("notice", []))

    def test_idle_prompt_marks_session(self):
        idle = {"hook_event_name": "Notification", "notification_type": "idle_prompt", "message": "waiting",
                "session_id": "s", "cwd": "/p"}
        b = bridge()                                   # notice_types still lists idle_prompt (live config)
        self.assertIn("idle_prompt", b.cfg["notice_types"])
        b.handle_hook(idle, lambda: False)
        time.sleep(0.1)
        self.assertFalse([c for c in b.dev.calls if c[0] == "show"])
        self.assertEqual(b.session_list()[0]["state"], "input")
        b.handle_hook({"hook_event_name": "UserPromptSubmit", "session_id": "s", "cwd": "/p", "prompt": "go"}, lambda: False)
        self.assertEqual(b.session_list()[0]["state"], "working")
        b2 = bridge(idle_as_notice=True)
        b2.handle_hook(idle, lambda: False)
        time.sleep(0.1)
        self.assertEqual([k["kind"] for op, k in b2.dev.calls if op == "show"], ["notice"])

    def test_sessions(self):
        b = bridge()
        for sid, cwd, ev in [("a1", "/x/proj", "UserPromptSubmit"), ("b2", "/y/proj", "Stop"), ("c3", "/z/other", "SessionStart")]:
            b.track({"session_id": sid, "cwd": cwd, "hook_event_name": ev})
        names = {s["name"]: s["state"] for s in b.session_list()}
        self.assertEqual(names["other"], "done")
        self.assertIn("proj", names)
        self.assertEqual(len([n for n in names if n.startswith("proj")]), 2)   # same name: told apart
        b.track({"session_id": "c3", "hook_event_name": "SessionEnd"})
        self.assertEqual(len(b.session_list()), 2)


def shows(b, kind=None):
    return [k for op, k in b.dev.calls if op == "show" and (kind is None or k["kind"] == kind)]


def wait_for(cond, t=3.0):
    end = time.time() + t
    while time.time() < end:
        if cond():
            return True
        time.sleep(0.02)
    return False


SID = "0123456789abcdef-session"


class Inquiry(unittest.TestCase):
    def poll(self, b, t0, timeout=1.0, out=None):
        """a hook long-poll in a thread -> list that gets its result"""
        out = [] if out is None else out
        threading.Thread(target=lambda: out.append(b.wait_inquiry(SID, t0, timeout, "/x/ttn-node", lambda: False)), daemon=True).start()
        return out

    def test_not_armed(self):
        b = bridge()
        b.track({"session_id": SID, "cwd": "/x/ttn-node", "hook_event_name": "Stop"})
        self.assertEqual(b.handle_inquiry({"id": "i1", "session": SID[:12], "inquiry": "status"}, "t"), "not armed")
        self.assertTrue(wait_for(lambda: shows(b, "info")))
        self.assertIn("Not asked", shows(b, "info")[0]["title"])

    def test_idle_session_answered(self):
        b = bridge()
        b.track({"session_id": SID, "cwd": "/x/ttn-node", "hook_event_name": "Stop"})
        out = self.poll(b, 100.0, timeout=3)
        self.assertTrue(wait_for(lambda: b.armed(SID)))
        self.assertEqual(b.handle_inquiry({"id": "i1", "session": SID[:12], "inquiry": "status", "unread": 2}, "t"), "queued")
        self.assertEqual(b.handle_inquiry({"id": "i1", "session": SID[:12], "inquiry": "status"}, "t"), "duplicate")
        self.assertTrue(wait_for(lambda: out))
        text = out[0]["inquiry"]["text"]
        self.assertTrue(text.startswith(B.INQ_MARK) and "Status?" in text and "600 characters" in text)
        self.assertEqual(b.sessions[SID]["state"], "working")
        self.assertFalse(shows(b, "notice"))           # idle: no "queued" notice
        # the woken turn ends: its last message is the answer card
        b.handle_hook({"hook_event_name": "Stop", "session_id": SID, "cwd": "/x/ttn-node",
                       "last_assistant_message": "Working on the soak test; nothing blocked."}, lambda: False)
        self.assertTrue(wait_for(lambda: shows(b, "info")))
        card = shows(b, "info")[0]
        self.assertEqual((card["title"], card["source"], card["body"]), ("Answer: Status?", "ttn-node", "Working on the soak test; nothing blocked."))
        self.assertNotIn(SID, b.inflight)
        b.handle_hook({"hook_event_name": "Stop", "session_id": SID, "cwd": "/x/ttn-node", "last_assistant_message": "x"}, lambda: False)
        time.sleep(0.1)
        self.assertEqual(len(shows(b, "info")), 1)    # a later Stop is no answer

    def test_busy_session_queued(self):
        b = bridge()
        b.track({"session_id": SID, "cwd": "/x/ttn-node", "hook_event_name": "UserPromptSubmit"})
        out = self.poll(b, 100.0, timeout=0.6)
        self.assertTrue(wait_for(lambda: b.armed(SID)))
        self.assertEqual(b.handle_inquiry({"id": "i2", "session": SID[:12], "inquiry": "next"}, "t"), "queued")
        self.assertTrue(wait_for(lambda: shows(b, "notice")))
        self.assertIn("Queued", shows(b, "notice")[0]["title"])
        self.assertTrue(wait_for(lambda: out))
        self.assertEqual(out[0], {})                  # still busy: held
        b.handle_hook({"hook_event_name": "Stop", "session_id": SID, "cwd": "/x/ttn-node", "last_assistant_message": "done"}, lambda: False)
        out2 = self.poll(b, 200.0, timeout=2)         # the Stop hook re-arms (newer hook)
        self.assertTrue(wait_for(lambda: out2))
        self.assertIn("What's next?", out2[0]["inquiry"]["text"])

    def test_newer_hook_supersedes(self):
        b = bridge()
        out = self.poll(b, 100.0, timeout=3)
        self.assertTrue(wait_for(lambda: b.armed(SID)))
        out2 = self.poll(b, 200.0, timeout=0.3)
        self.assertTrue(wait_for(lambda: out))
        self.assertEqual(out[0], {"superseded": True})
        self.assertEqual(b.wait_inquiry(SID, 50.0, 1, None, lambda: False), {"superseded": True})
        self.assertIn(SID, b.sessions)                # bridge restarted: the hook announced the session

    def test_user_prompt_cancels_inflight(self):
        b = bridge()
        b.inflight[SID] = {"id": "x", "label": "Status?", "delivered": time.time()}
        b.handle_hook({"hook_event_name": "UserPromptSubmit", "session_id": SID, "cwd": "/p", "prompt": ""}, lambda: False)
        self.assertIn(SID, b.inflight)                # within 5 s of the hand-over: may be the woken turn itself
        b.inflight[SID]["delivered"] = time.time() - 10
        b.handle_hook({"hook_event_name": "UserPromptSubmit", "session_id": SID, "cwd": "/p", "prompt": B.INQ_MARK + " x] ..."}, lambda: False)
        self.assertIn(SID, b.inflight)
        b.handle_hook({"hook_event_name": "UserPromptSubmit", "session_id": SID, "cwd": "/p", "prompt": "do something else"}, lambda: False)
        self.assertNotIn(SID, b.inflight)

    def test_session_end_releases_hook(self):
        b = bridge()
        out = self.poll(b, 100.0, timeout=3)
        self.assertTrue(wait_for(lambda: b.armed(SID)))
        b.track({"session_id": SID, "hook_event_name": "SessionEnd"})
        self.assertTrue(wait_for(lambda: out, 2))
        self.assertEqual(out[0], {"superseded": True})

    def test_expiry(self):
        b = bridge(inquiry_hold_s=0)
        b.track({"session_id": SID, "cwd": "/x/ttn-node", "hook_event_name": "UserPromptSubmit"})
        b.arms[SID] = {"t0": 1, "seen": time.time()}
        b.handle_inquiry({"id": "i3", "session": SID[:12], "inquiry": "status"}, "t")
        time.sleep(0.01)
        b.expire_inquiries()
        self.assertFalse(b.inq_queue[SID])
        self.assertTrue(wait_for(lambda: [c for c in shows(b, "info") if "stayed busy" in c["body"]]))

    def test_pending(self):
        b = bridge()
        self.assertIn("Nothing pending", b.pending_text())
        b.track({"session_id": "a", "cwd": "/x/ttn-node", "hook_event_name": "Notification", "notification_type": "idle_prompt"})
        b.track({"session_id": "b", "cwd": "/x/demo-project", "hook_event_name": "UserPromptSubmit"})
        b.waiters["r"] = B.Waiter("r", {"source": "demo-project", "kind": "permission", "title": "Bash"})
        b.unread = 2
        t = b.pending_text()
        for part in ("Open requests: 1", "demo-project: permission Bash", "Waiting for your input: ttn-node", "Working: demo-project", "Unread cards in the inbox: 2"):
            self.assertIn(part, t)
        self.assertEqual(b.handle_inquiry({"id": "p1", "session": "", "inquiry": "pending"}, "t"), "pending")
        self.assertTrue(wait_for(lambda: shows(b, "info")))
        self.assertEqual(shows(b, "info")[0]["title"], "Pending")

    def test_device_answers_ack_only_known(self):
        b = bridge()
        b.waiters["mine"] = B.Waiter("mine", {})
        b.device_answers({"answers": [{"id": "mine", "option": "allow"}, {"id": "other", "option": "deny"},
                                      {"id": "inq-1", "type": "inquiry", "inquiry": "pending", "session": ""}], "unread": 4}, {"mine": 1}, "t")
        self.assertEqual([k for op, k in b.dev.calls if op == "ack"][0]["ids"], ["mine", "inq-1"])
        self.assertEqual(b.unread, 4)


class Say(unittest.TestCase):
    def test_say_card(self):
        b = bridge()
        code, r = b.say({"title": "Build done", "body": "x" * 5000, "source": "ttn-node"}, lambda: False)
        self.assertEqual((code, r), (200, {"ok": True}))
        c = shows(b, "info")[0]
        self.assertEqual((c["title"], c["options"], c["ttl"], len(c["body"])), ("Build done", [], 600, B.BODY_MAX_INFO))
        self.assertNotIn("cb", c)
        self.assertTrue(c["quiet"])
        self.assertEqual(bridge(up=False).say({"title": "x"}, lambda: False)[0], 503)
        self.assertEqual(b.say({}, lambda: False)[0], 400)

    def test_ask(self):
        b = bridge()
        answer_later(b, "o1")
        code, r = b.say({"title": "Merge?", "body": "PR 6", "options": ["Merge", "Wait"], "wait": 5}, lambda: False)
        self.assertEqual(r, {"ok": True, "option": "Wait", "index": 1})
        c = shows(b, "info")[0]
        self.assertEqual([o["label"] for o in c["options"]], ["Merge", "Wait"])
        self.assertEqual(c["cb"], b.cb_url)
        answer_later(b, "dismiss")
        self.assertEqual(b.say({"title": "Merge?", "options": ["Merge"], "wait": 5}, lambda: False)[1], {"ok": True, "dismissed": True})
        r = b.say({"title": "Merge?", "options": ["Merge"], "wait": 0.4}, lambda: False)[1]
        self.assertEqual((r["ok"], r["timeout"]), (False, True))
        self.assertEqual(b.say({"title": "x", "options": list("abcdef")}, lambda: False)[0], 400)


class Http(unittest.TestCase):
    """the real HTTP handlers on a free port, with ar.py as a subprocess (fake device)"""
    @classmethod
    def setUpClass(cls):
        import subprocess, sys, os
        cls.sp, cls.sys, cls.os = subprocess, sys, os
        cls.b = bridge(info_ttl_s=600)
        cls.srv = B.ThreadingHTTPServer(("127.0.0.1", 0), B.make_hook_handler(cls.b))
        cls.srv.daemon_threads = True
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.srv.server_address[1]}"
        cls.ar = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ar.py")

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def run_ar(self, *args, stdin="", timeout=30):
        return self.sp.run([self.sys.executable, self.ar, "--url", self.url, *args], input=stdin, capture_output=True,
                           text=True, timeout=timeout)

    def test_say_stdin(self):
        p = self.run_ar("say", "--title", "Summary", "--source", "ttn-node", stdin="line 1\nline 2\n")
        self.assertEqual(p.returncode, 0, p.stderr)
        c = shows(self.b, "info")[-1]
        self.assertEqual((c["title"], c["body"], c["source"]), ("Summary", "line 1\nline 2\n", "ttn-node"))

    def test_ask_cli(self):
        threading.Thread(target=lambda: (wait_for(lambda: self.b.waiters, 5), self.b.deliver(list(self.b.waiters)[0], "o0", "t")), daemon=True).start()
        p = self.run_ar("ask", "--title", "Deploy?", "--body", "now", "--option", "Yes", "--option", "No", "--wait", "10")
        self.assertEqual((p.returncode, p.stdout.strip()), (0, "Yes"))
        p = self.run_ar("ask", "--title", "Deploy?", "--option", "Yes", "--wait", "0.5")
        self.assertEqual(p.returncode, 2)

    def test_cli_bridge_down(self):
        p = self.sp.run([self.sys.executable, self.ar, "--url", "http://127.0.0.1:9", "say", "--title", "x", "--body", "y"],
                        capture_output=True, text=True, timeout=20)
        self.assertEqual(p.returncode, 1)
        self.assertIn("not reachable", p.stderr)

    def test_browser_form_post_refused(self):
        req = B.urllib.request.Request(self.url + "/say", data=b"title=x", method="POST",
                                       headers={"Content-Type": "application/x-www-form-urlencoded"})
        with self.assertRaises(B.urllib.error.HTTPError) as e:
            B.urllib.request.urlopen(req, timeout=5)
        self.assertEqual(e.exception.code, 415)

    def test_wait_inquiry_hook(self):
        """a simulated asyncRewake hook: exits 2 with the prompt on stderr when the owner asks"""
        sid = "feedc0de-1111-2222-3333-444455556666"
        self.b.track({"session_id": sid, "cwd": "/x/ttn-node", "hook_event_name": "Stop"})
        hook_in = json.dumps({"session_id": sid, "cwd": "/x/ttn-node", "hook_event_name": "Stop"})
        cmd = [self.sys.executable, self.ar, "--url", self.url, "wait-inquiry", "--poll-s", "2"]
        p = self.sp.Popen(cmd, stdin=self.sp.PIPE, stderr=self.sp.PIPE, stdout=self.sp.PIPE, text=True)
        p.stdin.write(hook_in)
        p.stdin.close()
        self.assertTrue(wait_for(lambda: self.b.armed(sid), 5))
        time.sleep(2.5)                                # survives one empty long-poll round
        r = self.run_ar("inquire", "--session", sid[:12], "--inquiry", "decisions")
        self.assertIn('"queued"', r.stdout)
        self.assertEqual(p.wait(10), 2)
        err = p.stderr.read()
        self.assertIn("Decisions for me?", err)
        self.assertIn(B.INQ_MARK, err)
        # a second hook (next Stop) supersedes a first one that is still waiting
        p1 = self.sp.Popen(cmd, stdin=self.sp.PIPE, stderr=self.sp.PIPE, text=True)
        p1.stdin.write(hook_in)
        p1.stdin.close()
        time.sleep(0.5)
        p2 = self.sp.Popen(cmd, stdin=self.sp.PIPE, stderr=self.sp.PIPE, text=True)
        p2.stdin.write(hook_in)
        p2.stdin.close()
        self.assertEqual(p1.wait(10), 0)
        self.assertEqual(p1.stderr.read(), "")
        self.b.track({"session_id": sid, "hook_event_name": "SessionEnd"})
        self.assertEqual(p2.wait(10), 0)
        # no session id in the input: nothing to do
        self.assertEqual(self.run_ar("wait-inquiry", stdin="{}").returncode, 0)

    def test_pending_endpoint(self):
        p = self.run_ar("pending")
        self.assertEqual(p.returncode, 0)
        self.assertTrue(p.stdout.strip())


class LogAndProbe(unittest.TestCase):
    def test_log_file_rotates(self):
        import os, tempfile, shutil
        d = tempfile.mkdtemp(prefix="ar-log-test-")
        try:
            path = os.path.join(d, "logs", "bridge.log")
            B.setup_log_file(path, max_bytes=2000, backups=2)
            for i in range(200):
                B.log("line", i, "x" * 40)
            files = sorted(os.listdir(os.path.dirname(path)))
            self.assertEqual(files, ["bridge.log", "bridge.log.1", "bridge.log.2"])
            self.assertTrue(all(os.path.getsize(os.path.join(d, "logs", f)) <= 2100 for f in files))
            with open(path) as f:
                self.assertIn("line 199", f.read())
        finally:
            for h in list(B.LOGGER.handlers):
                h.close()
            B.LOGGER = None
            shutil.rmtree(d, ignore_errors=True)

    def test_probe_answered(self):
        b = bridge()
        srv = B.ThreadingHTTPServer(("127.0.0.1", 0), B.make_answer_handler(b))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            url = f"http://127.0.0.1:{srv.server_address[1]}/answer"
            req = B.urllib.request.Request(url, data=json.dumps({"id": "probe-1", "type": "probe"}).encode(), method="POST",
                                           headers={"Content-Type": "application/json", "X-Ar-Token": "t" * 32})
            with B.urllib.request.urlopen(req, timeout=5) as r:
                self.assertEqual((r.status, json.loads(r.read())), (200, {"ok": True, "probe": True}))
            self.assertEqual(b.waiters, {})
        finally:
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main(verbosity=1)
