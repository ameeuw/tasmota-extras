# ferraris_lw.be -- optional LoRaWAN uplink of the ACCEPTED readings (plausibility check)
#
# Two classes:
#   FerrarisLw     pure Berry (no tasmota/file calls): settings, payload encoder, send policy.
#                  Time is passed in, so it runs in the host tests (test/berry/test_lw.be).
#   FerrarisLwApp  the glue on the device: asks the policy every second and after each read and
#                  sends through the LoRaWAN app (lorawan.tapp, global.lorawan, API 1), which owns
#                  the radio, the keys, the session and the joins; holds the radio while a read or
#                  picture runs; keeps the status for the page.
#
# Only accepted values (ferraris.accepted()) are ever sent, never raw reads. Without the
# plausibility check there are no accepted values, so LoRaWAN is unavailable then.
# global.lorawan is looked up each time it is used: Tasmota loads the .tapp files in directory
# order, so the LoRaWAN app may load after this app, or not be installed at all.
#
# Payload, FPort 20, 2 + 6 x n bytes, big endian (README "LoRaWAN uplink"):
#   byte 0   version << 4 | n (number of registers, 1..15)
#   byte 1   bits 0-2 e: Wh per count = 10^e (0..6; 7 = unit is not a power of ten: counts only)
#            bit 3 event (an accepted value changed since the last uplink; 0 = heartbeat)
#            bit 4 start (first uplink since the app started or the node joined)
#   per register: uint24 accepted count, uint16 minutes since it was last confirmed
#            (saturating at 65534; 65535 = unknown), status byte:
#            bit 0 accepted value present, bit 1 corrected (automatic re-base),
#            bit 2 new (differs from the value in the last uplink; every present value in a start uplink), bit 3 count > 0xFFFFFF (sent mod 2^24)

import json

class FerrarisLw
  static VERSION = 1
  static FPORT = 20
  static MAX_REGS = 15
  static DEF = {"lw": false, "lw_space": 15, "lw_hb": 60}
  static LIMITS = {"lw_space": [1, 1440], "lw_hb": [5, 1440]}      # minutes
  static AFTER_READ_MS = 500        # send this long after a read has finished
  static START_MS = 20000           # nothing before this long after the app started (TFL loads at 8 s)

  var set                           # effective settings
  var last_up                       # millis of the last uplink (nil = none since start/join)
  var sent                          # [[value, corrected], ...] of the last uplink (nil = none)
  var read_end                      # millis when the last read finished (nil = none)
  var t0                            # millis when the policy was created

  ############################################################ settings
  # effective settings from a config map; a missing or invalid key takes its default
  static def settings(cfg)
    var D = FerrarisLw.DEF
    var s = {"lw": type(cfg.find("lw")) == "bool" ? cfg["lw"] : D["lw"]}
    for k : ["lw_space", "lw_hb"]
      var v = FerrarisLw.num(cfg.find(k), k)
      s[k] = v != nil ? v : D[k]
    end
    if s["lw_hb"] < s["lw_space"] s["lw_hb"] = s["lw_space"] end
    return s
  end

  static def num(v, k)
    if type(v) != "int" && type(v) != "real" return nil end
    if v != int(v) return nil end
    var l = FerrarisLw.LIMITS[k]
    if v < l[0] || v > l[1] return nil end
    return int(v)
  end

  # strict validation of the LoRaWAN keys present in p -> [clean map, nil] or [nil, error text];
  # cur: the effective settings now (for a heartbeat/spacing check when only one of them is given)
  static def validate(p, cur)
    var o = {}
    if p.contains("lw")
      if type(p["lw"]) != "bool" return [nil, "lw must be true or false"] end
      o["lw"] = p["lw"]
    end
    for k : ["lw_space", "lw_hb"]
      if p.contains(k)
        var v = FerrarisLw.num(p[k], k)
        var l = FerrarisLw.LIMITS[k]
        if v == nil return [nil, format("%s must be a whole number of minutes from %i to %i", k, l[0], l[1])] end
        o[k] = v
      end
    end
    var sp = o.find("lw_space", cur != nil ? cur["lw_space"] : nil)
    var hb = o.find("lw_hb", cur != nil ? cur["lw_hb"] : nil)
    if sp != nil && hb != nil && hb < sp return [nil, "the heartbeat interval must not be shorter than the minimum spacing"] end
    return [o, nil]
  end

  ############################################################ payload
  # e with unit_wh = 10^e, 0..6; 7 if the unit is not a power of ten
  static def unit_exp(u)
    if type(u) != "int" && type(u) != "real" return 7 end
    var p = 1
    for e : 0 .. 6
      if u == p return e end
      p *= 10
    end
    return 7
  end

  # acc: ferraris.accepted() (list of {"value","time","corrected",...}); now: utc s or nil;
  # event: an accepted value changed; start: first uplink since start/join; sent: values of the
  # last uplink ([[value, corrected], ...] or nil). Returns bytes.
  static def encode(acc, unit_wh, now, event, start, sent)
    var n = size(acc)
    if n > FerrarisLw.MAX_REGS n = FerrarisLw.MAX_REGS end
    var b = bytes()
    b.add((FerrarisLw.VERSION << 4) | n, 1)
    b.add(FerrarisLw.unit_exp(unit_wh) | (event ? 0x08 : 0) | (start ? 0x10 : 0), 1)
    for i : 0 .. n - 1
      var r = acc[i]
      var v = r.find("value")
      var st = 0
      var cnt = 0
      var age = 0xFFFF
      if type(v) == "int" && v >= 0
        st = 0x01
        cnt = v & 0xFFFFFF
        if v > 0xFFFFFF st |= 0x08 end
        if r.find("corrected") == true st |= 0x02 end
        var t = r.find("time")
        if now != nil && type(t) == "int"
          var m = int(now - t) / 60
          age = m < 0 ? 0 : (m > 0xFFFE ? 0xFFFE : m)
        end
      end
      var was = (sent != nil && i < size(sent)) ? sent[i][0] : nil
      if v != was st |= 0x04 end
      b.add(cnt, -3)                # big endian
      b.add(age, -2)
      b.add(st, 1)
    end
    return b
  end

  # [[value, corrected], ...] of an accepted() list (what an event compares)
  static def values(acc)
    var l = []
    for r : acc l.push([r.find("value"), r.find("corrected") == true]) end
    return l
  end

  ############################################################ policy
  def init(set, now)
    self.set = set
    self.t0 = now
  end

  # c: {"busy": a read or picture is running, "acc" (accepted()), "ok" (the LoRaWAN app is there),
  #     "pending" (our last frame still waits in the LoRaWAN app)}
  # -> "start" (first uplink since start/join), "event", "heartbeat" or nil (nothing to do now).
  # Joins, the duty cycle and the radio are the LoRaWAN app's business: a send while it is not joined
  # makes it join.
  def decide(now, c)
    if !self.set["lw"] || !c.find("ok") return nil end
    if now - self.t0 < self.START_MS return nil end
    if c.find("busy") || c.find("pending") return nil end
    if self.read_end != nil && now - self.read_end < self.AFTER_READ_MS return nil end
    var acc = c.find("acc")
    if acc == nil return nil end
    if self.last_up == nil return "start" end
    var since = now - self.last_up
    if self.changed(acc) && since >= self.set["lw_space"] * 60000 return "event" end
    if since >= self.set["lw_hb"] * 60000 return "heartbeat" end
    return nil
  end

  # an accepted value (or its corrected flag) differs from the last uplink
  def changed(acc)
    var v = self.values(acc)
    if self.sent == nil return true end
    if size(v) != size(self.sent) return true end
    for i : 0 .. size(v) - 1
      if v[i][0] != self.sent[i][0] || v[i][1] != self.sent[i][1] return true end
    end
    return false
  end

  # build the uplink for decide()'s answer
  def payload(acc, unit_wh, now_utc)
    return self.encode(acc, unit_wh, now_utc, self.changed(acc) && self.sent != nil, self.last_up == nil, self.sent)
  end

  def uplink_sent(now, acc)
    self.last_up = now
    self.sent = self.values(acc)
  end

  # the node (re)joined: start again (first uplink at once)
  def joined()
    self.last_up = nil
    self.sent = nil
  end

  def read_done(now) self.read_end = now end

  # ms until decide() may have something to do for the spacing/heartbeat (for the status line)
  def next_in(now, acc)
    if self.last_up == nil return 0 end
    var hb = self.set["lw_hb"] * 60000 - (now - self.last_up)
    if acc != nil && self.changed(acc)
      var sp = self.set["lw_space"] * 60000 - (now - self.last_up)
      if sp < hb hb = sp end
    end
    return hb > 0 ? hb : 0
  end
end


# ---------------------------------------------------------------- device glue
class FerrarisLwApp
  static MIN_API = 1                        # global.lorawan interface this app needs
  static RETRY_MS = 30000                   # after a refused send ("not joined", "busy", ...) ask again this much later
  static HOLD = "ferraris"
  var f                                     # Ferraris instance
  var pol                                   # FerrarisLw policy
  var app                                   # the LoRaWAN app our handler is registered with (nil = none)
  var cb                                    # our event handler
  var pend                                  # our frame waiting in the LoRaWAN app: {"acc","kind","size"} (nil = none)
  var next_try                              # millis: no send before (after a refusal)
  var err                                   # last error text (nil = none)
  var ups, joins, last_up_utc, last_kind, last_size, last_fcnt
  var plaus_seen                            # plausibility instance a listener was added to
  var holding                               # we hold the LoRaWAN app's radio (a read or picture runs)

  def init(f)
    self.f = f
    self.ups = 0
    self.joins = 0
    self.pol = FerrarisLw(FerrarisLw.settings(f.cfg), tasmota.millis())
    self.cb = def (ev, info) self.on_event(ev, info) end
    tasmota.add_driver(self)
    tasmota.add_cmd("FerrarisLw", def (cmd, idx, payload) tasmota.resp_cmnd(json.dump({"FerrarisLw": self.status()})) end)
    tasmota.add_cmd("FerrarisLwSend", def (cmd, idx, payload) self.cmd_send() end)
  end

  # the LoRaWAN app -> [app or nil, state]: "ok", "missing" (not installed), "old" (API older than MIN_API)
  def lookup()
    import global
    import introspect
    var a = global.contains("lorawan") ? global.lorawan : nil
    if a == nil return [nil, "missing"] end
    var v = introspect.get(a, "api")
    if type(v) != "int" || v < self.MIN_API return [nil, "old"] end
    if a != self.app                        # first use, or the app was loaded again: register with this one
      if self.app != nil try self.app.remove_handler(self.cb) except .. end end
      self.app = a
      self.pend = nil
      a.on_event(self.cb)
    end
    return [a, "ok"]
  end

  static def app_text(s)
    if s == "missing" return "LoRaWAN app not installed (lorawan.tapp)" end
    if s == "old" return format("LoRaWAN app too old (needs API %i): update lorawan.tapp", FerrarisLwApp.MIN_API) end
    return nil
  end

  # settings changed (page, FerrarisSet, Revert)
  def apply()
    self.pol.set = FerrarisLw.settings(self.f.cfg)
    if !self.pol.set["lw"] self.busy_changed() end
  end

  def busy() return self.f.busy || size(self.f.holds) > 0 end

  # a read or picture started or ended: hold or release the radio of the LoRaWAN app (no frame of any app
  # goes out during a capture). The hold times out by itself after 60 s.
  def busy_changed()
    var b = self.pol.set["lw"] && self.busy()
    if b == self.holding && !b return end
    var a = self.lookup()[0]
    if a == nil self.holding = false return end
    if b a.hold(self.HOLD, 60000) else a.release(self.HOLD) end
    self.holding = b
  end

  def acc() return self.f.accepted() end

  def every_second() self.busy_changed() self.tick() end

  # a read has finished (or failed): look again AFTER_READ_MS later
  def read_done()
    var now = tasmota.millis()
    self.pol.read_done(now)
    self.busy_changed()
    if self.pol.set["lw"]
      tasmota.remove_timer("ferraris_lw")
      tasmota.set_timer(FerrarisLw.AFTER_READ_MS + 20, / -> self.tick(), "ferraris_lw")
    end
  end

  def kick() tasmota.set_timer(1000, / -> self.tick(), "ferraris_lw") end

  def on_event(ev, info)
    if ev == "joined"
      self.joins += 1
      self.pol.joined()
      self.next_try = nil
      self.kick()
    elif ev == "sent" && info.find("fport") == FerrarisLw.FPORT && self.pend != nil
      self.pol.uplink_sent(tasmota.millis(), self.pend["acc"])
      self.ups += 1
      self.last_up_utc = tasmota.rtc()["utc"]
      self.last_kind = self.pend["kind"]
      self.last_size = self.pend["size"]
      self.last_fcnt = info.find("fcnt")
      self.pend = nil
      self.err = nil
    elif ev == "send failed" && info.find("fport") == FerrarisLw.FPORT
      self.pend = nil
      self.err = "uplink not sent: " + str(info.find("reason"))
      self.next_try = tasmota.millis() + self.RETRY_MS
    end
  end

  def tick()
    if !self.pol.set["lw"] return end
    var now = tasmota.millis()
    if now - self.pol.t0 < FerrarisLw.START_MS return end
    if self.f.plaus == nil self.err = "the plausibility check is off" return end
    if self.f.plaus != self.plaus_seen
      self.plaus_seen = self.f.plaus
      self.f.plaus.add_listener(def (i, reg) self.kick() end)
    end
    var l = self.lookup()
    var a = l[0]
    if a == nil self.err = self.app_text(l[1]) return end
    if self.next_try != nil && now - self.next_try < 0 return end
    var c = {"busy": self.busy(), "acc": self.acc(), "ok": true, "pending": self.pend != nil}
    var d = self.pol.decide(now, c)
    if d == nil return end
    self.send(a, d, c["acc"])
  end

  # build and hand one uplink to the LoRaWAN app -> nil or the reason it refused
  def send(a, kind, acc)
    var p = self.pol.payload(acc, self.f.plaus.set["unit_wh"], self.f.now_utc())
    var e = a.send(FerrarisLw.FPORT, p)
    if e != nil
      self.err = e == "not joined" ? "LoRaWAN not joined yet (the LoRaWAN app joins now)" : "LoRaWAN: " + e
      self.next_try = tasmota.millis() + self.RETRY_MS
      return e
    end
    self.pend = {"acc": acc, "kind": kind, "size": size(p)}
    self.next_try = nil
    self.err = nil
    return nil
  end

  # FerrarisLwSend: one uplink now (accepted values; the LoRaWAN app's duty cycle and holds still apply, the spacing not)
  def cmd_send()
    var l = self.lookup()
    if l[0] == nil return tasmota.resp_cmnd(json.dump({"FerrarisLwSend": self.app_text(l[1])})) end
    if !self.pol.set["lw"] || self.f.plaus == nil return tasmota.resp_cmnd(json.dump({"FerrarisLwSend": "LoRaWAN off or plausibility check off"})) end
    if self.busy() return tasmota.resp_cmnd(json.dump({"FerrarisLwSend": "busy"})) end
    var e = self.send(l[0], "manual", self.acc())
    tasmota.resp_cmnd(json.dump({"FerrarisLwSend": e == nil ? "queued" : e}))
  end

  # status for the page and FerrarisLw (no keys)
  def status()
    var s = self.pol.set
    var l = self.lookup()
    var a = l[0]
    var o = {"on": s["lw"], "space": s["lw_space"], "hb": s["lw_hb"], "avail": self.f.plaus != nil,
             "app": l[1], "page": "/lorawan", "err": self.err, "ups": self.ups, "joins": self.joins,
             "last_up": self.last_up_utc, "last_kind": self.last_kind, "last_size": self.last_size,
             "last_fcnt": self.last_fcnt, "queued": self.pend != nil, "joined": false}
    if a != nil
      var st = a.status()
      o["app_on"] = st.find("on")
      o["keys"] = st.find("keys")
      o["deveui"] = st.find("deveui")
      o["joined"] = st.find("joined") == true
      o["joining"] = st.find("joining") == true
      o["devaddr"] = st.find("devaddr")
      o["fcnt"] = st.find("fcnt")
      o["app_err"] = st.find("err")
      if s["lw"] && self.f.plaus != nil && o["joined"]
        o["next_s"] = self.pol.next_in(tasmota.millis(), self.acc()) / 1000
      end
    elif s["lw"]
      o["err"] = self.app_text(l[1])
    end
    return o
  end
end

return FerrarisLw
