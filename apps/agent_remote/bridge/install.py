#!/usr/bin/env python3
"""install.py: set up the agent remote bridge on this computer (Python standard library only).

Also reachable as `agent_remote_bridge.py install|uninstall|status ...`.

  install    1 config (~/.config/agent-remote/config.json, mode 600; an existing token is kept)
             2 check the display (GET /ar: app, version; Tasmota firmware version)
             3 pair: the display asks on its touch screen "Pair with <this computer>?" with a code
               that is printed here as well; the token travels only in the body of POST /ar
             4 check that the display can reach the bridge's callback port (else: answers by polling only)
             5 background service: launchd agent (macOS) / systemd user unit (Linux), log file capped
             6 Claude Code hooks: print them (default), or merge them into the user or project settings
             7 offer a test card, print what to do next
  uninstall  stop and remove the service; --hooks user|project removes our hook entries (--hooks-only:
             nothing else); --purge also removes the config file and the logs
  status     config, service, bridge health, display, hooks in the settings files

Every path can be redirected (tests, trying it out): --root DIR stands in for the home directory;
--config, --settings, --service-dir, --log-file set single paths. A service file written to a non-default
place (--root or --service-dir) is never loaded with launchctl / systemctl. --dry-run writes nothing,
starts nothing and sends nothing but read-only requests.
"""
import argparse
import copy
import difflib
import errno
import json
import os
import plistlib
import re
import secrets
import shlex
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import agent_remote_bridge as B  # noqa: E402

LABEL = "local.agent-remote.bridge"
UNIT = "agent-remote-bridge.service"
BRIDGE_PY = os.path.join(HERE, "agent_remote_bridge.py")
AR_PY = os.path.join(HERE, "ar.py")
SIMULATE_PY = os.path.join(HERE, "simulate.py")
DEFAULT_HOOK_PORT = 8765
PAIR_TIMEOUT_S = 75

TAPP_HELP = ("Install the app: build it with `apps/pack.sh agent_remote` in the repository (or take "
             "apps/dist/agent_remote.tapp), upload it in the Tasmota web UI (Tools > Manage File System, to the "
             "root folder), then restart the display (Main Menu > Restart).")


class InstallError(Exception):
    pass


# ----------------------------------------------------------------------------- paths
class Paths:
    """every file the installer reads or writes; root stands in for the home directory"""

    def __init__(self, root=None, platform=None, config=None, settings=None, service_dir=None, log_file=None,
                 cwd=None):
        self.home = os.path.abspath(os.path.expanduser(root)) if root else os.path.expanduser("~")
        self.platform = platform or ("darwin" if sys.platform == "darwin" else "linux")
        self.config = os.path.abspath(config) if config else os.path.join(self.home, ".config", "agent-remote", "config.json")
        self.settings = os.path.abspath(settings) if settings else None
        self.cwd = os.path.abspath(cwd or os.getcwd())
        self.user_settings = os.path.join(self.home, ".claude", "settings.json")
        self.project_settings = os.path.join(self.cwd, ".claude", "settings.local.json")
        if self.platform == "darwin":
            sdir = os.path.join(self.home, "Library", "LaunchAgents")
            self.service_file_name = LABEL + ".plist"
            log = os.path.join(self.home, "Library", "Logs", "agent-remote-bridge.log")
            self.out_log = os.path.join(self.home, "Library", "Logs", "agent-remote-bridge.stderr.log")
        else:
            sdir = os.path.join(self.home, ".config", "systemd", "user")
            self.service_file_name = UNIT
            log = os.path.join(self.home, ".local", "state", "agent-remote", "bridge.log")
            self.out_log = None           # systemd keeps stdout/stderr in the journal
        self.service_dir = os.path.abspath(service_dir) if service_dir else sdir
        self.service_file = os.path.join(self.service_dir, self.service_file_name)
        self.log_file = os.path.abspath(log_file) if log_file else log
        # launchctl / systemctl only for the real place: a service file somewhere else is a test or a preview
        self.load_service = root is None and service_dir is None

    def hooks_file(self, scope):
        if self.settings:
            return self.settings
        return self.user_settings if scope == "user" else self.project_settings


def default_python():
    """the Python running this; on macOS the stable /usr/bin/python3 shim instead of the Command Line
    Tools' internal path (that one moves with CLT updates)"""
    exe = os.path.abspath(sys.executable)
    if sys.platform == "darwin" and exe.startswith(("/Library/Developer/CommandLineTools/", "/Applications/Xcode")) \
            and os.path.exists("/usr/bin/python3"):
        return "/usr/bin/python3"
    return exe


# ----------------------------------------------------------------------------- config
def normalize_device(s):
    """'192.0.2.10', 'display.local', 'http://192.0.2.10/' -> 'http://192.0.2.10'"""
    s = (s or "").strip()
    if not s:
        raise InstallError("empty display address")
    if "://" not in s:
        s = "http://" + s
    u = urllib.parse.urlparse(s)
    if u.scheme not in ("http", "https") or not u.hostname:
        raise InstallError(f"not a host name, IP address or http URL: {s}")
    path = u.path.rstrip("/")
    if path.endswith("/ar"):
        path = path[:-3]
    return f"{u.scheme}://{u.netloc}{path}"


def write_config(path, cfg):
    """atomic, mode 600, directory 700"""
    d = os.path.dirname(path)
    os.makedirs(d, mode=0o700, exist_ok=True)
    tmp = f"{path}.tmp-{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(cfg, f, indent=2)
            f.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def ensure_config(path, device=None, hook_port=None, callback_port=None, ask=None, dry=False, out=print):
    """create or update the config -> (cfg, created, changed). Keeps every key and an existing token."""
    created = not os.path.exists(path)
    if created:
        cfg = B.new_config()
    else:
        try:
            with open(path) as f:
                cfg = json.load(f)
        except ValueError as e:
            raise InstallError(f"{path} is not valid JSON ({e}); fix or move it (it was not touched)")
        if not isinstance(cfg, dict):
            raise InstallError(f"{path} is not a JSON object; fix or move it (it was not touched)")
    changed = created
    new_token = False
    if len(cfg.get("token") or "") < 16:
        if not created:
            out("  the config has no usable token: a new one is generated (the display must be paired again)")
        cfg["token"] = secrets.token_hex(16)
        changed = new_token = True
    if device:
        dev = normalize_device(device)
        if cfg.get("device_url") != dev:
            if cfg.get("device_url"):
                out(f"  device_url: {cfg.get('device_url')} -> {dev}")
            cfg["device_url"] = dev
            changed = True
    if not cfg.get("device_url"):
        if ask is None:
            raise InstallError("no display address: give --device <IP, host name or http URL of the display>")
        a = ask("Address of the display (IP, host name or http URL): ").strip()
        cfg["device_url"] = normalize_device(a)
        changed = True
    for key, v in (("hook_port", hook_port), ("callback_port", callback_port)):
        if v and cfg.get(key, B.DEFAULTS[key]) != v:
            cfg[key] = v
            changed = True
    if changed and not dry:
        write_config(path, cfg)
    verb = "would be " if dry else ""
    if created:
        out(f"  config {path}: {verb}created (mode 600, new token)")
    elif changed:
        out(f"  config {path}: {verb}updated" + ("" if new_token else " (token kept)"))
    else:
        out(f"  config {path}: kept as it is (token kept)")
    return cfg, created, changed


# ----------------------------------------------------------------------------- HTTP helpers
def http_json(url, body=None, timeout=4.0, headers=None):
    """-> (status, dict). status 0: not reachable; the dict then has "error". Non-JSON bodies: {"raw": text}"""
    data = None if body is None else json.dumps(body).encode()
    h = {"Content-Type": "application/json"} if body is not None else {}
    h.update(headers or {})
    req = urllib.request.Request(url, data=data, method="GET" if body is None else "POST", headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            st, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        st, raw = e.code, e.read()
    except (OSError, ValueError) as e:
        return 0, {"error": str(e)}
    try:
        j = json.loads(raw or b"{}")
        return st, j if isinstance(j, dict) else {"value": j}
    except ValueError:
        return st, {"raw": raw[:200].decode("utf-8", "replace")}


# ----------------------------------------------------------------------------- display steps
def check_device(dev, out=print):
    """GET /ar (+ Status 2 for the firmware) -> {"reachable", "app", "info", "firmware"}"""
    st, j = http_json(dev + "/ar")
    app = st == 200 and j.get("app") == "agent_remote"
    fw = None
    st2, j2 = http_json(dev + "/cm?cmnd=" + urllib.parse.quote("Status 2"), headers={"Referer": dev + "/"})
    if st2 == 200:
        fw = (j2.get("StatusFWR") or {}).get("Version")
    res = {"reachable": st != 0 or st2 != 0, "app": app, "info": j if app else {}, "firmware": fw}
    if not res["reachable"]:
        out(f"  display {dev}: NOT reachable ({j.get('error')}). Check the address and that it is on the network.")
        return res
    out(f"  display {dev}: Tasmota {fw or '(version not readable: web password?)'}")
    if app:
        caps = j.get("caps") or []
        out(f"  agent_remote app {j.get('version', '(old version)')}, api {j.get('api')}, token set: "
            f"{'yes' if j.get('token_set') else 'no'}, pairing on the display: {'yes' if 'pair' in caps else 'no'}")
    else:
        out("  WARNING: the agent_remote app does not answer at /ar (not installed, or not started).")
        out("  " + TAPP_HELP)
    return res


def pair(dev, token, name, info, out=print, timeout=PAIR_TIMEOUT_S, poll=1.0, dry=False, code=None):
    """put the token on the display with a confirmation on its touch screen
    -> "paired" | "manual" | "refused" | "timeout" | "failed" | "dry" """
    st, j = http_json(dev + "/ar", {"op": "state", "token": token})
    if st == 200:
        out("  already paired: the display accepts this computer's token")
        return "paired"
    if "pair" not in (info.get("caps") or []):
        out("  this app version cannot pair from here. Upload the new agent_remote.tapp (see the README), or set")
        out("  the token by hand in the Tasmota console: ArToken <the \"token\" value from the config file>")
        out("  (a console command can appear in the device log; the pairing over /ar does not).")
        return "manual"
    if dry:
        out("  would ask the display to pair (dry run)")
        return "dry"
    code = code or f"{secrets.randbelow(10000):04d}"
    body = {"op": "pair", "token": token, "host": name, "code": code}
    st, j = http_json(dev + "/ar", body)
    if st == 200:
        out("  paired")
        return "paired"
    if st != 202:
        out(f"  pairing not started: HTTP {st} {j.get('err') or j.get('error') or ''}")
        return "failed"
    out(f"  >>> On the display: \"Pair with {name}?\", code {code}. Check the code and tap Pair "
        f"(waiting up to {int(timeout)} s) <<<")
    end = time.time() + timeout
    while time.time() < end:
        time.sleep(poll)
        st, j = http_json(dev + "/ar", body)
        if st == 200:
            out("  paired: the display stored the token")
            return "paired"
        if st in (0, 202):
            continue
        out(f"  not paired: {j.get('err') or ('HTTP %d' % st)}")
        return "refused"
    out("  not paired: nobody confirmed on the display in time (run install again to retry)")
    return "timeout"


class _ProbeHandler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        srv = self.server
        n = int(self.headers.get("Content-Length") or 0)
        try:
            a = json.loads(self.rfile.read(min(n, 4096)) or b"{}")
        except ValueError:
            a = {}
        ok = self.path == "/answer" and a.get("type") == "probe" and \
            secrets.compare_digest(self.headers.get("X-Ar-Token", ""), srv.token)
        if ok:
            srv.got.set()
        data = json.dumps({"ok": ok, "probe": True}).encode()
        self.send_response(200 if ok else 403)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def callback_address(cfg):
    host = urllib.parse.urlparse(cfg["device_url"]).hostname
    return cfg.get("callback_host") or B.local_ip_for(host)


def probe_callback(dev, token, lan, port, out=print, dry=False):
    """ask the display to POST to http://lan:port/answer -> True / False / None (could not check).
    Listens on that port itself unless something (the running bridge) already does."""
    cb = f"http://{lan}:{port}/answer"
    if dry:
        out(f"  would ask the display to call {cb} (dry run)")
        return None
    srv = None
    try:
        srv = ThreadingHTTPServer((lan, port), _ProbeHandler)
        srv.daemon_threads = True
        srv.token, srv.got = token, threading.Event()
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    except OSError as e:
        if e.errno != errno.EADDRINUSE:
            out(f"  cannot listen on {lan}:{port} ({e}); the callback check is skipped")
            return None
        srv = None                        # in use: the bridge already runs there and answers the probe
    try:
        st, j = http_json(dev + "/ar", {"op": "probe", "token": token, "cb": cb}, timeout=10)
        if srv is not None:
            srv.got.wait(1.0)
    finally:
        if srv is not None:
            srv.shutdown()
            srv.server_close()
    if st == 400 and j.get("err") == "unknown op":
        out("  callback check skipped: the app on the display is older (no probe). Answers still work by polling.")
        return None
    if st != 200:
        out(f"  callback check failed: HTTP {st} {j.get('err') or j.get('error') or ''}")
        return None
    code = j.get("code")
    ok = srv.got.is_set() if srv is not None else isinstance(code, int) and 100 <= code < 600
    if ok:
        out(f"  callback path ok: the display reached {cb}")
    else:
        out(f"  the display could NOT reach {cb} (result {code}). Taps still arrive, but only by polling (about")
        out("  1 s later) and inquiries from the display wait for the next heartbeat (up to 20 s). Check the")
        out("  firewall of this computer (macOS: allow incoming connections for python3) or set callback_host.")
    return ok


# ----------------------------------------------------------------------------- service files
def service_args(python, paths, verbose=False):
    args = [python, BRIDGE_PY, "--config", paths.config, "--log-file", paths.log_file]
    return args + (["-v"] if verbose else [])


def launchd_plist(args, paths):
    d = {"Label": LABEL, "ProgramArguments": list(args), "RunAtLoad": True, "KeepAlive": True,
         "ThrottleInterval": 10, "StandardOutPath": paths.out_log, "StandardErrorPath": paths.out_log}
    return plistlib.dumps(d, sort_keys=False)


def _sd_quote(a):
    return '"' + a.replace("\\", "\\\\").replace('"', '\\"') + '"' if re.search(r'[\s"\\]', a) else a


def systemd_unit(args):
    return ("[Unit]\n"
            "Description=Agent remote bridge (Claude Code hooks <-> touch display)\n"
            "After=network-online.target\n"
            "Wants=network-online.target\n\n"
            "[Service]\n"
            f"ExecStart={' '.join(_sd_quote(a) for a in args)}\n"
            "Restart=always\n"
            "RestartSec=10\n\n"
            "[Install]\n"
            "WantedBy=default.target\n")


def service_content(python, paths, verbose=False):
    args = service_args(python, paths, verbose)
    if paths.platform == "darwin":
        return launchd_plist(args, paths)
    return systemd_unit(args).encode()


class Runner:
    """runs service commands; dry: prints them only"""

    def __init__(self, dry=False, out=print):
        self.dry, self.out, self.log = dry, out, []

    def __call__(self, cmd, quiet=False):
        self.log.append(cmd)
        if self.dry:
            self.out("  would run: " + " ".join(shlex.quote(c) for c in cmd))
            return 0, ""
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired) as e:
            return 127, str(e)
        if p.returncode != 0 and not quiet:
            self.out(f"  {' '.join(cmd)}: exit {p.returncode} {(p.stderr or p.stdout).strip()[:300]}")
        return p.returncode, p.stdout


def _domain():
    return f"gui/{os.getuid()}"


def service_state(paths, run):
    """-> "running (pid N)" / "loaded, not running" / "not loaded" / "active" ... """
    if paths.platform == "darwin":
        rc, outp = run(["launchctl", "print", f"{_domain()}/{LABEL}"], quiet=True)
        if rc != 0:
            return "not loaded"
        st = re.search(r"^\s*state = (\S+)", outp, re.M)
        pid = re.search(r"^\s*pid = (\d+)", outp, re.M)
        return (st.group(1) if st else "loaded") + (f" (pid {pid.group(1)})" if pid else "")
    rc, outp = run(["systemctl", "--user", "is-active", UNIT], quiet=True)
    return (outp or "").strip() or ("active" if rc == 0 else "inactive")


def install_service(python, paths, run, dry=False, verbose=False, out=print):
    data = service_content(python, paths, verbose)
    old = None
    if os.path.exists(paths.service_file):
        with open(paths.service_file, "rb") as f:
            old = f.read()
    verb = "would write" if dry else "wrote"
    if old == data:
        out(f"  service file {paths.service_file}: unchanged")
    elif not dry:
        os.makedirs(paths.service_dir, exist_ok=True)
        if paths.platform == "linux":
            os.makedirs(os.path.dirname(paths.log_file), exist_ok=True)
        tmp = paths.service_file + f".tmp-{os.getpid()}"
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, paths.service_file)
        out(f"  {verb} {paths.service_file}" + (" (replaced the previous one)" if old is not None else ""))
    else:
        out(f"  {verb} {paths.service_file}:")
        out("    " + data.decode().replace("\n", "\n    "))
    out(f"  bridge log: {paths.log_file} (rotated at 1 MB, 3 old files kept)")
    if not paths.load_service:
        out("  not loaded: the service file is not in the system's place (--root / --service-dir)")
        return "written"
    if paths.platform == "darwin":
        if service_state(paths, run) != "not loaded":
            run(["launchctl", "bootout", f"{_domain()}/{LABEL}"])
            if not dry:
                time.sleep(1.0)
        for i in range(5):                # bootstrap right after bootout can fail while the old one stops
            rc, _ = run(["launchctl", "bootstrap", _domain(), paths.service_file], quiet=i < 4)
            if rc == 0:
                break
            time.sleep(1.0)
        else:
            return "failed"
    else:
        for cmd in (["daemon-reload"], ["enable", UNIT], ["restart", UNIT]):
            if run(["systemctl", "--user"] + cmd)[0] != 0:
                return "failed"
    out("  service " + ("would be started" if dry else "started: " + service_state(paths, run)))
    return "started"


def uninstall_service(paths, run, dry=False, out=print):
    if paths.load_service:
        if paths.platform == "darwin":
            if service_state(paths, run) != "not loaded":
                run(["launchctl", "bootout", f"{_domain()}/{LABEL}"])
        else:
            run(["systemctl", "--user", "disable", "--now", UNIT], quiet=True)
    if os.path.exists(paths.service_file):
        if not dry:
            os.unlink(paths.service_file)
        out(f"  {'would remove' if dry else 'removed'} {paths.service_file}")
    else:
        out(f"  no service file at {paths.service_file}")
    if paths.load_service and paths.platform == "linux":
        run(["systemctl", "--user", "daemon-reload"], quiet=True)


# ----------------------------------------------------------------------------- hooks
OUR_URL_RE = re.compile(r"^http://(127\.0\.0\.1|localhost)(:\d+)?/hook/?$")
OUR_CMD_RE = re.compile(r"ar\.py['\"]?(\s+--url\s+\S+)?\s+wait-inquiry\b")

# event, matcher, [(kind, timeout)] -- timeouts longer than the bridge's waits (see bridge/README.md)
HOOK_LAYOUT = [
    ("PermissionRequest", None, [("http", 150)]),
    ("PreToolUse", "AskUserQuestion", [("http", 600)]),
    ("Notification", None, [("http", 5)]),
    ("Stop", None, [("http", 150), ("command", 86400)]),
    ("SessionStart", None, [("http", 5), ("command", 86400)]),
    ("UserPromptSubmit", None, [("http", 5)]),
    ("SessionEnd", None, [("http", 2)]),
]


def is_ours(h):
    if not isinstance(h, dict):
        return False
    if h.get("type") == "http":
        return bool(OUR_URL_RE.match(str(h.get("url", ""))))
    if h.get("type") == "command":
        return bool(OUR_CMD_RE.search(str(h.get("command", ""))))
    return False


def hooks_block(python, ar_path, hook_port=DEFAULT_HOOK_PORT):
    """the "hooks" object for Claude Code settings"""
    url = f"http://127.0.0.1:{hook_port}/hook"
    q = shlex.quote
    opt = "" if int(hook_port) == DEFAULT_HOOK_PORT else f" --url http://127.0.0.1:{hook_port}"
    cmd = f"{q(python)} {q(ar_path)}{opt} wait-inquiry"
    out = {}
    for ev, matcher, entries in HOOK_LAYOUT:
        hs = []
        for kind, t in entries:
            if kind == "http":
                hs.append({"type": "http", "url": url, "timeout": t})
            else:
                hs.append({"type": "command", "command": cmd, "asyncRewake": True, "timeout": t})
        g = {"matcher": matcher} if matcher else {}
        g["hooks"] = hs
        out[ev] = [g]
    return out


def _desc(h):
    return h.get("url") if h.get("type") == "http" else h.get("command")


def merge_hooks(settings, block):
    """-> (new settings, summary lines). Existing keys and foreign hooks stay as they are; our entries
    (recognised by the bridge URL / `ar.py wait-inquiry`) are updated in place, missing ones appended,
    stale ones (an event we no longer use) removed."""
    if not isinstance(settings, dict):
        raise InstallError("the settings file is not a JSON object")
    s = copy.deepcopy(settings)
    hooks = s.get("hooks", {})
    if not isinstance(hooks, dict):
        raise InstallError('"hooks" in the settings file is not an object')
    summary, used = [], set()
    for ev, groups in block.items():
        lst = hooks.get(ev, [])
        if not isinstance(lst, list):
            raise InstallError(f'"hooks.{ev}" in the settings file is not a list')
        for g in groups:
            m = g.get("matcher")
            label = ev + (f" [{m}]" if m else "")
            target = next((eg for eg in lst if isinstance(eg, dict) and id(eg) not in used and eg.get("matcher") == m
                           and isinstance(eg.get("hooks"), list) and any(is_ours(h) for h in eg["hooks"])), None)
            if target is None:
                ng = copy.deepcopy(g)
                lst.append(ng)
                used.add(id(ng))
                summary += [f"+ {label}: {_desc(h)}" for h in ng["hooks"]]
                continue
            old = target["hooks"]
            i0 = next(i for i, h in enumerate(old) if is_ours(h))
            new = old[:i0] + copy.deepcopy(g["hooks"]) + [h for h in old[i0:] if not is_ours(h)]
            if new != old:
                summary.append(f"~ {label}: updated our entries ({', '.join(_desc(h) for h in g['hooks'])})")
            else:
                summary.append(f"= {label}: unchanged")
            target["hooks"] = new
            used.add(id(target))
        hooks[ev] = lst
    for ev in list(hooks):
        lst = hooks[ev]
        if not isinstance(lst, list):
            continue
        for eg in list(lst):
            if id(eg) in used or not isinstance(eg, dict) or not isinstance(eg.get("hooks"), list):
                continue
            keep = [h for h in eg["hooks"] if not is_ours(h)]
            if len(keep) != len(eg["hooks"]):
                summary += [f"- {ev}: removed stale {_desc(h)}" for h in eg["hooks"] if is_ours(h)]
                if keep:
                    eg["hooks"] = keep
                else:
                    lst.remove(eg)
                    if not lst:
                        del hooks[ev]
    s["hooks"] = hooks
    return s, summary


def remove_hooks(settings):
    """-> (new settings, summary): only our entries go; groups / events / "hooks" emptied by that go too"""
    if not isinstance(settings, dict):
        raise InstallError("the settings file is not a JSON object")
    s = copy.deepcopy(settings)
    hooks = s.get("hooks")
    summary = []
    if not isinstance(hooks, dict):
        return s, summary
    for ev in list(hooks):
        lst = hooks[ev]
        if not isinstance(lst, list):
            continue
        for eg in list(lst):
            if not isinstance(eg, dict) or not isinstance(eg.get("hooks"), list):
                continue
            ours = [h for h in eg["hooks"] if is_ours(h)]
            if not ours:
                continue
            summary += [f"- {ev}: {_desc(h)}" for h in ours]
            keep = [h for h in eg["hooks"] if not is_ours(h)]
            if keep:
                eg["hooks"] = keep
            else:
                lst.remove(eg)
                if not lst:
                    del hooks[ev]
    if not hooks and summary:
        del s["hooks"]
    return s, summary


def count_ours(settings):
    n, cmds = 0, set()
    hooks = settings.get("hooks") if isinstance(settings, dict) else None
    for lst in (hooks or {}).values() if isinstance(hooks, dict) else []:
        for eg in lst if isinstance(lst, list) else []:
            for h in (eg.get("hooks") or []) if isinstance(eg, dict) else []:
                if is_ours(h):
                    n += 1
                    if h.get("type") == "command":
                        cmds.add(h.get("command"))
    return n, sorted(cmds)


def load_settings(path):
    """-> (dict, existed). Refuses a file that does not parse."""
    if not os.path.exists(path):
        return {}, False
    with open(path) as f:
        text = f.read()
    if not text.strip():
        return {}, True
    try:
        obj = json.loads(text)
    except ValueError as e:
        raise InstallError(f"{path} is not valid JSON ({e}); not touched")
    if not isinstance(obj, dict):
        raise InstallError(f"{path} is not a JSON object; not touched")
    return obj, True


def _dump(obj):
    return json.dumps(obj, indent=2, ensure_ascii=False) + "\n"


def update_settings_file(path, fn, dry=False, out=print):
    """apply fn(settings) -> (new, summary) to a settings file: backup first, atomic write, diff on stdout.
    -> "changed" / "unchanged" / "dry" """
    obj, existed = load_settings(path)
    new, summary = fn(obj)
    for line in summary:
        out("  " + line)
    if new == obj:
        out(f"  {path}: nothing to change")
        return "unchanged"
    diff = list(difflib.unified_diff(_dump(obj).splitlines() if existed else [], _dump(new).splitlines(),
                                     path + " (before)", path + " (after)", n=1, lineterm=""))
    for line in diff[:200]:
        out("    " + line)
    if len(diff) > 200:
        out(f"    ... ({len(diff) - 200} more diff lines)")
    if dry:
        out(f"  {path}: not written (dry run)")
        return "dry"
    os.makedirs(os.path.dirname(path), exist_ok=True)
    mode = 0o644
    if existed:
        mode = os.stat(path).st_mode & 0o777
        bak = f"{path}.bak-{time.strftime('%Y%m%d-%H%M%S')}"
        n = 1
        while os.path.exists(bak):
            bak = f"{path}.bak-{time.strftime('%Y%m%d-%H%M%S')}-{n}"
            n += 1
        shutil.copy2(path, bak)
        out(f"  backup: {bak}")
    tmp = f"{path}.tmp-{os.getpid()}"
    with open(tmp, "w") as f:
        f.write(_dump(new))
    os.chmod(tmp, mode)
    os.replace(tmp, path)
    out(f"  {path}: written")
    return "changed"


# ----------------------------------------------------------------------------- commands
def _ask_fn(a):
    if getattr(a, "yes", False) or not sys.stdin.isatty():
        return None
    return input


def bridge_health(cfg, timeout=2.0):
    return http_json(f"http://127.0.0.1:{cfg.get('hook_port', DEFAULT_HOOK_PORT)}/health", timeout=timeout)


def self_test(cfg, out, ask, force):
    url = f"http://127.0.0.1:{cfg.get('hook_port', DEFAULT_HOOK_PORT)}"
    st, j = 0, {}
    for _ in range(10):
        st, j = bridge_health(cfg)
        if st == 200:
            break
        time.sleep(0.5)
    if st != 200:
        out(f"  the bridge does not answer at {url}/health yet; check the log, then try the commands below")
        return None
    out(f"  bridge answers at {url} (display {'reachable' if j.get('device_ok') else 'not reached yet'})")
    if not force:
        if ask is None or not ask("  Show a test card on the display now? [y/N] ").strip().lower().startswith("y"):
            return None
    st, j = http_json(url + "/say", {"title": "Agent remote is set up",
                                     "body": f"This card came from the bridge on {socket.gethostname()}. "
                                             "Dismiss it; it stays in the Inbox.", "source": "install"}, timeout=10)
    out("  test card shown on the display" if j.get("ok") else f"  test card not shown: {j.get('error')}")
    return bool(j.get("ok"))


def what_next(paths, py, hooks_mode):
    q = shlex.quote
    lines = ["", "What next:"]
    if hooks_mode == "print":
        lines.append("- Put the hooks block above into ~/.claude/settings.json (or run install again with --hooks user).")
    lines += [
        "- Start a new Claude Code session, or let a running one finish a turn: the hooks load from the settings.",
        f"- Without a session: {q(py)} {q(SIMULATE_PY)} permission   (tap Allow on the display)",
        f"- A card from a script: {q(py)} {q(AR_PY)} say --title Hello --body 'from the shell'",
        f"- Check everything: {q(py)} {q(BRIDGE_PY)} status      log: {paths.log_file}",
    ]
    return lines


def cmd_install(a, paths, out=print):
    dry = a.dry_run
    ask = _ask_fn(a)
    py = a.python or default_python()
    out("1. Config")
    cfg, created, _ = ensure_config(paths.config, a.device, a.hook_port, a.callback_port, ask, dry, out)
    dev = cfg["device_url"]
    out("2. Display")
    chk = check_device(dev, out)
    res = {"config": "created" if created else "kept", "device": chk}
    out("3. Pairing")
    if a.no_pair:
        out("  skipped (--no-pair)")
    elif chk["app"]:
        res["pair"] = pair(dev, cfg["token"], a.name or socket.gethostname().split(".")[0], chk["info"], out,
                           timeout=a.pair_timeout, dry=dry)
    else:
        out("  skipped: the app does not answer")
    out("4. Callback path (display -> this computer)")
    if res.get("pair") == "paired":
        try:
            lan = callback_address(cfg)
            res["probe"] = probe_callback(dev, cfg["token"], lan, int(cfg.get("callback_port", 8766)), out, dry)
        except OSError as e:
            out(f"  no route to the display from here ({e}); skipped")
    else:
        out("  skipped (needs a paired display)")
    out("5. Background service")
    run = Runner(dry, out)
    if a.no_service:
        out("  skipped (--no-service); run the bridge by hand: "
            + " ".join(shlex.quote(x) for x in [py, BRIDGE_PY, "--config", paths.config]))
    else:
        res["service"] = install_service(py, paths, run, dry, a.verbose_log, out)
    out("6. Claude Code hooks")
    block = hooks_block(py, AR_PY, int(cfg.get("hook_port", DEFAULT_HOOK_PORT)))
    if a.hooks == "print":
        out("  add this to ~/.claude/settings.json (or a project's .claude/settings.local.json), merged with "
            "existing hooks:")
        out("    " + json.dumps({"hooks": block}, indent=2).replace("\n", "\n    "))
    else:
        path = paths.hooks_file(a.hooks)
        out(f"  merging into {path}")
        res["hooks"] = update_settings_file(path, lambda s: merge_hooks(s, block), dry, out)
    out("7. Self-test")
    if dry or a.no_service and not a.self_test:
        out("  skipped" + (" (dry run)" if dry else " (no service started)"))
    else:
        res["self_test"] = self_test(cfg, out, ask, a.self_test)
    for line in what_next(paths, py, a.hooks):
        out(line)
    return res


def cmd_uninstall(a, paths, out=print):
    run = Runner(a.dry_run, out)
    if a.hooks_only and a.hooks not in ("user", "project"):
        raise InstallError("--hooks-only needs --hooks user|project")
    if not a.hooks_only:
        out("Service")
        uninstall_service(paths, run, a.dry_run, out)
    if a.hooks in ("user", "project"):
        path = paths.hooks_file(a.hooks)
        out(f"Hooks in {path}")
        if os.path.exists(path):
            update_settings_file(path, remove_hooks, a.dry_run, out)
        else:
            out("  no such file")
    if a.hooks_only:
        return 0
    if a.purge:
        out("Config and logs (--purge)")
        logs = [paths.log_file] + [f"{paths.log_file}.{i}" for i in range(1, B.LOG_BACKUPS + 1)]
        for p in [paths.config] + logs + ([paths.out_log] if paths.out_log else []):
            if os.path.exists(p):
                if not a.dry_run:
                    os.unlink(p)
                out(f"  {'would remove' if a.dry_run else 'removed'} {p}")
        d = os.path.dirname(paths.config)
        if not a.dry_run and os.path.isdir(d) and not os.listdir(d):
            os.rmdir(d)
    else:
        out(f"Config kept: {paths.config} (--purge removes it)")
    return 0


def cmd_status(a, paths, out=print):
    run = Runner(False, out)
    cfg = None
    out("Config")
    if os.path.exists(paths.config):
        try:
            with open(paths.config) as f:
                user = json.load(f)
            cfg = dict(B.DEFAULTS, **user)
            mode = os.stat(paths.config).st_mode & 0o777
            out(f"  {paths.config} (mode {mode:o}{', should be 600' if mode != 0o600 else ''})")
            out(f"  device_url: {cfg.get('device_url') or '(not set)'}; token: "
                f"{'set' if len(cfg.get('token') or '') >= 16 else 'MISSING'}; ports: hook {cfg['hook_port']}, "
                f"callback {cfg['callback_port']}")
        except (ValueError, OSError) as e:
            out(f"  {paths.config}: unreadable ({e})")
    else:
        out(f"  {paths.config}: missing (run install)")
    out("Service")
    out(f"  {paths.service_file}: {'present' if os.path.exists(paths.service_file) else 'missing'}")
    if paths.load_service:
        out(f"  state: {service_state(paths, run)}")
    out(f"  log: {paths.log_file}" + ("" if os.path.exists(paths.log_file) else " (not there yet)"))
    out("Bridge")
    if cfg:
        st, j = bridge_health(cfg)
        if st == 200:
            out(f"  answers on 127.0.0.1:{cfg['hook_port']}: display reached: {j.get('device_ok')}, sessions "
                f"{len(j.get('sessions') or [])}, inquiry hooks {len(j.get('armed') or {})}, waiting {j.get('waiting')}")
        else:
            out(f"  not answering on 127.0.0.1:{cfg['hook_port']} ({j.get('error') or st})")
    out("Display")
    if cfg and cfg.get("device_url"):
        st, j = http_json(cfg["device_url"].rstrip("/") + "/ar")
        if st == 200 and j.get("app") == "agent_remote":
            out(f"  {cfg['device_url']}: agent_remote {j.get('version', '(old version)')}, token set: "
                f"{'yes' if j.get('token_set') else 'no'}")
        elif st:
            out(f"  {cfg['device_url']}: answers, but no agent_remote app (HTTP {st})")
        else:
            out(f"  {cfg['device_url']}: not reachable ({j.get('error')})")
    out("Hooks")
    files = [paths.user_settings, paths.project_settings, os.path.join(paths.cwd, ".claude", "settings.json")]
    if paths.settings:
        files.insert(0, paths.settings)
    with_ours = []
    for p in dict.fromkeys(files):
        if not os.path.exists(p):
            continue
        try:
            obj, _ = load_settings(p)
        except InstallError as e:
            out(f"  {e}")
            continue
        n, cmds = count_ours(obj)
        stale = [c for c in cmds if AR_PY not in c]
        out(f"  {p}: {n} agent remote entries" + (f" (ar.py elsewhere: {stale})" if stale else ""))
        if n:
            with_ours.append(p)
    if len(with_ours) > 1:
        out("  WARNING: the hooks are in more than one file; sessions that load both send every event twice")
    return 0


def build_parser():
    ap = argparse.ArgumentParser(prog="agent_remote_bridge.py", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--root", help="stands in for the home directory (tests, previews)")
    common.add_argument("--config", help="config file (default ~/.config/agent-remote/config.json)")
    common.add_argument("--settings", help="Claude Code settings file for --hooks user|project")
    common.add_argument("--service-dir", help="where the launchd plist / systemd unit goes (not loaded if set)")
    common.add_argument("--log-file", help="the service's log file")
    common.add_argument("--platform", choices=("darwin", "linux"), help="service type (default: this system)")
    common.add_argument("--dry-run", action="store_true", help="write, start and send nothing")
    p = sub.add_parser("install", parents=[common], help="set everything up")
    p.add_argument("--device", help="the display: IP, host name or http URL (asked when missing)")
    p.add_argument("--hooks", choices=("user", "project", "print"), default="print",
                   help="merge the hooks into ~/.claude/settings.json (user), ./.claude/settings.local.json "
                        "(project), or print them (default)")
    p.add_argument("--no-service", action="store_true", help="do not install the background service")
    p.add_argument("--no-pair", action="store_true", help="do not pair the display")
    p.add_argument("--name", help="this computer's name on the pairing screen (default: host name)")
    p.add_argument("--pair-timeout", type=float, default=PAIR_TIMEOUT_S)
    p.add_argument("--hook-port", type=int, help="store this hook_port in the config")
    p.add_argument("--callback-port", type=int, help="store this callback_port in the config")
    p.add_argument("--python", help="Python for the service and the hooks (default: this one)")
    p.add_argument("--verbose-log", action="store_true", help="the service logs every hook (-v)")
    p.add_argument("--self-test", action="store_true", help="show a test card at the end without asking")
    p.add_argument("-y", "--yes", action="store_true", help="never ask (fail when something is missing)")
    p = sub.add_parser("uninstall", parents=[common], help="stop and remove the service")
    p.add_argument("--hooks", choices=("user", "project"), help="also remove our hook entries from that file")
    p.add_argument("--purge", action="store_true", help="also remove the config file and the logs")
    p.add_argument("--hooks-only", action="store_true", help="only remove the hook entries (service and config stay)")
    sub.add_parser("status", parents=[common], help="show what is set up")
    return ap


def main(argv=None, out=print):
    a = build_parser().parse_args(argv)
    paths = Paths(root=a.root, platform=a.platform, config=a.config, settings=a.settings,
                  service_dir=a.service_dir, log_file=a.log_file)
    try:
        if a.cmd == "install":
            res = cmd_install(a, paths, out)
            bad = not res["device"]["reachable"] or res.get("service") == "failed" or \
                res.get("pair") in ("refused", "timeout", "failed")
            return 1 if bad else 0
        if a.cmd == "uninstall":
            return cmd_uninstall(a, paths, out)
        return cmd_status(a, paths, out)
    except InstallError as e:
        out(f"error: {e}")
        return 2
    except KeyboardInterrupt:
        out("interrupted")
        return 130


if __name__ == "__main__":
    sys.exit(main())
