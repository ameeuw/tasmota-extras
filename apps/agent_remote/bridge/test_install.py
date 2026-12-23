#!/usr/bin/env python3
"""Tests of install.py: config, hooks merge, service files, display steps against a fake device.
Everything runs in temporary directories on 127.0.0.1; nothing is loaded into launchd / systemd.
Run: python3 -m unittest test_install   (or python3 test_install.py)"""
import json
import os
import plistlib
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import install as I

HERE = os.path.dirname(os.path.abspath(__file__))
TOKEN = "0123456789abcdef0123456789abcdef"


def readf(path, mode="r"):
    with open(path, mode) as f:
        return f.read()


def jload(path):
    return json.loads(readf(path))


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class FakeDevice:
    """mimics the agent_remote app on Tasmota: GET /ar, POST /ar (state, pair, probe), GET /cm Status 2.
    auto: what the "owner" does with a pairing: "accept" (after accept_after polls), "reject", None (nothing)"""

    def __init__(self, app=True, caps=("pair", "probe"), token=None, auto="accept", accept_after=2, probe_code=None):
        self.app, self.caps, self.token, self.auto, self.accept_after = app, list(caps), token, auto, accept_after
        self.probe_code = probe_code     # force the probe result (e.g. -1: "cannot connect")
        self.pending, self.polls, self.requests, self.pair_hosts, self.ops = None, 0, [], [], []
        dev = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def reply(self, code, obj):
                data = json.dumps(obj).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                dev.requests.append(("GET", self.path, None))
                if self.path == "/ar" and dev.app:
                    return self.reply(200, {"app": "agent_remote", "api": 2, "version": "1.2.0", "caps": dev.caps,
                                            "token_set": dev.token is not None, "pairing": dev.pending is not None})
                if self.path.startswith("/cm?"):
                    if not self.headers.get("Referer"):          # Tasmota 16 wants a Referer on /cm
                        return self.reply(403, {})
                    q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                    if q.get("cmnd") == ["Status 2"]:
                        return self.reply(200, {"StatusFWR": {"Version": "16.1.0.1(lvgl-haspmota)"}})
                return self.reply(404, {})

            def do_POST(self):
                n = int(self.headers.get("Content-Length") or 0)
                p = json.loads(self.rfile.read(n) or b"{}")
                dev.requests.append(("POST", self.path, p))
                if self.path != "/ar" or not dev.app:
                    return self.reply(404, {})
                op = p.get("op")
                if op == "pair" and "pair" in dev.caps:
                    t = p.get("token")
                    if t == dev.token:
                        return self.reply(200, {"ok": True, "paired": True})
                    if dev.pending is None:
                        dev.pending, dev.polls = t, 0
                        dev.pair_hosts.append((p.get("host"), p.get("code")))
                        return self.reply(202, {"ok": True, "pairing": "pending"})
                    if dev.pending != t:
                        return self.reply(409, {"err": "another pairing is waiting on the display"})
                    dev.polls += 1
                    if dev.auto == "accept" and dev.polls >= dev.accept_after:
                        dev.token, dev.pending = t, None
                        return self.reply(200, {"ok": True, "paired": True})
                    if dev.auto == "reject":
                        dev.pending = None
                        return self.reply(403, {"err": "pairing rejected on the display"})
                    return self.reply(202, {"ok": True, "pairing": "pending"})
                if dev.token is None or p.get("token") != dev.token:
                    return self.reply(403, {"err": "bad token"})
                if op in ("state", "show", "sessions", "cancel", "clear", "ack"):
                    dev.ops.append(op)
                    return self.reply(200, {"ok": True, "queue": [], "answers": []})
                if op == "probe" and "probe" in dev.caps:
                    if dev.probe_code is not None:
                        return self.reply(200, {"ok": True, "code": dev.probe_code})
                    req = urllib.request.Request(p["cb"], data=json.dumps({"id": "probe-1", "type": "probe"}).encode(),
                                                 method="POST", headers={"Content-Type": "application/json",
                                                                         "X-Ar-Token": dev.token})
                    try:
                        with urllib.request.urlopen(req, timeout=3) as r:
                            code = r.status
                    except urllib.error.HTTPError as e:
                        code = e.code
                    except OSError:
                        code = -1
                    return self.reply(200, {"ok": True, "code": code})
                return self.reply(400, {"err": "unknown op"})

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.srv.daemon_threads = True
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}"

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()


class Out(list):
    def __call__(self, *a):
        self.append(" ".join(str(x) for x in a))

    def text(self):
        return "\n".join(self)


class TmpCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="ar-install-test-")
        self.out = Out()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def p(self, *parts):
        return os.path.join(self.tmp, *parts)


# ----------------------------------------------------------------------------- config
class Config(TmpCase):
    def test_normalize_device(self):
        n = I.normalize_device
        self.assertEqual(n("192.0.2.10"), "http://192.0.2.10")
        self.assertEqual(n(" http://192.0.2.10/ "), "http://192.0.2.10")
        self.assertEqual(n("display.local:8080"), "http://display.local:8080")
        self.assertEqual(n("http://192.0.2.10/ar"), "http://192.0.2.10")
        for bad in ("", "ftp://x", "http://"):
            with self.assertRaises(I.InstallError):
                n(bad)

    def test_create(self):
        path = self.p("cfgdir", "config.json")
        cfg, created, changed = I.ensure_config(path, "192.0.2.10", out=self.out)
        self.assertTrue(created and changed)
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode), 0o700)
        on_disk = jload(path)
        self.assertEqual(on_disk["device_url"], "http://192.0.2.10")
        self.assertEqual(len(on_disk["token"]), 32)
        self.assertEqual(on_disk, cfg)
        self.assertNotIn(cfg["token"], self.out.text())

    def test_keep_existing_token_and_keys(self):
        path = self.p("config.json")
        I.write_config(path, {"token": TOKEN, "device_url": "http://192.0.2.10", "wait_s": 30, "extra": [1]})
        cfg, created, changed = I.ensure_config(path, None, out=self.out)
        self.assertFalse(created or changed)
        self.assertEqual(cfg["token"], TOKEN)
        cfg, _, changed = I.ensure_config(path, "192.0.2.11", hook_port=8775, out=self.out)
        self.assertTrue(changed)
        d = jload(path)
        self.assertEqual((d["token"], d["device_url"], d["wait_s"], d["extra"], d["hook_port"]),
                         (TOKEN, "http://192.0.2.11", 30, [1], 8775))
        self.assertIn("device_url: http://192.0.2.10 -> http://192.0.2.11", self.out.text())
        self.assertNotIn(TOKEN, self.out.text())

    def test_missing_token_regenerated_loudly(self):
        path = self.p("config.json")
        I.write_config(path, {"device_url": "http://192.0.2.10"})
        cfg, _, changed = I.ensure_config(path, out=self.out)
        self.assertTrue(changed and len(cfg["token"]) == 32)
        self.assertIn("paired again", self.out.text())

    def test_device_required(self):
        path = self.p("config.json")
        with self.assertRaises(I.InstallError) as e:
            I.ensure_config(path, None, ask=None, out=self.out)
        self.assertIn("--device", str(e.exception))
        self.assertFalse(os.path.exists(path))
        cfg, _, _ = I.ensure_config(path, None, ask=lambda prompt: "192.0.2.12", out=self.out)
        self.assertEqual(cfg["device_url"], "http://192.0.2.12")

    def test_invalid_json_untouched(self):
        path = self.p("config.json")
        with open(path, "w") as f:
            f.write("{nope")
        with self.assertRaises(I.InstallError):
            I.ensure_config(path, "192.0.2.10", out=self.out)
        self.assertEqual(readf(path), "{nope")

    def test_dry_run_writes_nothing(self):
        path = self.p("c", "config.json")
        I.ensure_config(path, "192.0.2.10", dry=True, out=self.out)
        self.assertFalse(os.path.exists(path))
        self.assertIn("would be created", self.out.text())

    def test_bridge_refuses_config_without_device(self):
        import agent_remote_bridge as B
        path = self.p("config.json")
        I.write_config(path, {"token": TOKEN})
        with self.assertRaises(SystemExit) as e:
            B.load_config(path)
        self.assertIn("install --device", str(e.exception))
        self.assertEqual(B.load_config(path, need_device=False)["token"], TOKEN)
        self.assertEqual(B.DEFAULTS["device_url"], "")


# ----------------------------------------------------------------------------- hooks
AR_NEW = "/opt/agent-remote/apps/agent_remote/bridge/ar.py"


def block(port=8765, ar=AR_NEW, py="/usr/bin/python3"):
    return I.hooks_block(py, ar, port)


class Hooks(TmpCase):
    def test_block_matches_example(self):
        ex = jload(os.path.join(HERE, "hooks.example.json"))["hooks"]
        self.assertEqual(I.hooks_block("python3", "/ABSOLUTE/PATH/TO/apps/agent_remote/bridge/ar.py"), ex)

    def test_block_other_port_and_spaces(self):
        b = I.hooks_block("/usr/bin/python3", "/Users/a b/ar.py", 8775)
        cmd = b["Stop"][0]["hooks"][1]["command"]
        self.assertEqual(cmd, "/usr/bin/python3 '/Users/a b/ar.py' --url http://127.0.0.1:8775 wait-inquiry")
        self.assertTrue(I.is_ours(b["Stop"][0]["hooks"][1]))
        self.assertEqual(b["Stop"][0]["hooks"][0]["url"], "http://127.0.0.1:8775/hook")

    def test_recognition(self):
        self.assertTrue(I.is_ours({"type": "http", "url": "http://localhost:9000/hook"}))
        self.assertFalse(I.is_ours({"type": "http", "url": "http://example.com/hook"}))
        self.assertFalse(I.is_ours({"type": "http", "url": "http://127.0.0.1:8765/other"}))
        self.assertTrue(I.is_ours({"type": "command", "command": "python3 /x/ar.py wait-inquiry"}))
        self.assertFalse(I.is_ours({"type": "command", "command": "python3 /x/ar.py say --title x"}))
        self.assertFalse(I.is_ours({"type": "command", "command": "echo wait-inquiry"}))

    def test_empty_settings(self):
        new, summary = I.merge_hooks({}, block())
        self.assertEqual(new, {"hooks": block()})
        self.assertEqual(len([s for s in summary if s.startswith("+")]), 9)

    def test_existing_unrelated_hooks_kept(self):
        mine = {"type": "command", "command": "~/bin/notify.sh"}
        s = {"model": "opus", "permissions": {"allow": ["Bash(ls:*)"]},
             "hooks": {"Stop": [{"hooks": [mine]}], "PostToolUse": [{"matcher": "Edit", "hooks": [mine]}]}}
        new, _ = I.merge_hooks(s, block())
        self.assertEqual(new["model"], "opus")
        self.assertEqual(new["permissions"], s["permissions"])
        self.assertEqual(new["hooks"]["PostToolUse"], s["hooks"]["PostToolUse"])
        self.assertEqual(new["hooks"]["Stop"][0], {"hooks": [mine]})            # first, untouched
        self.assertEqual(new["hooks"]["Stop"][1], block()["Stop"][0])           # ours appended
        self.assertEqual(s["hooks"]["Stop"], [{"hooks": [mine]}], "input not modified")

    def test_old_path_and_port_updated_in_place(self):
        old = block(8765, "/old/place/ar.py", "python3")
        mine = {"type": "command", "command": "~/bin/log.sh"}
        old["Stop"][0]["hooks"].insert(0, mine)                                 # a foreign hook in our group
        other = {"hooks": [{"type": "command", "command": "~/bin/other.sh"}]}
        s = {"hooks": dict(old, Stop=[other] + old["Stop"])}
        new, summary = I.merge_hooks(s, block(8775))
        stop = new["hooks"]["Stop"]
        self.assertEqual(stop[0], other)
        self.assertEqual(len(stop), 2, "no second group added")
        self.assertEqual(stop[1]["hooks"][0], mine)
        self.assertEqual(stop[1]["hooks"][1:], block(8775)["Stop"][0]["hooks"])
        self.assertTrue(any(x.startswith("~ Stop") for x in summary))
        self.assertNotIn("/old/place", json.dumps(new))
        self.assertNotIn("8765", json.dumps(new))

    def test_stale_entries_removed(self):
        s = {"hooks": {"PostToolUse": [{"hooks": [{"type": "http", "url": "http://127.0.0.1:8765/hook", "timeout": 5}]}],
                       "PreCompact": [{"hooks": [{"type": "http", "url": "http://127.0.0.1:8765/hook"},
                                                 {"type": "command", "command": "keep.sh"}]}]}}
        new, summary = I.merge_hooks(s, block())
        self.assertNotIn("PostToolUse", new["hooks"])
        self.assertEqual(new["hooks"]["PreCompact"], [{"hooks": [{"type": "command", "command": "keep.sh"}]}])
        self.assertTrue(any(x.startswith("- PostToolUse") for x in summary))

    def test_idempotent(self):
        once, _ = I.merge_hooks({"x": 1}, block())
        twice, summary = I.merge_hooks(once, block())
        self.assertEqual(once, twice)
        self.assertTrue(all(x.startswith("=") for x in summary), summary)

    def test_file_invalid_json_refused(self):
        path = self.p(".claude", "settings.json")
        os.makedirs(os.path.dirname(path))
        with open(path, "w") as f:
            f.write('{"hooks": {,}')
        with self.assertRaises(I.InstallError):
            I.update_settings_file(path, lambda s: I.merge_hooks(s, block()), out=self.out)
        self.assertEqual(readf(path), '{"hooks": {,}')
        self.assertEqual(os.listdir(os.path.dirname(path)), ["settings.json"], "no backup, no temp file")

    def test_file_backup_idempotent_and_uninstall(self):
        path = self.p(".claude", "settings.json")
        os.makedirs(os.path.dirname(path))
        mine = {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "~/bin/notify.sh"}]}]}, "theme": "dark"}
        with open(path, "w") as f:
            json.dump(mine, f)
        os.chmod(path, 0o640)
        r = I.update_settings_file(path, lambda s: I.merge_hooks(s, block()), out=self.out)
        self.assertEqual(r, "changed")
        baks = [f for f in os.listdir(os.path.dirname(path)) if ".bak-" in f]
        self.assertEqual(len(baks), 1)
        self.assertEqual(jload(os.path.join(os.path.dirname(path), baks[0])), mine)
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o640, "mode kept")
        self.assertIn("+", self.out.text())
        self.assertIn("(after)", self.out.text(), "diff printed")
        self.assertEqual(I.count_ours(jload(path))[0], 9)
        # second run: nothing written, no second backup
        self.assertEqual(I.update_settings_file(path, lambda s: I.merge_hooks(s, block()), out=self.out), "unchanged")
        self.assertEqual(len([f for f in os.listdir(os.path.dirname(path)) if ".bak-" in f]), 1)
        # dry run of an uninstall: nothing written
        before = readf(path)
        self.assertEqual(I.update_settings_file(path, I.remove_hooks, dry=True, out=self.out), "dry")
        self.assertEqual(readf(path), before)
        # uninstall: only ours removed
        time.sleep(1.1)                       # another timestamp for the backup
        self.assertEqual(I.update_settings_file(path, I.remove_hooks, out=self.out), "changed")
        self.assertEqual(jload(path), mine)

    def test_remove_drops_hooks_key_we_emptied(self):
        new, summary = I.remove_hooks({"hooks": block(), "a": 1})
        self.assertEqual(new, {"a": 1})
        self.assertEqual(len(summary), 9)
        self.assertEqual(I.remove_hooks({"hooks": {}})[0], {"hooks": {}}, "an empty hooks object we did not empty stays")

    def test_missing_file_created(self):
        path = self.p("proj", ".claude", "settings.local.json")
        self.assertEqual(I.update_settings_file(path, lambda s: I.merge_hooks(s, block()), out=self.out), "changed")
        self.assertEqual(jload(path), {"hooks": block()})


# ----------------------------------------------------------------------------- service files
class FakeRunner:
    def __init__(self, loaded=True):
        self.cmds, self.loaded = [], loaded

    def __call__(self, cmd, quiet=False):
        self.cmds.append(cmd)
        if cmd[:2] == ["launchctl", "print"]:
            return (0, "\tstate = running\n\tpid = 42\n") if self.loaded else (113, "")
        return 0, "active\n"


class Service(TmpCase):
    def test_launchd_plist(self):
        paths = I.Paths(root=self.tmp, platform="darwin")
        d = plistlib.loads(I.service_content("/usr/bin/python3", paths))
        self.assertEqual(d["Label"], "local.agent-remote.bridge")
        self.assertEqual(d["ProgramArguments"], ["/usr/bin/python3", I.BRIDGE_PY, "--config",
                                                 self.p(".config", "agent-remote", "config.json"), "--log-file",
                                                 self.p("Library", "Logs", "agent-remote-bridge.log")])
        self.assertIs(d["RunAtLoad"], True)
        self.assertIs(d["KeepAlive"], True)
        self.assertEqual(d["StandardOutPath"], self.p("Library", "Logs", "agent-remote-bridge.stderr.log"))
        self.assertEqual(paths.service_file, self.p("Library", "LaunchAgents", "local.agent-remote.bridge.plist"))
        self.assertIn("-v", plistlib.loads(I.service_content("/usr/bin/python3", paths, verbose=True))["ProgramArguments"])

    def test_systemd_unit(self):
        paths = I.Paths(root=self.tmp, platform="linux", config=self.p("my conf", "c.json"))
        u = I.service_content("/usr/bin/python3", paths).decode()
        self.assertIn(f'ExecStart=/usr/bin/python3 {I.BRIDGE_PY} --config "{self.p("my conf", "c.json")}" '
                      f'--log-file {self.p(".local", "state", "agent-remote", "bridge.log")}\n', u)
        for line in ("Restart=always", "WantedBy=default.target", "[Service]"):
            self.assertIn(line, u)
        self.assertEqual(paths.service_file, self.p(".config", "systemd", "user", "agent-remote-bridge.service"))

    def test_root_writes_but_never_loads(self):
        for plat in ("darwin", "linux"):
            paths = I.Paths(root=self.tmp, platform=plat)
            run = FakeRunner()
            self.assertEqual(I.install_service("/usr/bin/python3", paths, run, out=self.out), "written")
            self.assertTrue(os.path.exists(paths.service_file))
            self.assertEqual(run.cmds, [], "no launchctl / systemctl for a service file outside the system place")
            self.assertFalse(I.Paths(service_dir=self.tmp, platform=plat).load_service)
            I.uninstall_service(paths, run, out=self.out)
            self.assertFalse(os.path.exists(paths.service_file))
            self.assertEqual(run.cmds, [])

    def test_dry_run_writes_nothing(self):
        paths = I.Paths(root=self.tmp, platform="darwin")
        I.install_service("/usr/bin/python3", paths, I.Runner(True, self.out), dry=True, out=self.out)
        self.assertFalse(os.path.exists(paths.service_file))
        self.assertIn("<string>local.agent-remote.bridge</string>", self.out.text())

    def test_commands_darwin(self):
        paths = I.Paths(root=self.tmp, platform="darwin")
        paths.load_service = True             # the commands go to the fake runner only
        run = FakeRunner(loaded=True)
        self.assertEqual(I.install_service("/usr/bin/python3", paths, run, out=self.out), "started")
        verbs = [c[1] for c in run.cmds]
        self.assertEqual(verbs[:3], ["print", "bootout", "bootstrap"])
        self.assertEqual(run.cmds[2][3:], [paths.service_file])
        run = FakeRunner(loaded=True)
        I.uninstall_service(paths, run, out=self.out)
        self.assertEqual([c[1] for c in run.cmds], ["print", "bootout"])

    def test_commands_linux(self):
        paths = I.Paths(root=self.tmp, platform="linux")
        paths.load_service = True
        run = FakeRunner()
        self.assertEqual(I.install_service("/usr/bin/python3", paths, run, out=self.out), "started")
        self.assertEqual(run.cmds[:3], [["systemctl", "--user", "daemon-reload"],
                                        ["systemctl", "--user", "enable", I.UNIT],
                                        ["systemctl", "--user", "restart", I.UNIT]])
        run = FakeRunner()
        I.uninstall_service(paths, run, out=self.out)
        self.assertEqual(run.cmds[0], ["systemctl", "--user", "disable", "--now", I.UNIT])


# ----------------------------------------------------------------------------- display steps
class Display(TmpCase):
    def dev(self, **kw):
        d = FakeDevice(**kw)
        self.addCleanup(d.close)
        return d

    def test_check_with_app(self):
        d = self.dev()
        r = I.check_device(d.url, self.out)
        self.assertTrue(r["reachable"] and r["app"])
        self.assertEqual(r["firmware"], "16.1.0.1(lvgl-haspmota)")
        self.assertIn("agent_remote app 1.2.0", self.out.text())

    def test_check_without_app(self):
        d = self.dev(app=False)
        r = I.check_device(d.url, self.out)
        self.assertTrue(r["reachable"])
        self.assertFalse(r["app"])
        self.assertIn("WARNING", self.out.text())
        self.assertIn("agent_remote.tapp", self.out.text())

    def test_check_unreachable(self):
        r = I.check_device(f"http://127.0.0.1:{free_port()}", self.out)
        self.assertFalse(r["reachable"])
        self.assertIn("NOT reachable", self.out.text())

    def test_pair_confirmed(self):
        d = self.dev(auto="accept", accept_after=2)
        info = I.check_device(d.url, Out())["info"]
        self.assertEqual(I.pair(d.url, TOKEN, "laptop", info, self.out, timeout=10, poll=0.1, code="4821"), "paired")
        self.assertEqual(d.token, TOKEN)
        self.assertEqual(d.pair_hosts, [("laptop", "4821")])
        self.assertIn("code 4821", self.out.text())
        self.assertNotIn(TOKEN, self.out.text())
        # token only in POST bodies, never in a URL (no /cm with the token)
        self.assertFalse(any(TOKEN in r[1] for r in d.requests))
        self.assertEqual(I.pair(d.url, TOKEN, "laptop", info, Out(), timeout=5, poll=0.1), "paired")
        self.assertEqual(len(d.pair_hosts), 1, "already paired: no second pairing screen")

    def test_pair_rejected_and_timeout(self):
        d = self.dev(auto="reject")
        info = I.check_device(d.url, Out())["info"]
        self.assertEqual(I.pair(d.url, TOKEN, "laptop", info, self.out, timeout=5, poll=0.1), "refused")
        self.assertIsNone(d.token)
        d = self.dev(auto=None)
        self.assertEqual(I.pair(d.url, TOKEN, "laptop", info, self.out, timeout=0.5, poll=0.1), "timeout")

    def test_pair_old_app_manual(self):
        d = self.dev(caps=())
        info = I.check_device(d.url, Out())["info"]
        self.assertEqual(I.pair(d.url, TOKEN, "laptop", info, self.out, timeout=2, poll=0.1), "manual")
        self.assertIn("ArToken", self.out.text())
        self.assertNotIn(TOKEN, self.out.text())
        self.assertFalse(any(r[2] and r[2].get("op") == "pair" for r in d.requests))

    def test_pair_dry_run_sends_nothing(self):
        d = self.dev()
        info = I.check_device(d.url, Out())["info"]
        self.assertEqual(I.pair(d.url, TOKEN, "laptop", info, self.out, dry=True), "dry")
        self.assertEqual(d.pair_hosts, [])

    def test_probe_own_listener(self):
        d = self.dev(token=TOKEN)
        self.assertTrue(I.probe_callback(d.url, TOKEN, "127.0.0.1", free_port(), self.out))
        self.assertIn("callback path ok", self.out.text())

    def test_probe_port_in_use_by_bridge(self):
        import agent_remote_bridge as B
        d = self.dev(token=TOKEN)
        b = B.Bridge(dict(B.DEFAULTS, token=TOKEN, device_url=d.url))
        srv = ThreadingHTTPServer(("127.0.0.1", 0), B.make_answer_handler(b))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        self.assertTrue(I.probe_callback(d.url, TOKEN, "127.0.0.1", srv.server_address[1], self.out))

    def test_probe_unreachable(self):
        d = self.dev(token=TOKEN, probe_code=-1)
        self.assertFalse(I.probe_callback(d.url, TOKEN, "127.0.0.1", free_port(), self.out))
        self.assertIn("polling", self.out.text())

    def test_probe_old_app(self):
        d = self.dev(token=TOKEN, caps=("pair",))
        self.assertIsNone(I.probe_callback(d.url, TOKEN, "127.0.0.1", free_port(), self.out))
        self.assertIn("older", self.out.text())


# ----------------------------------------------------------------------------- whole commands (subprocess)
class EndToEnd(TmpCase):
    def run_cli(self, *args):
        p = subprocess.run([sys.executable, os.path.join(HERE, "agent_remote_bridge.py"), *args], cwd=self.tmp,
                           capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
        return p.returncode, p.stdout + p.stderr

    def test_install_status_uninstall(self):
        d = FakeDevice(auto="accept", accept_after=1)
        self.addCleanup(d.close)
        hook_port, cb_port = free_port(), free_port()
        rc, out = self.run_cli("install", "--root", self.tmp, "--device", d.url, "--hooks", "user", "--yes",
                               "--hook-port", str(hook_port), "--callback-port", str(cb_port), "--pair-timeout", "10",
                               "--platform", "darwin")
        self.assertEqual(rc, 0, out)
        cfg = jload(self.p(".config", "agent-remote", "config.json"))
        self.assertEqual(d.token, cfg["token"])
        self.assertNotIn(cfg["token"], out)
        self.assertIn("callback path ok", out)
        self.assertIn("not loaded", out)
        plist = plistlib.loads(readf(self.p("Library", "LaunchAgents", "local.agent-remote.bridge.plist"), "rb"))
        self.assertEqual(plist["Label"], "local.agent-remote.bridge")
        settings = jload(self.p(".claude", "settings.json"))
        self.assertEqual(I.count_ours(settings)[0], 9)
        self.assertIn(f"--url http://127.0.0.1:{hook_port}", settings["hooks"]["Stop"][0]["hooks"][1]["command"])
        # again: nothing changes, token kept, no second pairing
        rc, out2 = self.run_cli("install", "--root", self.tmp, "--hooks", "user", "--yes", "--no-service",
                                "--platform", "darwin")
        self.assertEqual(rc, 0, out2)
        self.assertIn("already paired", out2)
        self.assertIn("nothing to change", out2)
        self.assertEqual(jload(self.p(".config", "agent-remote", "config.json"))["token"], cfg["token"])
        rc, st = self.run_cli("status", "--root", self.tmp, "--platform", "darwin")
        self.assertEqual(rc, 0, st)
        self.assertIn("token: set", st)
        self.assertIn("9 agent remote entries", st)
        self.assertIn("agent_remote 1.2.0", st)
        self.assertNotIn(cfg["token"], st)
        rc, un = self.run_cli("uninstall", "--root", self.tmp, "--hooks", "project", "--hooks-only", "--platform", "darwin")
        self.assertEqual(rc, 0, un)
        self.assertTrue(os.path.exists(self.p("Library", "LaunchAgents", "local.agent-remote.bridge.plist")),
                        "--hooks-only leaves the service")
        rc, un = self.run_cli("uninstall", "--root", self.tmp, "--hooks", "user", "--purge", "--platform", "darwin")
        self.assertEqual(rc, 0, un)
        self.assertFalse(os.path.exists(self.p(".config", "agent-remote", "config.json")))
        self.assertFalse(os.path.exists(self.p("Library", "LaunchAgents", "local.agent-remote.bridge.plist")))
        self.assertNotIn("hooks", jload(self.p(".claude", "settings.json")))

    def test_install_without_device_non_interactive(self):
        rc, out = self.run_cli("install", "--root", self.tmp, "--yes", "--no-service")
        self.assertEqual(rc, 2)
        self.assertIn("--device", out)
        self.assertFalse(os.path.exists(self.p(".config", "agent-remote", "config.json")))

    def test_dry_run(self):
        d = FakeDevice()
        self.addCleanup(d.close)
        rc, out = self.run_cli("install", "--root", self.tmp, "--device", d.url, "--hooks", "project", "--dry-run",
                               "--platform", "linux")
        self.assertEqual(rc, 0, out)
        self.assertEqual(os.listdir(self.tmp), [], "dry run wrote nothing")
        self.assertEqual(d.pair_hosts, [])
        self.assertIn("would", out)


if __name__ == "__main__":
    unittest.main(verbosity=1)
