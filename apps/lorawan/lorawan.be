# lorawan.be -- the LoRaWAN app: one OTAA class A node on Tasmota's LoRa driver, shared by other apps
#
# Owns the radio, the keys (/lorawan_keys.json), the session and frame counter (/lorawan_state.json),
# joins with back-off, queues uplinks (one per FPort, fair between ports), keeps the duty cycle and
# refuses to transmit outside the region's band or power: EU433 (default; single channel, e.g. a
# Tasmota LoRaWAN bridge) 433.05-434.79 MHz, 10 dBm, 10 %; EU868 (e.g. TTN) 867.0-868.6 MHz, 14 dBm, 1 %. Other apps use it through
# global.lorawan (API below, README "API"); they must look it up when they use it, never at load
# time: Tasmota loads the .tapp files in directory order, so this app may load after them, or not at all.
#
# Nothing transmits because this file is installed: the app is off until it is switched on
# (LwEnable 1 or the page), and keys are set. When on, it sets the radio once (LoRaConfig sends one
# empty frame), and joins only when a consumer wants to send (send() while not joined) or the user
# asks (LwJoin, Join button). A stored session is reused without a join.
#
# API (global.lorawan, api = 1):
#   api                      interface version (int); consumers check it
#   ready()                  true: on, keys set, radio inside the limits, joined
#   status()                 map for pages/commands (no keys, session keys only as sha256 prefixes)
#   send(fport, payload, opts)  -> nil = queued, else the reason: "off", "no keys", "radio outside
#                            limits", "not joined" (a join starts), "busy" (joining), "bad port",
#                            "too long", and with opts {"now":true} also "duty cycle" / "held".
#                            One frame per FPort waits; a newer one replaces it. opts {"ttl":s}:
#                            drop it ("send failed", "expired") if it could not go out within s seconds.
#   next_tx_ms()             ms until the duty cycle allows the next frame (0 = now)
#   on_downlink(fport, cb)   cb(fport, payload, info) for data downlinks on fport (nil = every port)
#   on_event(cb)             cb(event, info): "joined" {devaddr}, "join failed" {reason, retry_s},
#                            "sent" {fport, fcnt, size, airtime_ms}, "send failed" {fport, reason}
#   remove_handler(cb)       removes cb from both lists
#   hold(name, ms) / release(name)  no frame (and no Join Request) goes out while any hold is active;
#                            a hold ends by itself after ms (default 60 s, at most 10 min)

import global
import json
import string

class LoRaWanApp
  static API = 1
  static JOIN_BACKOFF = {"EU433": [60, 120, 300, 600, 1800, 3600],   # s after the n-th Join Request without answer
                         "EU868": [180, 300, 600, 1800, 3600]}       # SF12 Join Request: 1.5 s on air
  static JOIN_MAX = {"EU868": 8}        # stop after this many unanswered Join Requests in a row (LwJoin starts again)
  static HOLD_MS = 60000
  static HOLD_MAX_MS = 600000
  static HOUR = 3600000
  var api
  var wd                                # where the app's files are (tapp or "/")
  var node                              # lorawan_node
  var queue                             # fport -> {"p": bytes, "t": millis, "ttl": ms or nil}
  var served                            # fport -> millis of its last uplink (fairness)
  var holds                             # name -> millis when the hold ends
  var ev_cbs, dn_cbs                    # [cb], [[fport or nil, cb]]
  var want_join                         # a consumer or the user asked for a join
  var join_n, next_join                 # Join Requests without answer; millis of the next allowed one
  var join_stop                         # JOIN_MAX unanswered: no more joins until LwJoin / Join now / restart
  var started                           # the radio was set since boot / since switched on
  var last_up                           # {"utc","fport","fcnt","size","airtime_ms"}
  var err                               # last error text (nil = none)
  var air                               # [[millis, ms on air]] of the last hour
  var frames                            # frames sent since boot, incl. the empty LoRaConfig frames

  def init(wd)
    self.api = self.API
    self.wd = wd != nil ? wd : ""
    self.queue = {}
    self.served = {}
    self.holds = {}
    self.ev_cbs = []
    self.dn_cbs = []
    self.want_join = false
    self.join_n = 0
    self.started = false
    self.air = []
    self.frames = 0
    var N = compile((size(self.wd) > 0 ? self.wd : "/") + "lorawan_node.be", "file")()
    self.node = N()
    self.node.on_join = def () self.on_joined() end
    self.node.on_join_fail = def () self.on_join_failed() end
    self.node.on_down = def (fport, pl, info) self.downlink(fport, pl, info) end
    self.add_cmds()
    if self.on() self.start() end
  end

  # ---------------------------------------------------------------- on/off, radio
  def on() return self.node.st.find("on") == true end

  # switch the app on or off (saved in /lorawan_state.json) -> nil or the reason it stays off
  def set_on(b)
    if b == self.on() && (b == self.started) return nil end
    self.node.st["on"] = b
    self.node.save()
    if b return self.start() end
    self.stop("off")
    log("LWA: off", 2)
    return nil
  end

  def start()
    if self.node.err != nil self.err = "no keys" return self.err end
    var e = self.node.radio_err(self.node.radio())
    if e != nil self.err = "radio outside limits: " + e return self.err end
    if !self.node.start() self.err = "radio refused" return self.err end
    self.started = true
    if !self.node.st.find("retune") self.frames += 1 end   # LoRaConfig: one empty frame (stock firmware)
    self.err = nil
    log("LWA: on" + (self.node.joined() ? f", session restored (DevAddr {self.node.st['devaddr']:08X}, FCnt {self.node.st['fcnt']})" : ", not joined"), 2)
    self.kick(100)
    return nil
  end

  def stop(reason)
    self.node.stop()
    self.started = false
    self.want_join = false
    tasmota.remove_timer("lw_pump")
    self.drop_all(reason)
  end

  # radio as the driver reports it: nil if inside the band and power limit, else the reason
  def driver_err()
    var r = tasmota.cmd("LoRaConfig", true)
    var c = r != nil ? r.find("LoRaConfig") : nil
    if c == nil return "no LoRa radio (LoRaConfig)" end
    var fr = c.find("Frequency")
    if isinstance(fr, list) fr = fr[0] end
    var p = c.find("OutputPower")
    var g = self.node.reg()
    if type(fr) != "real" && type(fr) != "int" return "LoRaConfig shows no frequency" end
    if fr < g["shown"][0] || fr > g["shown"][1] return format("radio at %.1f MHz, outside %.2f-%.2f MHz", fr, g["band"][0], g["band"][1]) end
    if type(p) != "int" || p > g["dbm"] return format("radio power %s dBm, above %i dBm", str(p), g["dbm"]) end
    return nil
  end

  # ---------------------------------------------------------------- API
  def ready()
    return self.on() && self.started && self.node.err == nil && self.node.radio_err(self.node.radio()) == nil && self.node.joined()
  end

  def next_tx_ms() return self.node.tx_wait() end

  # nil if a frame may be queued now, else the reason (does not look at holds or the duty cycle)
  def refusal()
    if !self.on() return "off" end
    if self.node.err != nil return "no keys" end
    if self.node.radio_err(self.node.radio()) != nil return "radio outside limits" end
    if !self.started return "off" end
    if self.node.joining != nil return "busy" end
    if !self.node.joined() return "not joined" end
    return nil
  end

  static def max_len(sf) return sf >= 10 ? 51 : (sf == 9 ? 115 : 222) end     # EU433 FRMPayload N, no FOpts

  def send(fport, payload, opts)
    if type(fport) != "int" || fport < 1 || fport > 223 return "bad port" end
    if !isinstance(payload, bytes) return "payload must be bytes" end
    if size(payload) > self.max_len(self.node.radio()["SpreadingFactor"]) return "too long" end
    var e = self.refusal()
    if e == "not joined" self.ask_join() end
    if e != nil return e end
    var now = tasmota.millis()
    if opts != nil && opts.find("now") == true
      if self.held(now) return "held" end
      if self.node.tx_wait() > 0 return "duty cycle" end
      for p : self.queue.keys() if p != fport return "busy" end end
    end
    var ttl = opts != nil ? opts.find("ttl") : nil
    self.queue[fport] = {"p": payload.copy(), "t": now, "ttl": (type(ttl) == "int" || type(ttl) == "real") && ttl > 0 ? int(ttl * 1000) : nil}
    self.kick(20)
    return nil
  end

  def on_event(cb) if self.ev_cbs.find(cb) == nil self.ev_cbs.push(cb) end end
  def on_downlink(fport, cb) self.dn_cbs.push([fport, cb]) end
  def remove_handler(cb)
    var i = self.ev_cbs.find(cb)
    if i != nil self.ev_cbs.remove(i) end
    i = 0
    while i < size(self.dn_cbs)
      if self.dn_cbs[i][1] == cb self.dn_cbs.remove(i) else i += 1 end
    end
  end

  def hold(name, ms)
    if type(ms) != "int" || ms <= 0 ms = self.HOLD_MS end
    if ms > self.HOLD_MAX_MS ms = self.HOLD_MAX_MS end
    self.holds[str(name)] = tasmota.millis() + ms
  end

  def release(name)
    name = str(name)
    if self.holds.contains(name)
      self.holds.remove(name)
      if size(self.queue) > 0 || self.want_join self.kick(20) end
    end
  end

  # a hold is active (expired ones are dropped here)
  def held(now)
    for n : self.holds.keys()
      if now - self.holds[n] >= 0
        self.holds.remove(n)
        log(f"LWA: hold '{n}' timed out", 2)
        return self.held(now)
      end
    end
    return size(self.holds) > 0
  end

  # ---------------------------------------------------------------- events
  def emit(ev, info)
    for cb : self.ev_cbs.copy()
      try cb(ev, info) except .. as e, m log(f"LWA: event handler: {e} {m}", 2) end
    end
  end

  def downlink(fport, pl, info)
    for h : self.dn_cbs.copy()
      if h[0] == nil || h[0] == fport
        try h[1](fport, pl, info) except .. as e, m log(f"LWA: downlink handler: {e} {m}", 2) end
      end
    end
  end

  def drop_all(reason)
    var ports = self.queue.keys()
    var l = []
    for p : ports l.push(p) end
    for p : l
      self.queue.remove(p)
      self.emit("send failed", {"fport": p, "reason": reason})
    end
  end

  # ---------------------------------------------------------------- join
  def ask_join()
    if self.want_join || self.join_stop return end
    self.want_join = true
    self.kick(20)
  end

  def on_joined()
    self.join_n = 0
    self.join_stop = false
    self.next_join = nil
    self.want_join = false
    self.err = nil
    self.emit("joined", {"devaddr": format("%08X", self.node.st["devaddr"])})
    self.kick(20)
  end

  def on_join_failed()
    var s = self.next_join != nil ? (self.next_join - tasmota.millis()) / 1000 : 0
    var mx = self.JOIN_MAX.find(self.node.region())
    if mx != nil && self.join_n >= mx
      self.want_join = false
      self.join_stop = true
      self.err = format("%i Join Requests unanswered: stopped (LwJoin to try again)", self.join_n)
      log("LWA: " + self.err, 2)
      self.emit("join failed", {"reason": "no Join Accept", "retry_s": nil, "stopped": true})
      return
    end
    self.err = "no Join Accept"
    self.emit("join failed", {"reason": "no Join Accept", "retry_s": s > 0 ? s : 0})
  end

  def try_join(now)
    if self.next_join != nil && now - self.next_join < 0 return end
    var w = self.node.tx_wait()
    if w > 0 self.kick(w + 20) return end
    self.node.prepare(true)                          # EU868 with retune: one of the join channels
    var e = self.driver_err()
    if e != nil self.err = e return end
    self.node.join()
    if self.node.joining == nil return end           # duty cycle: the node sets its own timer
    var b = self.JOIN_BACKOFF[self.node.region()]
    self.next_join = now + b[self.join_n < size(b) ? self.join_n : size(b) - 1] * 1000
    self.join_n += 1
    self.frames += 1
    self.air_add(now, self.node.last_air != nil ? self.node.last_air : self.node.airtime(23))
  end

  # user: forget the session and join at once (no back-off)
  def join_now()
    var e = self.refusal()
    if e != nil && e != "not joined" && e != "busy" return e end
    self.forget()
    self.node.joining = nil
    self.join_n = 0
    self.join_stop = false
    self.next_join = nil
    self.want_join = true
    self.pump()
    return nil
  end

  def forget()
    self.node.forget()
    self.want_join = false
    self.drop_all("not joined")
  end

  # ---------------------------------------------------------------- sending
  def kick(ms) tasmota.set_timer(ms, / -> self.pump(), "lw_pump") end

  def every_second() self.pump() end

  def air_add(now, ms)
    self.air.push([now, ms])
    while size(self.air) > 0 && now - self.air[0][0] > self.HOUR self.air.remove(0) end
  end

  def air_hour(now)
    var t = 0
    for a : self.air if now - a[0] <= self.HOUR t += a[1] end end
    return t
  end

  # the queued port to serve next: the one served longest ago, then the oldest frame
  def pick()
    var best = nil
    for p : self.queue.keys()
      if best == nil
        best = p
      else
        var sp = self.served.find(p, -1)
        var sb = self.served.find(best, -1)
        if (sp < sb) || (sp == sb && self.queue[p]["t"] < self.queue[best]["t"]) best = p end
      end
    end
    return best
  end

  def pump()
    if !self.started return end
    var now = tasmota.millis()
    for p : self.queue.keys()
      var q = self.queue[p]
      if q["ttl"] != nil && now - q["t"] > q["ttl"]
        self.queue.remove(p)
        self.emit("send failed", {"fport": p, "reason": "expired"})
        return self.pump()
      end
    end
    if self.held(now) return end
    if self.node.joining != nil return end
    if !self.node.joined()
      if size(self.queue) > 0 self.drop_all("not joined") end
      if self.want_join self.try_join(now) end
      return
    end
    if size(self.queue) == 0 return end
    var w = self.node.tx_wait()
    if w > 0 self.kick(w + 20) return end
    self.node.prepare(false)                         # EU868 with retune: an enabled channel
    var e = self.driver_err()
    if e != nil
      self.err = e
      self.drop_all("radio outside limits")
      return
    end
    var p = self.pick()
    var q = self.queue[p]
    var fc = self.node.st["fcnt"]
    e = self.node.uplink(p, q["p"])
    self.queue.remove(p)
    if e != nil
      self.err = "uplink: " + e
      self.emit("send failed", {"fport": p, "reason": e})
      return
    end
    var t = self.node.last_air
    self.served[p] = now
    self.frames += 1
    self.air_add(now, t)
    self.last_up = {"utc": tasmota.rtc()["utc"], "fport": p, "fcnt": fc, "size": size(q["p"]), "airtime_ms": t}
    self.err = nil
    self.emit("sent", {"fport": p, "fcnt": fc, "size": size(q["p"]), "airtime_ms": t})
    if size(self.queue) > 0 self.kick(self.node.tx_wait() + 20) end
  end

  # ---------------------------------------------------------------- keys (write-only)
  # p: {"deveui","joineui","appkey"} (hex, spaces/colons allowed) -> nil or an error text.
  # The keys are never logged or returned. The same keys again keep the session; new ones forget it.
  def set_keys(p)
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
    var n = self.node
    var same = n.err == nil && n.deveui == n.rev(bytes(o["DevEUI"])) && n.joineui == n.rev(bytes(o["JoinEUI"])) && n.appkey == bytes(o["AppKey"])
    try
      var fh = open(n.KEYS, "w")
      fh.write(json.dump(o))
      fh.close()
    except .. as e, m
      return "cannot write the key file"
    end
    o = nil
    n.err = n.load_keys()
    if n.err != nil return "cannot read the key file back" end
    if same
      log("LWA: keys saved (DevEUI " + n.rev(n.deveui).tohex() + ", unchanged: session kept)", 2)
    else
      n.forget()
      n.joining = nil
      self.join_n = 0
      self.join_stop = false
      self.next_join = nil
      self.drop_all("not joined")
      log("LWA: keys saved (DevEUI " + n.rev(n.deveui).tohex() + "), session forgotten", 2)
    end
    if self.on() && !self.started self.start() end
    return nil
  end

  # ---------------------------------------------------------------- status (no keys)
  def status()
    var n = self.node
    var now = tasmota.millis()
    var r = n.radio()
    var hl = []
    self.held(now)
    for k : self.holds.keys() hl.push(k) end
    var ql = []
    for k : self.queue.keys() ql.push(k) end
    var s = {"api": self.API, "on": self.on(), "started": self.started, "keys": n.err == nil,
             "deveui": n.deveui != nil ? n.rev(n.deveui).tohex() : nil, "joined": n.joined(), "joining": n.joining != nil,
             "ready": self.ready(), "next_tx_ms": n.tx_wait(), "holds": hl, "queue": ql, "last_up": self.last_up,
             "err": self.err, "radio": r, "radio_ok": n.radio_err(r) == nil, "frames": self.frames,
             "airtime_ms": n.stats["airtime_ms"], "airtime_1h_ms": self.air_hour(now), "tx": n.stats["tx"],
             "rx": n.stats["rx"], "down": n.stats["down"], "join_req": n.stats["join_req"], "want_join": self.want_join,
             "region": n.region(), "limits": n.limits(), "duty_pct": 100.0 / n.dc(), "retune": n.st.find("retune") == true,
             "rx_opt": n.st.find("rx", 0), "cfg_frames": n.stats["cfg_frames"], "mac": n.stats["mac"], "mac_ans": n.stats["mac_ans"],
             "join_n": self.join_n, "join_stop": self.join_stop == true}
    if n.stats.find("rssi") != nil s["rssi"] = n.stats["rssi"] s["snr"] = n.stats["snr"] end
    if self.next_join != nil && !n.joined()
      var j = (self.next_join - now) / 1000
      s["next_join_s"] = j > 0 ? j : 0
    end
    if n.joined()
      s["devaddr"] = format("%08X", n.st["devaddr"])
      s["fcnt"] = n.st["fcnt"]
      s["joined_utc"] = n.st.find("joined")
      s["nwkskey_sha"] = n.hash8(bytes(n.st["nwkskey"]))
      s["appskey_sha"] = n.hash8(bytes(n.st["appskey"]))
      s["session"] = n.mac_status()
    end
    if n.stats.find("rx_window") != nil s["rx_window"] = n.stats["rx_window"] end
    return s
  end

  # ---------------------------------------------------------------- commands
  def resp(cmd, o) var m = {} m[cmd] = o tasmota.resp_cmnd(json.dump(m)) end

  def add_cmds()
    tasmota.add_cmd("LwNode", def (cmd, idx, payload) self.resp("LwNode", self.status()) end)
    tasmota.add_cmd("LwEnable", def (cmd, idx, payload)
      var e = nil
      var a = string.tolower(str(payload))
      if a == "1" || a == "on" e = self.set_on(true)
      elif a == "0" || a == "off" e = self.set_on(false)
      end
      self.resp("LwEnable", e != nil ? e : (self.on() ? "ON" : "OFF"))
    end)
    tasmota.add_cmd("LwJoin", def (cmd, idx, payload)
      var e = self.join_now()
      self.resp("LwJoin", e != nil ? e : "started")
    end)
    tasmota.add_cmd("LwForget", def (cmd, idx, payload) self.forget() self.resp("LwForget", "done") end)
    tasmota.add_cmd("LwRadio", def (cmd, idx, payload, payload_json) self.cmd_radio(payload_json) end)
    tasmota.add_cmd("LwSelfTest", def (cmd, idx, payload) self.resp("LwSelfTest", self.node.selftest()) end)
    tasmota.add_cmd("LwRegion", def (cmd, idx, payload) self.cmd_region(string.toupper(str(payload))) end)
    tasmota.add_cmd("LwRetune", def (cmd, idx, payload)
      var n = self.node
      if payload == "1" || payload == "0"
        n.st["retune"] = payload == "1"
        n.save()
      end
      self.resp("LwRetune", n.st.find("retune") == true ? 1 : 0)
    end)
    tasmota.add_cmd("LwRx", def (cmd, idx, payload)
      var n = self.node
      if payload == "0" || payload == "1" || payload == "2"
        n.st["rx"] = int(payload)
        n.save()
      end
      self.resp("LwRx", n.st.find("rx", 0))
    end)
  end

  # LwRegion [EU433|EU868]: another region is another network: the session and the radio overrides are
  # forgotten (DevNonce kept); when on, the radio is set to the new region at once
  def cmd_region(r)
    var n = self.node
    if r != "" && r != n.region()
      if !n.REGIONS.contains(r) return self.resp("LwRegion", "refused: EU433 or EU868") end
      n.st["region"] = r
      if n.st.contains("radio") n.st.remove("radio") end
      self.forget()
      n.joining = nil
      self.join_n = 0
      self.join_stop = false
      self.next_join = nil
      if self.started
        n.apply_radio()
        if !n.st.find("retune") self.frames += 1 end
      end
      log("LWA: region " + r + ", session forgotten", 2)
    end
    self.resp("LwRegion", {"Region": n.region(), "Limits": n.limits(), "Radio": n.radio()})
  end

  # LwRadio [{"OutputPower":5}]: radio overrides within the region's band and power, saved; applied when on
  def cmd_radio(pj)
    var n = self.node
    if isinstance(pj, map)
      var o = {}
      var o0 = n.st.find("radio", {})
      for k : o0.keys() o[k] = o0[k] end
      for k : pj.keys() o[k] = pj[k] end
      var r = n.defaults()
      for k : o.keys() r[k] = o[k] end
      var e = n.radio_err(r)
      if e != nil return self.resp("LwRadio", "refused: " + e) end
      n.st["radio"] = o
      n.save()
      if self.started
        n.apply_radio()
        if !n.st.find("retune") self.frames += 1 end
      end
    end
    self.resp("LwRadio", n.radio())
  end
end

# ---------------------------------------------------------------- start
do
  if global.contains("lorawan") && global.lorawan != nil       # a second load replaces the first
    try global.lorawan.stop("reloaded") except .. end
    try tasmota.remove_driver(global.lorawan) except .. end
  end
  global.lorawan = LoRaWanApp(tasmota.wd)
  tasmota.add_driver(global.lorawan)
end

return global.lorawan
