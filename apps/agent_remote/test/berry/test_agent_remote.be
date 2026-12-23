# Host test of the agent_remote app: agent_remote.be (HTTP ops, token, queue, ttl, answers, callback, commands)
# and agent_remote_ui.be (screens, buttons, dimming) with mocks of tasmota (time advances only in run()),
# webserver, webclient and lv (test/berry/mock). The config file is redirected by run_berry_test.sh.
import global
import json
import string
import sys
sys.path().push(global._TEST + "/mock")
global._fails = 0
global._n = 0
def check(c, m)
  global._n = global._n + 1
  if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end
end
global._logs = []
global.log = def (s, l) global._logs.push(str(s)) if global.contains("_verbose") print("LOG " + s) end end

class tasmota_cls
  var ms, utc, timers, cmds, resp, drivers, wd, dimmer, dimmer0
  def init() self.ms = 100000 self.utc = 1797530000 self.timers = {} self.cmds = {} self.drivers = [] self.wd = "" self.dimmer = [] self.dimmer0 = 10 end
  def millis() return self.ms end
  def rtc() return {"utc": self.utc, "local": int(self.utc) + 3600} end
  def strftime(f, t) return format("%02i:%02i", (t / 3600) % 24, (t / 60) % 60) end
  def memory() return {"heap_free": 100, "psram_free": 5000} end
  var power
  def get_power() return self.power != nil ? self.power : [false, true] end
  def set_timer(ms, f, id) self.timers[id != nil ? id : "t" + str(size(self.timers)) + str(self.ms)] = [self.ms + ms, f] end
  def remove_timer(id) if self.timers.contains(id) self.timers.remove(id) end end
  def add_cmd(n, f) self.cmds[n] = f end
  def add_driver(d) if self.drivers.find(d) == nil self.drivers.push(d) end end
  def remove_driver(d) var i = self.drivers.find(d) if i != nil self.drivers.remove(i) end end
  def resp_cmnd(r) self.resp = r end
  def cmd(n, mute)
    var a = string.split(n, " ", 1)
    if a[0] == "DisplayDimmer"
      if size(a) < 2 return {"DisplayDimmer": size(self.dimmer) > 0 ? self.dimmer[-1] : self.dimmer0} end
      self.dimmer.push(int(a[1])) self.dimmer0 = int(a[1]) return {"DisplayDimmer": int(a[1])}
    end
    self.resp = nil
    var p = size(a) > 1 ? a[1] : ""
    self.cmds[a[0]](a[0], 1, p, nil)
    return json.load(self.resp)
  end
  # advance the clocks; run due timers, and every_second() of the drivers once per second
  def run(s)
    var end_ms = self.ms + int(s * 1000)
    while true
      var best = nil
      for k : self.timers.keys() if self.timers[k][0] <= end_ms && (best == nil || self.timers[k][0] < self.timers[best][0]) best = k end end
      var nsec = (self.ms / 1000 + 1) * 1000
      if nsec <= end_ms && (best == nil || nsec < self.timers[best][0])
        self.utc += (nsec - self.ms) / 1000.0
        self.ms = nsec
        global.lv._disp.inactive += 1000
        for d : self.drivers.copy() d.every_second() end
        continue
      end
      if best == nil break end
      var e = self.timers[best]
      self.timers.remove(best)
      self.utc += (e[0] - self.ms) / 1000.0
      self.ms = e[0]
      e[1]()
    end
    self.utc += (end_ms - self.ms) / 1000.0
    self.ms = end_ms
  end
end
global.tasmota = tasmota_cls()
import lv
global.lv = lv
import webclient
import webserver
var T = global.tasmota
var WC = global.webclient_mock

# ---------------------------------------------------------------- load like autoexec.be
compile(global._SRC + "/agent_remote.be", "file")()
var A = global.agent_remote
var UI = compile(global._SRC + "/agent_remote_ui.be", "file")()
UI(A)
var U = A.ui
check(A.api == 2 && U != nil && T.drivers.find(A) != nil, "app loads, global.agent_remote api 2, UI attached, driver added")
check(T.dimmer == [100], "display found at DisplayDimmer 10 at start: set to 100")
A.web_add_handler()
check(webserver.handlers.contains("2/ar") && webserver.handlers.contains("1/ar"), "routes POST /ar and GET /ar registered")

def post(o)
  webserver.args = {"plain": type(o) == "string" ? o : json.dump(o)}
  webserver.handlers["2/ar"]()
  var r = json.load(webserver.take())
  return [webserver.code, r]
end
def cmd(c) return T.cmd(c) end

# ---------------------------------------------------------------- token
var r = post({"op": "state", "token": "x"})
check(r[0] == 403 && string.find(r[1]["err"], "no token") >= 0, "no token configured: every POST refused (403)")
check(cmd("ArToken")["ArToken"] == "not set", "ArToken without value: 'not set'")
check(string.find(cmd("ArToken short")["ArToken"], "refused") == 0, "ArToken shorter than 16 chars refused")
var TOK = "0123456789abcdef0123456789abcdef"
check(cmd("ArToken " + TOK)["ArToken"] == "saved", "ArToken saved")
var f = open(global._OUT + "/agent_remote.json") var cj = json.load(f.read()) f.close()
check(cj["token"] == TOK, "token in the config file")
check(cmd("ArToken")["ArToken"] == "set", "ArToken without value: 'set', not the value")
check(string.find(json.dump(cmd("ArStatus")), TOK) < 0, "ArStatus never contains the token")
r = post({"op": "state", "token": "wrong-token-wrong-token"})
check(r[0] == 403 && r[1]["err"] == "bad token", "wrong token: 403")
r = post({"op": "state"})
check(r[0] == 403, "missing token: 403")
r = post("{not json")
check(r[0] == 400 && r[1]["err"] == "bad json", "malformed JSON: 400, no crash")
r = post("[1,2]")
check(r[0] == 400, "JSON that is not an object: 400")
webserver.args = {}
webserver.handlers["2/ar"]()
check(webserver.code == 400 && string.find(webserver.take(), "Content-Type") >= 0, "POST without a JSON body (form post): 400 with a hint")
r = post({"op": "fly", "token": TOK})
check(r[0] == 400 && r[1]["err"] == "unknown op", "unknown op: 400")
webserver.handlers["1/ar"]()
var g = json.load(webserver.take())
check(g["app"] == "agent_remote" && g["token_set"] == true && !g.contains("queue") && !g.contains("answers"), "GET /ar: public, no requests or answers")

# ---------------------------------------------------------------- idle screen
var rb = U.readback()
check(rb["screen"] == "idle" && rb["title"] == "Agent remote" && rb["sessions"] == [], "idle screen at start, no sessions")
check(string.find(rb["bridge"], "not seen") >= 0, "bridge not seen before the first request: " + rb["bridge"])
r = post({"op": "sessions", "token": TOK, "list": [{"id": "s1", "name": "ttn-node", "state": "working"},
          {"id": "s2", "name": "tasmota-extras", "state": "waiting"}, {"id": "s3", "name": "x", "state": "bogus"}, 5]})
rb = U.readback()
check(r[0] == 200 && rb["sessions"] == ["ttn-node: working", "tasmota-extras: needs approval", "x: ?"], "sessions op: rows on the idle screen, bad state shown as ?, junk entry skipped")
check(rb["bridge"] == "Bridge connected", "bridge shown as connected after an authenticated request")
var many = [] for i : 1 .. 9 many.push({"id": str(i), "name": "n" + str(i), "state": "done"}) end
post({"op": "sessions", "token": TOK, "list": many})
check(size(U.readback()["sessions"]) == 6, "at most 6 sessions shown")
r = post({"op": "sessions", "token": TOK, "list": "x"})
check(r[0] == 409, "sessions with a non-list: refused")

# ---------------------------------------------------------------- show
var CB = "http://192.0.2.71:8766/answer"     # documentation address (RFC 5737)
def preq(id, n_opt, extra)
  var ol = []
  var styles = ["allow", "deny", "neutral", "primary", "weird", "allow", "deny"]
  for i : 0 .. n_opt - 1 ol.push({"id": "o" + str(i), "label": "Option " + str(i), "style": styles[i]}) end
  var p = {"op": "show", "token": TOK, "id": id, "source": "ttn-node", "kind": "permission", "title": "Bash",
           "body": "$ ls -la", "options": ol, "ttl": 120, "cb": CB}
  if extra != nil for k : extra.keys() p[k] = extra[k] end end
  return post(p)
end
r = preq("r1", 3)
rb = U.readback()
check(r[0] == 200 && r[1]["queue"] == ["r1"] && r[1]["showing"] == "r1", "show: queued, state returned")
check(rb["screen"] == "request" && rb["kind"] == "PERMISSION" && rb["source"] == "ttn-node" && rb["title"] == "Bash", "request screen: header kind, source, title")
check(rb["buttons"] == ["Option 0", "Option 1", "Option 2"] && rb["counter"] == "120 s", "3 buttons, counter shows the seconds left")
var b0 = U.btns[0]
check(b0.w == 464 && U.btns[2].visible() && !U.btns[3].visible(), "3 options: one column, full width; buttons 4-6 hidden")
check(U.body.h > 100, "body area gets the space above the buttons (h " + str(U.body.h) + ")")
r = preq("r2", 6, {"kind": "question", "title": "Which framework?"})
rb = U.readback()
check(rb["kind"] == "PERMISSION" && rb["counter"] == "1 of 2   120 s", "second request queued behind the first (oldest first), counter 1 of 2")
r = preq("r3", 7)
check(r[0] == 409 && r[1]["err"] == "more than 6 options", "7 options refused")
r = preq("r3", 2, {"cb": "ftp://x"})
check(r[0] == 409 && r[1]["err"] == "bad cb", "callback must be http://")
r = preq("r3", 2, {"options": "x"})
check(r[0] == 409, "options not a list: refused")
r = preq("r3", 2, {"options": [5]})
check(r[0] == 409, "option not an object: refused")
r = post({"op": "show", "token": TOK})
check(r[0] == 409 && r[1]["err"] == "bad id", "show without id refused")
var big = "" for i : 1 .. 200 big += "0123456789" end
big = "ä" + big
r = preq("r1", 3, {"body": big, "title": "changed"})
check(r[1]["queue"] == ["r1", "r2"] && size(A.queue[0]["body"]) == 1503 && string.find(A.queue[0]["body"], "...") == 1500, "same id again replaces in place; body capped at 1500 bytes + ...")
var t = A.trim("aé", 2)
check(t == "a...", "trim does not split a UTF-8 sequence")
check(U.readback()["title"] == "changed", "replaced request redrawn")

# ---------------------------------------------------------------- tap
check(string.find(cmd("ArTap 1")["ArTap"], "refused") == 0, "ArTap refused while test mode is off")
check(cmd("ArTestMode 1")["ArTestMode"] == "ON", "ArTestMode 1")
U.armed_at = T.millis()
check(string.find(cmd("ArTap 1")["ArTap"], "not armed") == 0, "tap right after a request appears is ignored (arm delay)")
U.clicked(0)
check(A.stats["answered"] == 0, "a finger tap inside the arm delay does nothing")
T.run(1)
check(string.find(cmd("ArTap 4")["ArTap"], "no such") == 0, "ArTap on a hidden button refused")
WC.posts = []
check(cmd("ArTap 1")["ArTap"] == "done", "ArTap 1 after the arm delay: done")
rb = U.readback()
check(!rb.contains("toast") && rb["kind"] == "QUESTION" && size(rb["buttons"]) == 6, "next request shown (6 buttons), no toast over its buttons")
check(U.btns[5].w == 228 && U.btns[5].visible(), "6 options: two columns")
check(size(WC.posts) == 0, "callback not sent inside the click event")
T.run(0.1)
check(size(WC.posts) == 1, "callback sent from a timer right after the tap")
var p0 = WC.posts[0]
var pb = json.load(p0["body"])
check(p0["url"] == CB && p0["headers"]["X-Ar-Token"] == TOK && pb["id"] == "r1" && pb["option"] == "o0", "callback: POST to cb, X-Ar-Token header, {id, option}")
check(size(A.answers) == 0 && A.stats["cb_ok"] == 1, "callback 200: answer delivered and dropped")
# failing callback: 3 attempts, then kept for the bridge's poll
WC.posts = []
WC.code = -1
T.run(1)
U.clicked(1)
T.run(5)
check(size(WC.posts) == 3 && A.stats["cb_fail"] == 3, "callback failing: 3 attempts (0, 1 s, 3 s), then no more")
r = post({"op": "state", "token": TOK})
check(size(r[1]["answers"]) == 1 && r[1]["answers"][0]["id"] == "r2" && r[1]["answers"][0]["option"] == "o1", "unsent answer in the state for the bridge's poll")
r = post({"op": "ack", "token": TOK, "ids": ["r2"]})
check(r[1]["acked"] == 1 && size(A.answers) == 0, "ack drops the answer")
WC.code = 200
rb = U.readback()
check(rb["screen"] == "idle", "queue empty: back to the idle screen")

# ---------------------------------------------------------------- cancel, ttl, clear, queue limit
preq("c1", 2)
preq("c2", 2)
r = post({"op": "cancel", "token": TOK, "id": "c1"})
check(r[1]["found"] == true && A.current()["id"] == "c2" && U.readback()["counter"] == "120 s", "cancel the shown request: next one shown")
r = post({"op": "cancel", "token": TOK, "id": "nope"})
check(r[0] == 200 && r[1]["found"] == false, "cancel of an unknown id: found false")
preq("c3", 2, {"ttl": 100})
T.run(30)
check(A.current()["id"] == "c2" && size(A.queue) == 2, "time passes: counter runs")
check(U.readback()["counter"] == "1 of 2   90 s", "counter after 30 s: " + U.readback()["counter"])
T.run(91)
check(size(A.queue) == 0 && A.stats["expired"] == 2 && U.readback()["screen"] == "idle", "ttl: both requests time out and disappear")
for i : 1 .. 8 preq("q" + str(i), 1) end
r = preq("q9", 1)
check(r[0] == 409 && r[1]["err"] == "queue full", "9th request refused: queue full (8)")
post({"op": "clear", "token": TOK})
check(size(A.queue) == 0 && U.readback()["screen"] == "idle", "clear: everything dropped")
preq("t1", 2)
T.run(1)
cmd("ArTap 1")
check(U.readback()["toast"] == "Sent: Option 0", "last request answered: toast 'Sent: Option 0' on the idle screen")

# ---------------------------------------------------------------- notice without options, ArTest
preq("n1", 0, {"kind": "notice", "ttl": 20})
rb = U.readback()
check(rb["kind"] == "NOTICE" && rb["buttons"] == ["OK"], "notice without options: one OK button")
T.run(1)
check(cmd("ArTap 1")["ArTap"] == "done" && A.answers[-1]["option"] == "ok", "OK answers with option 'ok'")
check(cmd("ArTest")["ArTest"] == "shown" && U.readback()["buttons"] == ["Allow", "Always allow", "Deny"], "ArTest: sample permission request with 3 buttons")
post({"op": "clear", "token": TOK})

# ---------------------------------------------------------------- dimming
T.dimmer = []
lv._disp.inactive = 0
T.run(62)
check(T.dimmer == [10] && U.dimmed, "idle 60 s without touch: DisplayDimmer 10")
preq("d1", 2)
check(T.dimmer == [10, 100] && !U.dimmed, "new request: back to DisplayDimmer 100")
T.run(120)
check(T.dimmer == [10, 100], "no dimming while a request waits")
T.run(65)
check(T.dimmer == [10, 100, 10], "dimmed again after the request timed out and 60 s idle")
lv._disp.inactive = 0
T.run(1)
check(T.dimmer == [10, 100, 10, 100], "touch (activity) wakes the backlight")
T.power = [true, false]
T.dimmer = []
preq("p1", 2)
check(T.dimmer == [100], "display power off (last POWER): a new request switches it on with DisplayDimmer 100")
T.power = nil
post({"op": "clear", "token": TOK})

# ---------------------------------------------------------------- info cards, inbox
lv._disp.inactive = 0
T.run(1)
check(A.inquire("s1", "status") == "bridge not known yet", "inquiry before the bridge sent its URL: refused")
var long = "" for i : 1 .. 500 long += "line " + str(i) + " " end
r = post({"op": "show", "token": TOK, "id": "i1", "kind": "info", "source": "ttn-node", "title": "Night run", "body": long, "ttl": 300})
check(r[0] == 200 && size(A.queue[0]["body"]) == 4003, "info card: body kept up to 4000 bytes (+...)")
rb = U.readback()
check(rb["screen"] == "request" && rb["kind"] == "INFO" && rb["buttons"] == ["Dismiss"] && !rb.contains("cmd"), "info card: INFO header, one Dismiss button, no command box")
check(size(json.dump(r[1])) < 400 && r[1]["unread"] == 0, "state carries unread, not the card text")
var big_post = {"op": "show", "token": TOK, "id": "i2", "kind": "info", "title": "Choices", "body": long + long, "ttl": 5,
                "options": [{"id": "a", "label": "Run again"}, {"id": "b", "label": "Stop here"}]}
r = post(big_post)
check(r[0] == 200 && size(json.dump(big_post)) > 8000, "POST over 8000 bytes (up to 12000) accepted")
T.run(1)
check(cmd("ArTap 1")["ArTap"] == "done" && size(A.inbox) == 1 && A.inbox[0]["read"] == true && A.answers[-1]["option"] == "dismiss", "Dismiss: card into the inbox as read, answer 'dismiss'")
rb = U.readback()
check(rb["buttons"] == ["Run again", "Stop here", "Dismiss"] && rb["title"] == "Choices", "info with 2 choices: choices + Dismiss")
lv._sb = -1
T.run(6)
check(size(A.queue) == 0 && size(A.inbox) == 2 && A.inbox[1]["read"] == false && A.unread() == 1, "info card timed out: into the inbox, unread")
rb = U.readback()
check(rb["screen"] == "idle" && rb["inbox"] == "Inbox (1 new)", "idle: Inbox button shows the unread counter")
var na = size(A.answers)
post({"op": "show", "token": TOK, "id": "q1", "kind": "info", "title": "Quiet", "body": "x", "quiet": true, "ttl": 60})
T.run(1)
cmd("ArTap 1")
check(size(A.answers) == na && A.inbox[-1]["title"] == "Quiet", "quiet card: dismissed into the inbox, no answer kept")
A.inbox.remove(size(A.inbox) - 1)
# a permission request wins over an info card already on the screen
post({"op": "show", "token": TOK, "id": "i3", "kind": "info", "title": "FYI", "body": "x", "ttl": 60})
preq("p9", 2, {"cmd": "ls -la"})
check(A.current()["id"] == "p9" && U.readback()["kind"] == "PERMISSION" && U.readback()["counter"] == "1 of 2   120 s", "permission arriving behind an info card is shown first")
check(U.readback()["cmd"] == "ls -la", "permission: command in the command box")
T.run(1)
cmd("ArTap 2")
check(A.current()["id"] == "i3" && U.readback()["kind"] == "INFO", "after the permission: the info card again")
T.run(1)
cmd("ArTap 1")
var lc = "" for i : 1 .. 60 lc += "cmd" + str(i) + " " end
preq("p10", 2, {"cmd": lc, "body": "List files"})
rb = U.readback()
check(string.find(rb["cmd"], " ... ") > 0 && size(rb["cmd"]) <= 250 && string.find(A.current()["cmd"], "cmd60") > 0, "long command: middle trimmed in the box")
check(string.find(U.l_body.get_text(), "Full text:") > 0 && string.find(U.l_body.get_text(), "cmd60") > 0, "long command: full text in the scrollable body")
check(U.body.y > 100 && U.cmdbox.visible(), "body placed below the command box")
post({"op": "cancel", "token": TOK, "id": "p10"})

# ---------------------------------------------------------------- sessions, inquiry menu
r = post({"op": "sessions", "token": TOK, "cb": CB, "list": [{"id": "s1", "name": "ttn-node", "state": "input"}, {"id": "s2", "name": "demo-project", "state": "working"}],
          "inquiries": [{"id": "decisions", "label": "Decisions for me?"}, {"id": "status", "label": "Status?"}, {"id": "next", "label": "What's next?"},
                        {"id": "summary", "label": "Summarize"}, {"id": "fifth", "label": "Too many"}]})
rb = U.readback()
check(rb["sessions"] == ["ttn-node: waiting for you", "demo-project: working"] && rb["waiting_for_you"] == ["ttn-node"], "idle_prompt state: row highlighted 'waiting for you'")
check(size(A.inquiries) == 4 && A.bridge_cb == CB, "inquiries (max 4) and bridge URL from the sessions op")
check(rb["taps"] == ["ttn-node", "demo-project", "Inbox (1 new)", "Ask..."], "idle tap targets: rows, Inbox, Ask: " + str(rb["taps"]))
post({"op": "sessions", "token": TOK, "list": [{"id": "s1", "name": "ttn-node", "state": "input"}, {"id": "s2", "name": "demo-project", "state": "working"}]})
check(size(A.inquiries) == 4 && A.bridge_cb == CB, "sessions op without inquiries/cb (old bridge): last ones kept")
check(cmd("ArTap 1")["ArTap"] == "done" && U.readback()["screen"] == "menu" && U.readback()["session"] == "ttn-node", "tap on a session row: inquiry menu for that session")
check(U.readback()["taps"] == ["Decisions for me?", "Status?", "What's next?", "Summarize", "Pending?", "Back"], "menu: 4 inquiries, Pending?, Back")
WC.posts = []
cmd("ArTap 2")
check(U.readback()["screen"] == "idle" && U.readback()["toast"] == "Asked: Status?", "inquiry tapped: back to idle, toast 'Asked: Status?'")
T.run(0.1)
pb = size(WC.posts) > 0 ? json.load(WC.posts[0]["body"]) : {}
check(pb.find("type") == "inquiry" && pb.find("session") == "s1" && pb.find("inquiry") == "status" && WC.posts[0]["headers"]["X-Ar-Token"] == TOK, "inquiry POSTed to the bridge: {type, session, inquiry} with token")
cmd("ArTap 4")
check(U.readback()["screen"] == "menu" && U.readback()["session"] == "ttn-node", "Ask button: menu for the newest session")
cmd("ArTap 6")
check(U.readback()["screen"] == "idle", "menu Back: idle")
cmd("ArTap 4")
T.run(62)
check(U.readback()["screen"] == "idle", "menu left alone 60 s: back to idle")
lv._disp.inactive = 0
T.run(1)
WC.code = -1
WC.posts = []
cmd("ArTap 4")
cmd("ArTap 5")
T.run(5)
r = post({"op": "state", "token": TOK})
var inq = r[1]["answers"][-1]
check(inq.find("type") == "inquiry" && inq["inquiry"] == "pending" && inq["session"] == "s1", "callback down: Pending? inquiry kept in the state for the bridge's poll")
post({"op": "ack", "token": TOK, "ids": [inq["id"]]})
WC.code = 200
post({"op": "sessions", "token": TOK, "list": []})
cmd("ArTap 2")
check(U.readback()["screen"] == "menu" && U.readback()["taps"] == ["Pending?", "Back"], "no sessions: Ask offers only Pending? and Back")
cmd("ArTap 2")

# ---------------------------------------------------------------- inbox screen, card view
cmd("ArTap 1")
rb = U.readback()
check(rb["screen"] == "inbox" && rb["taps"][0] == "FYI" && rb["taps"][-2] == "Back" && rb["count"] == "3 cards, 1 new", "inbox: newest first, Back / Mark all read: " + str(rb["taps"]))
cmd("ArTap 3")
rb = U.readback()
check(rb["screen"] == "card" && rb["title"] == "Night run" && rb["buttons"] == ["Back to inbox"] && rb["body_len"] == 4003, "inbox row: the card again (full text)")
preq("p11", 2)
check(U.readback()["screen"] == "request", "request arriving while a card is read: request shown")
T.run(1)
cmd("ArTap 1")
check(U.readback()["screen"] == "card", "after the request: back to the card")
cmd("ArTap 1")
check(U.readback()["screen"] == "inbox", "Back to inbox")
cmd("ArTap 5")
check(A.unread() == 0 && U.readback()["count"] == "3 cards, 0 new", "Mark all read")
check(U.readback()["taps"][-1] == "Clear all", "nothing unread: the button reads Clear all")
cmd("ArTap 4")
check(U.readback()["screen"] == "idle" && U.readback()["inbox"] == "Inbox", "inbox Back: idle, no counter without new cards")
U.open_inbox()
cmd("ArTap 5")
check(size(A.inbox) == 0 && U.readback()["count"] == "", "Clear all empties the inbox")
for i : 1 .. 12
  post({"op": "show", "token": TOK, "id": "m" + str(i), "kind": "info", "title": "t" + str(i), "body": "b", "ttl": 1})
  if i % 6 == 0 T.run(2) end
end
check(size(A.inbox) == 10 && A.inbox[-1]["title"] == "t12" && A.inbox[0]["title"] == "t3", "inbox keeps the last 10 cards")
var il = cmd("ArInbox")["ArInbox"]
check(size(il) == 10 && !il[0].contains("body"), "ArInbox lists cards (no text)")
check(size(cmd("ArInbox clear")["ArInbox"]) == 0 && A.unread() == 0, "ArInbox clear")

# ---------------------------------------------------------------- gallery (works with test mode off, leaves nothing)
cmd("ArTestMode 0")
post({"op": "sessions", "token": TOK, "list": [{"id": "s1", "name": "ttn-node", "state": "done"}]})
var ans0 = size(A.answers)
var shown0 = A.stats["shown"]
var steps = []
for i : 1 .. 15
  var d = cmd("ArDemo")["ArDemo"]
  steps.push(U.readback()["screen"])
  if string.find(d, str(i) + "/15") != 0 print("demo step " + str(i) + ": " + d) end
  if i == 2 check(U.readback()["cmd"] != nil && string.find(U.readback()["cmd"], " ... ") > 0, "demo 2: long command trimmed") end
  if i == 6 check(size(U.readback()["buttons"]) == 6, "demo 6: six buttons") end
  if i == 8 check(U.readback()["buttons"] == ["Run again", "Stop here", "Dismiss"], "demo 8: long info card with choices") end
  if i == 10 check(U.readback()["counter"] == "1 of 3   30 s", "demo 10: queue of 3") end
  if i == 11 check(U.readback()["sessions"] == [], "demo 11: idle without sessions") end
  if i == 13 check(size(U.readback()["sessions"]) == 5 && U.readback()["waiting_for_you"] == ["web-shop"] && U.readback()["inbox"] == "Inbox (2 new)", "demo 13: 5 sessions, one waiting for you, unread 2") end
  if i == 14 check(U.readback()["screen"] == "menu" && size(U.readback()["taps"]) == 6, "demo 14: inquiry menu with the canned inquiries") end
  if i == 15 check(U.readback()["screen"] == "inbox" && size(U.readback()["taps"]) == 5, "demo 15: inbox with 3 cards") end
end
check(steps == ["request", "request", "request", "request", "request", "request", "request", "request", "request", "request", "idle", "idle", "idle", "menu", "inbox"], "ArDemo steps through every screen: " + str(steps))
check(cmd("ArDemo 0")["ArDemo"] == "ended" && U.readback()["screen"] == "idle" && U.readback()["sessions"] == ["ttn-node: done"] && size(A.queue) == 0, "ArDemo 0: idle, real sessions back, nothing queued")
check(size(A.answers) == ans0 && A.stats["shown"] == shown0 && size(A.inbox) == 0, "gallery left no answers, counters or inbox cards")
cmd("ArDemo 1")
T.run(1)
U.clicked(0)
check(size(A.answers) == ans0 && U.readback()["toast"] == "Demo: Allow", "tap on a demo request: nothing sent")
cmd("ArDemo 13")
T.run(31)
check(A.demo == nil && U.readback()["sessions"] == ["ttn-node: done"], "gallery ends by itself after 30 s")
cmd("ArDemo 3")
preq("real1", 2)
check(A.demo == nil && size(A.queue) == 1 && A.current()["id"] == "real1", "a real request ends the gallery at once")
check(string.find(cmd("ArDemo 1")["ArDemo"], "refused") == 0, "ArDemo refused while a real request waits")
post({"op": "clear", "token": TOK})
cmd("ArTestMode 1")

# ---------------------------------------------------------------- pairing from the installer (touch confirms)
webserver.handlers["1/ar"]()
g = json.load(webserver.take())
check(g["version"] == A.VERSION && g["caps"].find("pair") != nil && g["caps"].find("probe") != nil && g["pairing"] == false, "GET /ar: version, caps pair + probe, no pairing pending")
r = post({"op": "pair", "token": TOK, "host": "laptop", "code": "1234"})
check(r[0] == 200 && r[1]["paired"] == true && U.readback()["screen"] == "idle", "pair with the token the device has: 200 paired, no screen")
r = post({"op": "pair", "token": "short", "host": "laptop"})
check(r[0] == 400, "pair with a token under 16 characters: 400")
r = post({"op": "pair", "token": "abcdefgh ijklmnopq", "host": "laptop"})
check(r[0] == 400, "pair with a token containing a space: 400")
var T2 = "fedcba9876543210fedcba9876543210"
var T3 = "33333333333333333333333333333333"
preq("w1", 2)                                   # a request waits when the pairing comes in
r = post({"op": "pair", "token": T2, "host": "laptop\x01-x", "code": "4821"})
rb = U.readback()
check(r[0] == 202 && r[1]["pairing"] == "pending" && r[1]["left_s"] == 60, "pair with a new token: 202 pending, 60 s")
check(rb["screen"] == "pair" && rb["kind"] == "PAIRING" && rb["title"] == "Replace the pairing?" && rb["buttons"] == ["Pair", "Reject"], "pairing screen over the waiting request: Replace the pairing?, Pair / Reject")
check(string.find(rb["cmd"], "laptop-x") >= 0 && string.find(rb["cmd"], "4821") >= 0, "pairing screen shows the computer (control characters removed) and the code")
check(string.find(U.l_body.get_text(), "loses access") >= 0, "replacing: the screen says the paired computer loses access")
webserver.handlers["1/ar"]()
check(json.load(webserver.take())["pairing"] == true, "GET /ar: pairing pending")
check(post({"op": "pair", "token": T2, "host": "laptop", "code": "4821"})[0] == 202, "same pairing again (installer polls): still 202, nothing new")
r = post({"op": "pair", "token": T3, "host": "intruder", "code": "0000"})
check(r[0] == 409 && U.readback()["cmd"] == "Computer: laptop-x\nCode:     4821", "another pairing while one waits: 409, the screen is not swapped")
check(post({"op": "state", "token": TOK})[0] == 200, "old token still valid while the pairing waits")
cmd("ArTestMode 1")
check(string.find(cmd("ArTap 1")["ArTap"], "not armed") == 0, "pairing: tap right after it appears is ignored")
T.run(1)
check(cmd("ArTap 2")["ArTap"] == "done" && A.token() == TOK && U.readback()["toast"] == "Pairing rejected", "Reject: token unchanged, toast")
check(U.readback()["screen"] == "request" && A.current()["id"] == "w1", "after the pairing screen: the waiting request again")
r = post({"op": "pair", "token": T2, "host": "laptop", "code": "4821"})
check(r[0] == 403 && string.find(r[1]["err"], "rejected") >= 0, "installer poll after Reject: 403 rejected")
T.run(31)
r = post({"op": "pair", "token": T2, "host": "laptop", "code": "5555"})
check(r[0] == 202 && U.readback()["screen"] == "pair", "30 s later the same token may ask again")
T.run(61)
check(U.readback()["screen"] != "pair" && A.pairing == nil, "pairing not answered in 60 s: screen gone")
r = post({"op": "pair", "token": T2, "host": "laptop"})
check(r[0] == 403 && string.find(r[1]["err"], "expired") >= 0, "installer poll after expiry: 403 expired")
T.run(31)
preq("w2", 2)
post({"op": "pair", "token": T2, "host": "laptop", "code": "4821"})
T.run(1)
check(cmd("ArTap 1")["ArTap"] == "done" && A.token() == T2 && U.readback()["toast"] == "Paired with laptop", "Pair: token stored, toast 'Paired with laptop'")
f = open(global._OUT + "/agent_remote.json") cj = json.load(f.read()) f.close()
check(cj["token"] == T2 && cj["dim_s"] == 60, "new token in the config file, other keys kept")
check(size(A.queue) == 0 && size(A.answers) == 0 && U.readback()["screen"] == "idle", "replaced pairing: the old computer's requests and answers dropped")
check(post({"op": "state", "token": TOK})[0] == 403 && post({"op": "state", "token": T2})[0] == 200, "old token refused, new token accepted")
check(post({"op": "pair", "token": T2, "host": "laptop"})[0] == 200, "installer poll after Pair: 200 paired")
# first pairing (no token yet) has its own title
A.cfg.remove("token")
U.render(false)
check(U.readback()["bridge"] == "Not paired: run the installer on your computer", "idle screen without a token: 'Not paired: run the installer'")
post({"op": "pair", "token": TOK, "host": "desk", "code": "77"})
check(U.readback()["title"] == "Pair with this computer?" && string.find(U.l_body.get_text(), "loses access") < 0, "first pairing: 'Pair with this computer?'")
T.run(1)
cmd("ArTap 1")
check(A.token() == TOK, "first pairing confirmed: token set")
# no screen: no pairing (nothing can confirm it)
var ui0 = A.ui
A.ui = nil
r = post({"op": "pair", "token": T3, "host": "x"})
check(r[0] == 409 && string.find(r[1]["err"], "ArToken") >= 0, "without a screen pairing is refused (409, hint ArToken)")
A.ui = ui0
check(cmd("ArDemo 1") != nil && A.demo != nil, "gallery running")
post({"op": "pair", "token": T3, "host": "x", "code": "1"})
check(A.demo == nil && U.readback()["screen"] == "pair", "a pairing ends the gallery")
T.run(1)
cmd("ArTap 2")
# probe: the installer checks that the device reaches the callback port
WC.posts = []
r = post({"op": "probe", "token": TOK, "cb": CB})
pb = json.load(WC.posts[0]["body"])
check(r[0] == 200 && r[1]["code"] == 200 && WC.posts[0]["url"] == CB && pb["type"] == "probe" && WC.posts[0]["headers"]["X-Ar-Token"] == TOK, "probe: POST to cb with the token header, HTTP code returned")
WC.code = -1
r = post({"op": "probe", "token": TOK, "cb": CB})
check(r[0] == 200 && r[1]["code"] == -1, "probe, callback unreachable: code -1")
WC.code = 200
check(post({"op": "probe", "token": TOK, "cb": "ftp://x"})[0] == 409 && post({"op": "probe", "token": "bad-token-bad-token", "cb": CB})[0] == 403, "probe: bad cb 409, needs the token")
var all_logs = global._logs.concat(" ")
check(string.find(all_logs, T2) < 0 && string.find(all_logs, T3) < 0 && string.find(json.dump(cmd("ArStatus")), T2) < 0, "pairing tokens never logged, not in ArStatus")

# ---------------------------------------------------------------- status, test mode off
var st = cmd("ArStatus")["ArStatus"]
check(st["api"] == 2 && st["token_set"] && st["ui"]["screen"] == "idle" && st.contains("mem"), "ArStatus: api, token_set, ui readback, memory")
check(cmd("ArTestMode 0")["ArTestMode"] == "OFF", "ArTestMode 0")
check(size(global._logs) > 0 && string.find(global._logs.concat(" "), TOK) < 0, "token never logged")

print(format("%i checks, %i failed", global._n, global._fails))
if global._fails == 0 print("all passed") end
