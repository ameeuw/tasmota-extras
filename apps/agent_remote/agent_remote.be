# agent_remote.be -- "agent remote": requests from Claude Code sessions with suggested replies, answered by touch
#
# A bridge program on a computer (bridge/agent_remote_bridge.py) turns Claude Code hook events into
# requests and POSTs them to this device; the app queues them, shows them with up to 6 buttons
# (agent_remote_ui.be) and sends the tapped choice back to the bridge (callback URL, with retries; the
# bridge also polls). Info cards (kind "info") are kept in a small inbox in RAM (last 10). From the idle
# screen the owner can send an inquiry ({session, inquiry}) to the bridge, which asks that session.
# Without a display the app still runs (queue, commands, HTTP), only nothing is shown.
#
# HTTP (Tasmota web server; every POST must carry the shared token in the JSON body, "token"):
#   POST /ar {"token","op":"show","id","source","kind","title","body","cmd","options":[{"id","label","style"}],
#             "dismiss":bool,"quiet":bool,"ttl":s,"cb":"http://<bridge>/answer"}   queue (or replace) a request
#             (info: a Dismiss button unless "dismiss": false; "quiet": nobody waits for the answer, none kept)
#            {"token","op":"cancel","id"}                  drop a request (answered elsewhere)
#            {"token","op":"sessions","list":[{"id","name","state"}],"inquiries":[{"id","label"}],"cb"}
#                                                          idle screen session list, inquiry menu, bridge URL
#            {"token","op":"clear"}                        drop every request and answer (not the inbox)
#            {"token","op":"state"}                        state incl. answers not yet acknowledged
#            {"token","op":"ack","ids":[..]}               the bridge got these answers
#            {"token","op":"probe","cb":"http://..."}      POST a probe to cb now -> {"code"} (installer check)
#   POST /ar {"op":"pair","token":<new>,"host","code"}     no token needed: asks on the touch screen "Pair with
#            <host>?" (code shown, to compare with the installer's); Pair stores the token. 202 while it waits,
#            200 once this token is the device's token, 403 rejected / expired, 409 another pairing waits / no
#            screen. The token is only in the POST body: never in a command, the log or MQTT.
#   GET  /ar  public: app name, api, version, caps, token set, pairing pending (no requests, no answers)
#   Tasmota's web server only collects the Referer and Host request headers, so a token header cannot be
#   read on the device: the bridge sends it in the body. The device sends it to the bridge as X-Ar-Token.
#
# Commands: ArStatus, ArToken <value> (16..64 chars; never echoed), ArTest (sample request),
#           ArDemo [<n>|0] (layout gallery, works without test mode, cleans up after itself),
#           ArInbox [clear] (cards in the inbox), ArTestMode 0|1 (RAM only), ArTap <n> (test mode only).
#
# API (global.agent_remote, api = 2):
#   api, status(), show(req) -> nil or error, cancel(id), answer(id, option), current(), inquire(sess, iid)
#
# Config file /agent_remote.json: {"token","dim_s","dim","bright"} (token never logged or returned).
# Pairing needs a touch to confirm, also for replacing a token: nobody else on the LAN can pair silently.

import global
import json
import string

class AgentRemote
  static API = 2
  static VERSION = "1.2.0"              # keep in step with manifest.json
  static CAPS = ["pair", "probe"]
  static PAIR_MS = 60000                # a pairing request waits this long for a tap
  static PAIR_LAST_MS = 30000           # the outcome (rejected / expired) is reported this long
  static CFG = "/agent_remote.json"
  static MAX_Q = 8                      # requests waiting
  static MAX_OPT = 6
  static MAX_BODY = 1500                # bytes of body text kept (permission, question, notice)
  static MAX_BODY_INFO = 4000           # info cards
  static MAX_CMD = 1500
  static MAX_TITLE = 120
  static MAX_LABEL = 40
  static MAX_SESS = 6
  static MAX_INQ = 4                    # canned inquiries from the bridge (+ built-in "Pending?")
  static MAX_INBOX = 10
  static MAX_ANS = 16
  static MAX_POST = 12000
  static ANS_KEEP_MS = 600000           # an answer nobody fetched is dropped after 10 min
  static TTL_DEF = 120
  static TTL_MAX = 3600
  static RETRY_MS = [0, 1000, 3000]     # callback attempts after a tap
  static BRIDGE_SEEN_MS = 60000         # bridge shown as online if it talked to us within this time
  static DEMO_MS = 30000                # the gallery ends by itself after this time without ArDemo
  static KINDS = ["permission", "question", "finished", "notice", "info"]
  static URGENT = ["permission", "question"]
  static STYLES = ["allow", "deny", "neutral", "primary"]
  static STATES = ["working", "waiting", "done", "input"]
  var api
  var wd
  var cfg                               # map from CFG
  var queue                             # [req] in arrival order; req: map (see norm_req) + "t" (millis), "exp"
  var answers                           # [{"id","option","label","t","tries","next","cb","extra"}]
  var sessions                          # [{"id","name","state"}]
  var inquiries                         # [{"id","label"}] from the bridge
  var bridge_cb                         # callback URL of the bridge (from the sessions op), for inquiries
  var inbox                             # [{"id","source","title","body","t","read"}] newest last
  var ui                                # ArUI or nil
  var test                              # ArTap allowed (RAM only)
  var last_seen                         # millis of the last authenticated request from the bridge
  var stats                             # counters
  var demo                              # nil, or {"step","sessions","inbox"} while the gallery runs
  var pairing                           # nil, or {"token","host","code","exp","replace"} waiting for a tap
  var pair_last                         # nil, or {"token","result","t"}: outcome of the last pairing (rejected/expired)
  var seq

  def init(wd)
    self.api = self.API
    self.wd = wd != nil ? wd : ""
    self.queue = []
    self.answers = []
    self.sessions = []
    self.inquiries = []
    self.inbox = []
    self.test = false
    self.seq = 0
    self.stats = {"shown": 0, "answered": 0, "expired": 0, "cancelled": 0, "cb_ok": 0, "cb_fail": 0,
                  "rejected": 0, "bad": 0, "inquiries": 0}
    self.load_cfg()
    self.add_cmds()
  end

  # ---------------------------------------------------------------- config
  def load_cfg()
    self.cfg = {"dim_s": 60, "dim": 10, "bright": 100}
    try
      var f = open(self.CFG, "r")
      var j = json.load(f.read())
      f.close()
      if isinstance(j, map) for k : j.keys() self.cfg[k] = j[k] end end
    except ..
    end
  end

  def save_cfg()
    try
      var f = open(self.CFG, "w")
      f.write(json.dump(self.cfg))
      f.close()
      return true
    except ..
      return false
    end
  end

  def token() var t = self.cfg.find("token") return type(t) == "string" && size(t) >= 16 ? t : nil end

  # ---------------------------------------------------------------- helpers
  # cut s to n bytes without splitting a UTF-8 sequence
  static def trim(s, n)
    import string
    if s == nil return "" end
    s = str(s)
    if size(s) <= n return s end
    var i = n
    while i > 0 && (string.byte(s[i]) & 0xC0) == 0x80 i -= 1 end
    return (i > 0 ? s[0 .. i - 1] : "") + "..."
  end

  static def num(v, d) return (type(v) == "int" || type(v) == "real") ? int(v) : d end

  def now_local() var t = tasmota.rtc()["local"] return t > 1700000000 ? t : 0 end

  # validate and normalise a show request -> [req, nil] or [nil, error]
  def norm_req(p)
    var id = p.find("id")
    if (type(id) != "string" && type(id) != "int") || size(str(id)) == 0 || size(str(id)) > 40 return [nil, "bad id"] end
    var kind = p.find("kind", "notice")
    if self.KINDS.find(kind) == nil kind = "notice" end
    var opts = p.find("options", [])
    if !isinstance(opts, list) return [nil, "options must be a list"] end
    if size(opts) > self.MAX_OPT return [nil, "more than 6 options"] end
    var ol = []
    for o : opts
      if !isinstance(o, map) return [nil, "bad option"] end
      var oid = o.find("id")
      if oid == nil || size(str(oid)) == 0 || size(str(oid)) > 40 return [nil, "bad option id"] end
      var st = o.find("style", "neutral")
      if self.STYLES.find(st) == nil st = "neutral" end
      ol.push({"id": str(oid), "label": self.trim(o.find("label", str(oid)), self.MAX_LABEL), "style": st})
    end
    # info cards get a Dismiss button (unless "dismiss": false or 6 options already)
    if kind == "info" && p.find("dismiss", true) != false && size(ol) < self.MAX_OPT
      ol.push({"id": "dismiss", "label": "Dismiss", "style": "neutral"})
    end
    var cb = p.find("cb")
    if cb != nil && (type(cb) != "string" || string.find(cb, "http://") != 0 || size(cb) > 120) return [nil, "bad cb"] end
    var ttl = self.num(p.find("ttl"), self.TTL_DEF)
    if ttl < 1 ttl = 1 end
    if ttl > self.TTL_MAX ttl = self.TTL_MAX end
    var cmd = p.find("cmd")
    cmd = (cmd != nil && size(str(cmd)) > 0) ? self.trim(cmd, self.MAX_CMD) : nil
    return [{"id": str(id), "kind": kind, "source": self.trim(p.find("source", ""), 40),
             "title": self.trim(p.find("title", ""), self.MAX_TITLE),
             "body": self.trim(p.find("body", ""), kind == "info" ? self.MAX_BODY_INFO : self.MAX_BODY),
             "cmd": cmd, "options": ol, "ttl": ttl, "cb": cb, "quiet": p.find("quiet") == true}, nil]
  end

  def find_req(id)
    var i = 0
    while i < size(self.queue)
      if self.queue[i]["id"] == id return i end
      i += 1
    end
    return nil
  end

  # ---------------------------------------------------------------- API
  # the request on screen: the oldest permission/question first (they block a session), else the oldest
  def current()
    for q : self.queue if self.URGENT.find(q["kind"]) != nil return q end end
    return size(self.queue) > 0 ? self.queue[0] : nil
  end

  def show(p, demo)
    if !demo && self.demo != nil self.end_demo() end     # a real request ends the gallery at once
    var r = self.norm_req(p)
    if r[1] != nil return r[1] end
    var q = r[0]
    if demo q["demo"] = true end
    var now = tasmota.millis()
    q["t"] = now
    q["exp"] = now + q["ttl"] * 1000
    var i = self.find_req(q["id"])
    if i != nil
      self.queue[i] = q                 # same id again (bridge re-sent it): replace, keep its place
    else
      if size(self.queue) >= self.MAX_Q return "queue full" end
      self.queue.push(q)
      if !demo self.stats["shown"] += 1 end
    end
    self.refresh(true)
    return nil
  end

  # a request leaves the queue: info cards go to the inbox (read when answered)
  def leave(i, read)
    var q = self.queue[i]
    self.queue.remove(i)
    if q["kind"] == "info" && !q.find("demo", false) self.add_inbox(q, read) end
  end

  def add_inbox(q, read)
    var j = 0
    while j < size(self.inbox)
      if self.inbox[j]["id"] == q["id"] self.inbox.remove(j) else j += 1 end
    end
    while size(self.inbox) >= self.MAX_INBOX self.inbox.remove(0) end
    self.inbox.push({"id": q["id"], "source": q["source"], "title": q["title"], "body": q["body"],
                     "t": self.now_local(), "read": read})
  end

  def unread()
    var n = 0
    for c : self.view_inbox() if !c["read"] n += 1 end end
    return n
  end

  def view_inbox() return self.demo != nil && self.demo.find("inbox") != nil ? self.demo["inbox"] : self.inbox end
  def view_inquiries() return self.demo != nil ? self.DEMO_INQ : self.inquiries end
  def view_sessions() return self.demo != nil && self.demo.find("sessions") != nil ? self.demo["sessions"] : self.sessions end

  def cancel(id)
    var i = self.find_req(str(id))
    if i == nil return false end
    self.leave(i, false)
    self.stats["cancelled"] += 1
    self.refresh(false)
    return true
  end

  def clear()
    var i = size(self.queue) - 1
    while i >= 0 self.leave(i, false) i -= 1 end
    self.answers = []
    self.refresh(false)
  end

  def set_sessions(l, inq, cb)
    if !isinstance(l, list) return "list must be a list" end
    var s = []
    for e : l
      if isinstance(e, map) && size(s) < self.MAX_SESS
        var st = e.find("state", "")
        if self.STATES.find(st) == nil st = "?" end
        s.push({"id": self.trim(e.find("id", ""), 40), "name": self.trim(e.find("name", "?"), 24), "state": st})
      end
    end
    self.sessions = s
    if isinstance(inq, list)
      var il = []
      for e : inq
        if isinstance(e, map) && e.find("id") != nil && size(il) < self.MAX_INQ
          il.push({"id": self.trim(e["id"], 24), "label": self.trim(e.find("label", e["id"]), 28)})
        end
      end
      self.inquiries = il
    end
    if type(cb) == "string" && string.find(cb, "http://") == 0 && size(cb) <= 120 self.bridge_cb = cb end
    if self.ui != nil try self.ui.sessions_changed() except .. as e, m log("AR: ui " + str(m), 2) end end
    return nil
  end

  # option index (0-based) of the request on screen was tapped
  def tap(idx)
    var q = self.current()
    if q == nil return "nothing shown" end
    var opt
    if size(q["options"]) == 0
      if idx != 0 return "no such button" end
      opt = {"id": "ok", "label": "OK"}
    else
      if idx < 0 || idx >= size(q["options"]) return "no such button" end
      opt = q["options"][idx]
    end
    return self.answer(q["id"], opt["id"])
  end

  # record the answer for request id, drop the request, send it to the bridge
  def answer(id, oid)
    var i = self.find_req(id)
    if i == nil return "unknown request" end
    var q = self.queue[i]
    var label = oid
    for o : q["options"] if o["id"] == oid label = o["label"] end end
    self.leave(i, true)
    if q.find("demo", false)              # gallery: nothing to send
      if self.ui != nil try self.ui.toast("Demo: " + label) except .. end end
      self.refresh(false)
      return nil
    end
    self.stats["answered"] += 1
    if !q["quiet"] self.push_answer({"id": id, "option": oid, "label": label}, q["cb"]) end
    log(f"AR: answered {id}: {oid}", 2)
    if self.ui != nil try self.ui.toast("Sent: " + label) except .. end end
    self.refresh(false)
    return nil
  end

  # body: map POSTed to cb (also returned by the state op until acknowledged)
  def push_answer(body, cb)
    var now = tasmota.millis()
    while size(self.answers) >= self.MAX_ANS self.answers.remove(0) end
    self.answers.push({"id": body["id"], "option": body["option"], "label": body.find("label", ""), "body": body,
                       "t": now, "tries": 0, "next": now, "cb": cb})
    if cb != nil tasmota.set_timer(30, / -> self.pump(), "ar_pump") end
  end

  # the owner asks a session something (iid from the inquiry menu; "pending" needs no session)
  def inquire(sess_id, iid)
    if self.demo != nil return "demo" end
    if self.bridge_cb == nil return "bridge not known yet" end
    self.seq += 1
    var id = f"inq-{tasmota.millis()}-{self.seq}"
    self.stats["inquiries"] += 1
    self.push_answer({"id": id, "option": "inquiry", "type": "inquiry", "session": sess_id != nil ? sess_id : "",
                      "inquiry": iid, "unread": self.unread()}, self.bridge_cb)
    log(f"AR: inquiry {iid} for {sess_id}", 2)
    return nil
  end

  def ack(ids)
    if !isinstance(ids, list) return 0 end
    var n = 0
    var i = 0
    while i < size(self.answers)
      if ids.find(self.answers[i]["id"]) != nil self.answers.remove(i) n += 1 else i += 1 end
    end
    return n
  end

  # ---------------------------------------------------------------- callback to the bridge
  # one attempt for the first due answer (blocking webclient, short timeouts); called from a timer, never
  # from the touch event itself, so the UI has been redrawn before the request goes out
  def pump()
    var now = tasmota.millis()
    for a : self.answers
      if a["cb"] != nil && a["tries"] < size(self.RETRY_MS) && now - a["next"] >= 0
        a["tries"] += 1
        var ok = self.post_cb(a)
        if ok
          self.stats["cb_ok"] += 1
          self.answers.remove(self.answers.find(a))
        else
          self.stats["cb_fail"] += 1
          if a["tries"] < size(self.RETRY_MS) a["next"] = now + self.RETRY_MS[a["tries"]] end
        end
        return true                     # at most one HTTP request per call
      end
    end
    return false
  end

  # one POST with the token header -> HTTP code (negative: no connection)
  def http_post(url, body)
    var t = self.token()
    if t == nil return -1 end
    var code = -1
    var w
    try
      w = webclient()
      w.set_timeouts(1500, 2000)
      w.begin(url)
      w.add_header("Content-Type", "application/json")
      w.add_header("X-Ar-Token", t)
      code = w.POST(json.dump(body))
    except .. as e, m
      log("AR: callback " + str(m), 3)
    end
    if w != nil try w.close() except .. end end
    return code
  end

  def post_cb(a)
    var code = self.http_post(a["cb"], a["body"])
    if code >= 200 && code < 300 return true end
    log(f"AR: callback for {a['id']} failed ({code}), try {a['tries']}", 3)
    return false
  end

  # ---------------------------------------------------------------- timing
  def every_second()
    var now = tasmota.millis()
    var changed = false
    var i = 0
    while i < size(self.queue)
      if now - self.queue[i]["exp"] >= 0
        log(f"AR: request {self.queue[i]['id']} timed out", 3)
        if !self.queue[i].find("demo", false) self.stats["expired"] += 1 end
        self.leave(i, false)
        changed = true
      else
        i += 1
      end
    end
    i = 0
    while i < size(self.answers)
      if now - self.answers[i]["t"] >= self.ANS_KEEP_MS self.answers.remove(i) else i += 1 end
    end
    if self.pairing != nil && now - self.pairing["exp"] >= 0
      log("AR: pairing request from " + self.pairing["host"] + " expired", 2)
      self.pair_last = {"token": self.pairing["token"], "result": "expired", "t": now}
      self.pairing = nil
      changed = true
    end
    if changed self.refresh(false) end
    self.pump()
    if self.ui != nil try self.ui.tick() except .. as e, m log("AR: ui tick " + str(m), 2) end end
  end

  def refresh(new_req)
    if self.ui != nil
      try self.ui.render(new_req) except .. as e, m log("AR: ui " + str(e) + " " + str(m), 2) end
    end
  end

  def bridge_online() return self.last_seen != nil && tasmota.millis() - self.last_seen < self.BRIDGE_SEEN_MS end

  # ---------------------------------------------------------------- HTTP
  # body of POST /ar -> [http code, response map]
  def handle(body)
    var p = nil
    try p = json.load(body) except .. end
    if !isinstance(p, map) self.stats["bad"] += 1 return [400, {"err": "bad json"}] end
    if p.find("op") == "pair" return self.pair_req(p) end
    var t = self.token()
    if t == nil self.stats["rejected"] += 1 return [403, {"err": "no token set on the device (ArToken)"}] end
    if p.find("token") != t self.stats["rejected"] += 1 return [403, {"err": "bad token"}] end
    p.remove("token")
    self.last_seen = tasmota.millis()
    var op = p.find("op")
    var e = nil
    if op == "show"
      e = self.show(p)
    elif op == "cancel"
      return [200, {"ok": true, "found": self.cancel(p.find("id"))}]
    elif op == "sessions"
      e = self.set_sessions(p.find("list"), p.find("inquiries"), p.find("cb"))
    elif op == "clear"
      self.clear()
    elif op == "state"
    elif op == "ack"
      return [200, {"ok": true, "acked": self.ack(p.find("ids"))}]
    elif op == "probe"                  # can the device reach the bridge's callback port?
      var cb = p.find("cb")
      if type(cb) != "string" || string.find(cb, "http://") != 0 || size(cb) > 120 return [409, {"err": "bad cb"}] end
      self.seq += 1
      var code = self.http_post(cb, {"id": f"probe-{self.seq}", "type": "probe", "option": "probe"})
      log(f"AR: callback probe: {code}", 2)
      return [200, {"ok": true, "code": code}]
    else
      self.stats["bad"] += 1
      return [400, {"err": "unknown op"}]
    end
    if e != nil return [409, {"err": e}] end
    return [200, self.state()]
  end

  # ---------------------------------------------------------------- pairing (no token needed, touch confirms)
  static def printable(s, n)
    import string
    var o = ""
    for i : 0 .. size(s) - 1
      var c = string.byte(s[i])
      if c >= 32 && c < 127 o += s[i] end
      if size(o) >= n break end
    end
    return o
  end

  # POST /ar {"op":"pair","token","host","code"} -> [http code, map]
  def pair_req(p)
    var t = p.find("token")
    if type(t) != "string" || size(t) < 16 || size(t) > 64 || size(self.printable(t, 64)) != size(t) || string.find(t, " ") >= 0
      self.stats["bad"] += 1
      return [400, {"err": "token: 16..64 printable characters"}]
    end
    var now = tasmota.millis()
    var cur = self.token()
    if cur != nil && t == cur return [200, {"ok": true, "paired": true}] end
    if self.pairing != nil
      if self.pairing["token"] == t return [202, {"ok": true, "pairing": "pending", "left_s": (self.pairing["exp"] - now) / 1000}] end
      return [409, {"err": "another pairing is waiting on the display"}]
    end
    if self.pair_last != nil && now - self.pair_last["t"] < self.PAIR_LAST_MS && self.pair_last["token"] == t
      return [403, {"err": "pairing " + self.pair_last["result"] + " on the display"}]
    end
    if self.ui == nil return [409, {"err": "no touch screen to confirm: set the token with ArToken"}] end
    if self.demo != nil self.end_demo() end
    var host = self.printable(str(p.find("host", "")), 32)
    if size(host) == 0 host = "unnamed computer" end
    self.pairing = {"token": t, "host": host, "code": self.printable(str(p.find("code", "")), 8),
                    "exp": now + self.PAIR_MS, "replace": cur != nil}
    self.pair_last = nil
    log("AR: pairing requested by " + host, 2)
    self.refresh(true)
    return [202, {"ok": true, "pairing": "pending", "left_s": self.PAIR_MS / 1000}]
  end

  # the owner tapped Pair (yes) or Reject on the pairing screen
  def pair_answer(yes)
    var pr = self.pairing
    if pr == nil return "no pairing waiting" end
    self.pairing = nil
    var msg
    if yes
      self.cfg["token"] = pr["token"]
      var ok = self.save_cfg()
      self.pair_last = nil
      if pr["replace"]                  # the old computer's requests and answers are of no use any more
        var i = size(self.queue) - 1
        while i >= 0 self.leave(i, false) i -= 1 end
        self.answers = []
        self.last_seen = nil
      end
      log("AR: paired with " + pr["host"] + (ok ? "" : " (token not saved: cannot write " + self.CFG + ")"), 2)
      msg = ok ? "Paired with " + pr["host"] : "Paired, but not saved"
    else
      self.pair_last = {"token": pr["token"], "result": "rejected", "t": tasmota.millis()}
      log("AR: pairing with " + pr["host"] + " rejected", 2)
      msg = "Pairing rejected"
    end
    self.refresh(false)
    if self.ui != nil try self.ui.toast(msg) except .. end end
    return nil
  end

  def state()
    var ql = []
    for q : self.queue if !q.find("demo", false) ql.push(q["id"]) end end
    var al = []
    for a : self.answers al.push(a["body"]) end
    var c = self.current()
    return {"ok": true, "api": self.API, "queue": ql, "showing": c != nil ? c["id"] : nil, "answers": al,
            "unread": self.unread(), "inbox": size(self.inbox)}
  end

  def status()
    var c = self.current()
    var s = {"api": self.API, "version": self.VERSION, "token_set": self.token() != nil,
             "pairing": self.pairing != nil ? self.pairing["host"] : nil, "test": self.test, "queue": size(self.queue),
             "answers": size(self.answers), "sessions": self.sessions, "bridge_online": self.bridge_online(),
             "stats": self.stats, "display": self.ui != nil, "inbox": size(self.inbox), "unread": self.unread(),
             "inquiries": size(self.inquiries), "bridge_cb": self.bridge_cb != nil, "demo": self.demo != nil ? self.demo["step"] : nil}
    if self.last_seen != nil s["bridge_seen_s"] = (tasmota.millis() - self.last_seen) / 1000 end
    if c != nil
      var ol = []
      for o : c["options"] ol.push(o["label"]) end
      s["showing"] = {"id": c["id"], "kind": c["kind"], "source": c["source"], "title": c["title"], "options": ol,
                      "left_s": (c["exp"] - tasmota.millis()) / 1000}
    end
    if self.ui != nil try s["ui"] = self.ui.readback() except .. as e, m s["ui"] = "error " + str(m) end end
    var m = tasmota.memory()
    s["mem"] = {"heap_free": m.find("heap_free"), "psram_free": m.find("psram_free")}
    return s
  end

  # ---------------------------------------------------------------- gallery (ArDemo)
  static DEMO_N = 15
  static DEMO_INQ = [{"id": "decisions", "label": "Decisions for me?"}, {"id": "status", "label": "Status?"},
                     {"id": "next", "label": "What's next?"}, {"id": "summary", "label": "Summarize"}]
  static DEMO_NAMES = ["", "permission short + Always", "permission long command", "question 2 options",
    "question 3 options", "question 4 options", "question 6 options", "info card short", "info card long + choices",
    "notice", "queue of 3", "idle, 0 sessions", "idle, 1 session", "idle, 5 sessions + unread",
    "inquiry menu", "inbox"]

  def demo_opts(labels)
    var ol = []
    var i = 0
    for l : labels ol.push({"id": "d" + str(i), "label": l, "style": i == 0 ? "primary" : "neutral"}) i += 1 end
    return ol
  end

  def demo_req(n, kind, title, body, opts, extra)
    var p = {"id": "demo-" + str(n), "kind": kind, "source": "demo", "title": title, "body": body,
             "options": opts, "ttl": self.DEMO_MS / 1000}
    if extra != nil for k : extra.keys() p[k] = extra[k] end end
    return self.show(p, true)
  end

  def demo_sessions(n)
    var all = [{"id": "d1", "name": "web-shop", "state": "input"}, {"id": "d2", "name": "firmware", "state": "working"},
               {"id": "d3", "name": "test-bench", "state": "waiting"}, {"id": "d4", "name": "docs", "state": "done"},
               {"id": "d5", "name": "home-automation-config", "state": "working"}]
    return n > 0 ? all[0 .. n - 1] : []
  end

  def demo_inbox()
    var t = self.now_local()
    return [{"id": "di1", "source": "firmware", "title": "Answer: Status?", "body": "Join test passes 3/3 on SF12. Receive window fixed. Next: 1 h soak test.", "t": t - 3600, "read": true},
            {"id": "di2", "source": "test-bench", "title": "Bench summary", "body": "All 6 boards answer. One board flashed with the new build.", "t": t - 600, "read": false},
            {"id": "di3", "source": "web-shop", "title": "Decision needed: PR split", "body": "Split the PR in two (driver + app) or keep one? Reply in the terminal.", "t": t - 60, "read": false}]
  end

  # one gallery step (1..DEMO_N); 0 ends it. The gallery never touches real requests: it refuses to start
  # while one is waiting, and a real request ends it.
  def run_demo(n)
    if n <= 0 self.end_demo() return "ended" end
    for q : self.queue if !q.find("demo", false) return "refused: a real request is waiting" end end
    if n > self.DEMO_N n = 1 end
    self.end_demo()
    self.demo = {"step": n}
    var e = nil
    var long_cmd = "ssh admin@build-host.example 'cd /opt/build-hub && sudo systemctl stop build-hub && git pull --rebase origin main && python3 -m pip install -r requirements.txt --upgrade && sudo systemctl start build-hub && journalctl -u build-hub -n 50 --no-pager && curl -s http://build-host.example:8080/api/ports | python3 -m json.tool'"
    var lorem = "The join test ran 20 times on the bench. "
    var long_body = "Summary of the night run\n\n"
    for i : 1 .. 40 long_body += f"{i}. " + lorem + "Result: ok, RSSI -" + str(60 + i) + " dBm, SNR " + str(i % 9) + " dB.\n" end
    if n == 1
      e = self.demo_req(n, "permission", "Bash", "Flash the board firmware", [{"id": "allow", "label": "Allow", "style": "allow"},
          {"id": "always", "label": "Always: pio run:*", "style": "primary"}, {"id": "deny", "label": "Deny", "style": "deny"}],
          {"cmd": "pio run -e esp32-board -t upload"})
    elif n == 2
      e = self.demo_req(n, "permission", "Bash", "Update and restart the build hub", [{"id": "allow", "label": "Allow", "style": "allow"},
          {"id": "deny", "label": "Deny", "style": "deny"}], {"cmd": long_cmd})
    elif n >= 3 && n <= 6
      var k = [2, 3, 4, 6][n - 3]
      var labels = ["SF12", "SF10", "SF9", "SF8", "SF7", "Ask me later"][0 .. k - 1]
      e = self.demo_req(n, "question", f"Join SF ({k} options)", "Which spreading factor should the join use?\n\n- SF12: longest range, slow\n- SF10: balanced\n- SF7: fast, short range", self.demo_opts(labels))
    elif n == 7
      e = self.demo_req(n, "info", "Build finished", "Firmware built for esp32-board in 3 min 12 s. Flash it when you are ready.", [])
    elif n == 8
      e = self.demo_req(n, "info", "Night run: join tests", long_body, self.demo_opts(["Run again", "Stop here"]))
    elif n == 9
      e = self.demo_req(n, "notice", "Waiting for input", "Claude needs your permission to use Bash", [], {"ttl": 30})
    elif n == 10
      e = self.demo_req(n, "permission", "Edit", "scanGuard = 200;  ->  scanGuard = 60;", [{"id": "allow", "label": "Allow", "style": "allow"},
          {"id": "deny", "label": "Deny", "style": "deny"}], {"cmd": "src/radio/rx_window.cpp"})
      self.demo_req(n * 10 + 1, "question", "Bench", "Run the bench test afterwards?", self.demo_opts(["Yes", "No"]))
      self.demo_req(n * 10 + 2, "info", "Status", "Bench idle, 6 boards online.", [])
    elif n >= 11 && n <= 13
      self.demo["sessions"] = self.demo_sessions([0, 1, 5][n - 11])
      if n == 13 self.demo["inbox"] = self.demo_inbox() else self.demo["inbox"] = [] end
      if self.ui != nil self.ui.go_idle() end
    elif n == 14
      self.demo["sessions"] = self.demo_sessions(5)
      if self.ui != nil self.ui.open_menu(self.demo["sessions"][0]) end
    elif n == 15
      self.demo["inbox"] = self.demo_inbox()
      if self.ui != nil self.ui.open_inbox() end
    end
    tasmota.remove_timer("ar_demo")
    tasmota.set_timer(self.DEMO_MS, / -> self.end_demo(), "ar_demo")
    if e != nil self.end_demo() return e end
    return f"{n}/{self.DEMO_N}: " + self.DEMO_NAMES[n]
  end

  def end_demo()
    tasmota.remove_timer("ar_demo")
    var was = self.demo != nil
    self.demo = nil
    var i = 0
    while i < size(self.queue)
      if self.queue[i].find("demo", false) self.queue.remove(i) else i += 1 end
    end
    if was && self.ui != nil try self.ui.go_idle() except .. end end
    self.refresh(false)
  end

  # ---------------------------------------------------------------- web server
  def send(code, o)
    import webserver
    webserver.content_open(code, "application/json")
    webserver.content_send(json.dump(o))
    webserver.content_close()
  end

  def web_add_handler()
    import webserver
    webserver.on("/ar", / -> self.h_post(), webserver.HTTP_POST)
    webserver.on("/ar", / -> self.h_get(), webserver.HTTP_GET)
  end

  def h_post()
    import webserver
    var body = webserver.has_arg("plain") ? webserver.arg("plain") : nil
    if body == nil || size(body) > self.MAX_POST self.stats["bad"] += 1 return self.send(400, {"err": "send JSON with Content-Type application/json (max 12000 bytes)"}) end
    var r
    try
      r = self.handle(body)
    except .. as e, m
      log("AR: request failed: " + str(e) + " " + str(m), 2)
      r = [500, {"err": "internal error"}]
    end
    body = nil
    self.send(r[0], r[1])
  end

  def h_get() self.send(200, {"app": "agent_remote", "api": self.API, "version": self.VERSION, "caps": self.CAPS,
                              "token_set": self.token() != nil, "pairing": self.pairing != nil}) end

  def web_add_main_button()
    import webserver
    var c = self.current()
    var s = c != nil ? f"{size(self.queue)} waiting" : "idle"
    webserver.content_send("<p></p><div style='text-align:center'>Agent remote: " + webserver.html_escape(s) + "</div>")
  end

  # ---------------------------------------------------------------- commands
  def resp(cmd, o) var m = {} m[cmd] = o tasmota.resp_cmnd(json.dump(m)) end

  def add_cmds()
    tasmota.add_cmd("ArStatus", def (cmd, idx, payload) self.resp("ArStatus", self.status()) end)
    tasmota.add_cmd("ArToken", def (cmd, idx, payload)
      var v = string.tr(str(payload), " \t\r\n", "")
      if size(v) == 0 return self.resp("ArToken", self.token() != nil ? "set" : "not set") end
      if size(v) < 16 || size(v) > 64 return self.resp("ArToken", "refused: 16..64 characters") end
      self.cfg["token"] = v
      v = nil
      self.resp("ArToken", self.save_cfg() ? "saved" : "cannot write " + self.CFG)
      log("AR: token changed", 2)
      self.refresh(false)
    end)
    tasmota.add_cmd("ArTest", def (cmd, idx, payload)
      var e = self.show({"id": "test-" + str(tasmota.millis()), "kind": "permission", "source": "ar-test",
        "title": "Bash", "cmd": "npm test -- --watch=false",
        "body": "Run the unit tests once (sample request from ArTest; the answer goes nowhere).",
        "options": [{"id": "allow", "label": "Allow", "style": "allow"},
                    {"id": "always", "label": "Always allow", "style": "primary"},
                    {"id": "deny", "label": "Deny", "style": "deny"}], "ttl": 60})
      self.resp("ArTest", e != nil ? e : "shown")
    end)
    # ArDemo: next gallery step; ArDemo <n>: that step; ArDemo 0: end (also ends by itself after 30 s)
    tasmota.add_cmd("ArDemo", def (cmd, idx, payload)
      var a = string.tr(str(payload), " ", "")
      var n = size(a) > 0 ? int(a) : (self.demo != nil ? self.demo["step"] + 1 : 1)
      self.resp("ArDemo", self.run_demo(n))
    end)
    tasmota.add_cmd("ArInbox", def (cmd, idx, payload)
      if string.tolower(string.tr(str(payload), " ", "")) == "clear"
        self.inbox = []
        self.refresh(false)
      end
      var l = []
      for c : self.inbox l.push({"id": c["id"], "source": c["source"], "title": c["title"], "read": c["read"], "len": size(c["body"])}) end
      self.resp("ArInbox", l)
    end)
    tasmota.add_cmd("ArTestMode", def (cmd, idx, payload)
      var a = string.tolower(str(payload))
      if a == "1" || a == "on" self.test = true elif a == "0" || a == "off" self.test = false end
      self.resp("ArTestMode", self.test ? "ON" : "OFF")
    end)
    # ArTap <n>: what the screen shows as tap target n (readback "taps"): a request's button, a session
    # row, Inbox/Ask on the idle screen, a menu entry, an inbox row
    tasmota.add_cmd("ArTap", def (cmd, idx, payload)
      if !self.test return self.resp("ArTap", "refused: ArTestMode 1 first") end
      var n = int(payload)
      var e
      if self.ui != nil
        e = self.ui.press(n - 1)        # through the LVGL object's click event (as a finger would)
      else
        e = self.tap(n - 1)
      end
      self.resp("ArTap", e != nil ? e : "done")
    end)
  end
end

# ---------------------------------------------------------------- start
do
  if global.contains("agent_remote") && global.agent_remote != nil     # a second load replaces the first
    try tasmota.remove_driver(global.agent_remote) except .. end
    try global.agent_remote.ui.hide() except .. end
  end
  global.agent_remote = AgentRemote(tasmota.wd)
  tasmota.add_driver(global.agent_remote)
end

return global.agent_remote
