# ferraris_lw.be -- optional LoRaWAN uplink of the ACCEPTED readings (plausibility check)
#
# Two classes:
#   FerrarisLw     pure Berry (no tasmota/file calls): settings, payload encoder, send policy.
#                  Time is passed in, so it runs in the host tests (test/berry/test_lw.be).
#   FerrarisLwApp  the glue on the device: loads lorawan_node.be (OTAA class A node on Tasmota's
#                  raw LoRa driver) when LoRaWAN is on, asks the policy every second and after
#                  each read, sends, keeps the status for the page; the write-only key route.
#
# Only accepted values (ferraris.accepted()) are ever sent, never raw reads. Without the
# plausibility check there are no accepted values, so LoRaWAN is unavailable then.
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
  static JOIN_BACKOFF = [60, 120, 300, 600, 1800, 3600]              # s after the n-th join request
  static AFTER_READ_MS = 500        # send this long after a read has finished
  static START_MS = 20000           # nothing before this long after the app started (TFL loads at 8 s)

  var set                           # effective settings
  var last_up                       # millis of the last uplink (nil = none since start/join)
  var sent                          # [[value, corrected], ...] of the last uplink (nil = none)
  var join_n, next_join             # join requests since the last success; millis of the next allowed one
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
    self.join_n = 0
  end

  # c: {"busy": a read or picture is running, "joined", "joining", "tx_wait" (ms), "acc" (accepted()), "ok" (keys + radio fine)}
  # -> "join", "start" (first uplink since start/join), "event", "heartbeat" or nil (nothing to do now)
  def decide(now, c)
    if !self.set["lw"] || !c.find("ok") return nil end
    if now - self.t0 < self.START_MS return nil end
    if c.find("busy") return nil end
    if self.read_end != nil && now - self.read_end < self.AFTER_READ_MS return nil end
    if c.find("tx_wait", 0) > 0 return nil end
    if !c.find("joined")
      if c.find("joining") return nil end
      if self.next_join != nil && now - self.next_join < 0 return nil end
      return "join"
    end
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

  # a Join Request went out: the next one only after the back-off
  def join_sent(now)
    var b = self.JOIN_BACKOFF
    var s = b[self.join_n < size(b) ? self.join_n : size(b) - 1]
    self.join_n += 1
    self.next_join = now + s * 1000
  end

  # joined: start again (first uplink at once, back-off reset)
  def joined()
    self.join_n = 0
    self.next_join = nil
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
  static KEYS = "/lorawan_keys.json"        # the node's own key file (never in ferraris.json)
  static NODE = "lorawan_node.be"
  static FREQ = [433.1, 434.7]              # MHz as the driver shows it (1 decimal) = 433.05-434.79 band
  static MAX_DBM = 10
  var f                                     # Ferraris instance
  var pol                                   # FerrarisLw policy
  var node                                  # lorawan_node instance (nil = not loaded)
  var deveui                                # DevEUI from the key file (not secret), nil = no keys
  var err                                   # last error text (nil = none)
  var ups, joins, last_up_utc, last_kind, last_size
  var plaus_seen                            # plausibility instance a listener was added to
  var load_failed                           # don't retry loading the node until the keys change

  def init(f)
    self.f = f
    self.ups = 0
    self.joins = 0
    self.pol = FerrarisLw(FerrarisLw.settings(f.cfg), tasmota.millis())
    self.read_keys()
    tasmota.add_driver(self)
    tasmota.add_cmd("FerrarisLw", def (cmd, idx, payload) tasmota.resp_cmnd(json.dump({"FerrarisLw": self.status()})) end)
    tasmota.add_cmd("FerrarisLwSend", def (cmd, idx, payload) self.cmd_send() end)
  end

  # settings changed (page, FerrarisSet, Revert)
  def apply()
    var was = self.pol.set["lw"]
    self.pol.set = FerrarisLw.settings(self.f.cfg)
    if was && !self.pol.set["lw"] self.unload() end
  end

  def unload()
    if self.node != nil
      self.node.stop()
      self.node.on_join = nil
      self.node = nil
      log("FER: LoRaWAN off", 2)
    end
  end

  # DevEUI of the key file, nil if there is none (the AppKey stays in the file)
  def read_keys()
    self.deveui = nil
    var m = self.f.read_json(self.KEYS)
    if m != nil && type(m.find("DevEUI")) == "string" && size(m["DevEUI"]) == 16 && type(m.find("AppKey")) == "string" && size(m["AppKey"]) == 32
      self.deveui = m["DevEUI"]
    end
  end

  # radio inside 433.05-434.79 MHz and at most 10 dBm (the driver shows the frequency with 1 decimal)
  def radio_ok()
    var r = tasmota.cmd("LoRaConfig", true)
    var c = r != nil ? r.find("LoRaConfig") : nil
    if c == nil return "no LoRa radio (LoRaConfig)" end
    var fr = c.find("Frequency")
    if isinstance(fr, list) fr = fr[0] end
    var p = c.find("OutputPower")
    if type(fr) != "real" && type(fr) != "int" return "LoRaConfig shows no frequency" end
    if fr < self.FREQ[0] || fr > self.FREQ[1] return format("radio at %.1f MHz, outside 433.05-434.79 MHz: not sending", fr) end
    if type(p) != "int" || p > self.MAX_DBM return format("radio power %s dBm, more than %i dBm: not sending", str(p), self.MAX_DBM) end
    return nil
  end

  def busy() return self.f.busy || size(self.f.holds) > 0 end

  def acc() return self.f.accepted() end

  def every_second() self.tick() end

  # a read has finished (or failed): look again AFTER_READ_MS later
  def read_done()
    var now = tasmota.millis()
    self.pol.read_done(now)
    if self.pol.set["lw"]
      tasmota.remove_timer("ferraris_lw")
      tasmota.set_timer(FerrarisLw.AFTER_READ_MS + 20, / -> self.tick(), "ferraris_lw")
    end
  end

  def kick() tasmota.set_timer(1000, / -> self.tick(), "ferraris_lw") end

  def tick()
    if !self.pol.set["lw"] return end
    var now = tasmota.millis()
    if now - self.pol.t0 < FerrarisLw.START_MS return end
    if self.f.plaus == nil self.err = "the plausibility check is off" return end
    if self.f.plaus != self.plaus_seen
      self.plaus_seen = self.f.plaus
      self.f.plaus.add_listener(def (i, reg) self.kick() end)
    end
    if self.deveui == nil self.err = "no keys" return end
    if self.busy() return end
    if self.node == nil
      if self.load_failed return end
      self.load()                       # the node checks its own radio settings before its LoRaConfig
      return                            # first decision in the next tick
    end
    var c = {"busy": false, "joined": self.node.joined(), "joining": self.node.joining != nil,
             "tx_wait": self.node.tx_wait(), "acc": self.acc(), "ok": self.node.err == nil}
    var d = self.pol.decide(now, c)
    if d == nil return end
    var e = self.radio_ok()
    if e != nil self.err = e return end
    if d == "join"
      self.node.join()
      self.pol.join_sent(now)
      self.err = nil
      return
    end
    var a = c["acc"]
    var p = self.pol.payload(a, self.f.plaus.set["unit_wh"], self.f.now_utc())
    e = self.node.uplink(FerrarisLw.FPORT, p)
    if e != nil self.err = "uplink: " + e return end
    self.pol.uplink_sent(now, a)
    self.ups += 1
    self.last_up_utc = tasmota.rtc()["utc"]
    self.last_kind = d
    self.last_size = size(p)
    self.err = nil
  end

  def load()
    import global
    try
      self.node = compile(self.f.file(self.NODE), "file")()
    except .. as e, m
      self.err = "cannot load " + self.NODE + ": " + str(m)
      self.load_failed = true
      self.node = nil
      return
    end
    if self.node.err != nil
      self.err = self.node.err
      self.node.stop()
      self.node = nil
      self.load_failed = true
      return
    end
    self.node.retry = false             # joins are timed by the policy (back-off up to 1 h)
    self.node.on_join = def ()
      self.joins += 1
      self.pol.joined()
      self.kick()
    end
    if self.node.joined() log("FER: LoRaWAN session restored, no join needed", 2) end
    self.err = nil
  end

  # FerrarisLwSend: one uplink now (accepted values; duty cycle and busy still apply, spacing not)
  def cmd_send()
    if !self.pol.set["lw"] || self.node == nil || !self.node.joined() return tasmota.resp_cmnd(json.dump({"FerrarisLwSend": "not joined or LoRaWAN off"})) end
    if self.busy() return tasmota.resp_cmnd(json.dump({"FerrarisLwSend": "busy"})) end
    var e = self.radio_ok()
    if e != nil return tasmota.resp_cmnd(json.dump({"FerrarisLwSend": e})) end
    var a = self.acc()
    var p = self.pol.payload(a, self.f.plaus.set["unit_wh"], self.f.now_utc())
    e = self.node.uplink(FerrarisLw.FPORT, p)
    if e == nil
      self.pol.uplink_sent(tasmota.millis(), a)
      self.ups += 1
      self.last_up_utc = tasmota.rtc()["utc"]
      self.last_kind = "manual"
      self.last_size = size(p)
    end
    tasmota.resp_cmnd(json.dump({"FerrarisLwSend": e == nil ? p.tohex() : e}))
  end

  # write-only: new keys from the page (POST /fer_lw_keys). Returns nil or an error text.
  # The keys are never logged, returned or kept in ferraris.json.
  def set_keys(p)
    import string
    var o = {}
    for k : [["deveui", "DevEUI", 16], ["joineui", "JoinEUI", 16], ["appkey", "AppKey", 32]]
      var v = p.find(k[0])
      if type(v) != "string" return k[1] + " is missing" end
      v = string.toupper(string.replace(string.replace(v, " ", ""), ":", ""))
      if size(v) != k[2] return format("%s must be %i hex digits", k[1], k[2]) end
      for j : 0 .. size(v) - 1
        if string.find("0123456789ABCDEF", v[j]) < 0 return k[1] + " must be hex digits (0-9, A-F)" end
      end
      o[k[1]] = v
    end
    if o["DevEUI"] == "0000000000000000" return "DevEUI must not be all zeros" end
    if o["AppKey"] == "00000000000000000000000000000000" return "AppKey must not be all zeros" end
    try
      var fh = open(self.KEYS, "w")
      fh.write(json.dump(o))
      fh.close()
    except .. as e, m
      return "cannot write the key file"
    end
    o = nil
    self.read_keys()
    self.load_failed = false
    if self.node != nil                 # new identity: forget the session, join again
      self.node.err = self.node.load_keys()
      self.node.forget()
      self.node.joining = nil
      self.pol.joined()
      self.pol.next_join = nil
      self.pol.join_n = 0
    end
    log("FER: LoRaWAN keys saved (DevEUI " + str(self.deveui) + ")", 2)
    return nil
  end

  # status for the page and FerrarisLw (no keys, no session keys)
  def status()
    var s = self.pol.set
    var o = {"on": s["lw"], "space": s["lw_space"], "hb": s["lw_hb"], "avail": self.f.plaus != nil,
             "keys": self.deveui != nil, "deveui": self.deveui, "joined": false, "err": self.err,
             "ups": self.ups, "joins": self.joins, "last_up": self.last_up_utc, "last_kind": self.last_kind,
             "last_size": self.last_size, "loaded": self.node != nil}
    var n = self.node
    if n != nil
      o["joined"] = n.joined()
      o["joining"] = n.joining != nil
      if n.joined()
        o["devaddr"] = format("%08X", n.st["devaddr"])
        o["fcnt"] = n.st["fcnt"]
      end
      o["tx"] = n.stats["tx"]
      o["airtime_ms"] = n.stats["airtime_ms"]
      o["rx"] = n.stats["rx"]
      if n.stats.find("rssi") != nil o["rssi"] = n.stats["rssi"] o["snr"] = n.stats["snr"] end
      if s["lw"] && self.f.plaus != nil
        var now = tasmota.millis()
        o["next_s"] = n.joined() ? self.pol.next_in(now, self.acc()) / 1000 :
                      (self.pol.next_join != nil && self.pol.next_join - now > 0 ? (self.pol.next_join - now) / 1000 : 0)
      end
      if n.err != nil && self.err == nil o["err"] = n.err end
    end
    return o
  end
end

return FerrarisLw
