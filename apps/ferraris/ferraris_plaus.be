# ferraris_plaus.be -- plausibility check for the readings of ferraris.be
#
# Pure Berry: no tasmota/webserver/file calls. Time and settings are passed in, so the same code
# runs on the device and in the host tests (test/berry/test_plaus.be). The app (ferraris.be) feeds
# every normal read into step(), persists state() in /ferraris_state.json and shows status().
#
# Per register (counter row) it keeps the ACCEPTED value: the last value that passed the check.
# Only the raw digits count; the app's "last good digit" substitution never feeds it, because
# during a carry that substitution can fabricate impossible values (069999 between 059999 and
# 060000).
#
# One read of a register -> one of:
#   held      no usable value: read error, clock not set, uncertain digits, last drum moving,
#             or one count below the accepted value (jitter of the last drum)
#   rejected  lower than accepted (direction "up"), or more than the maximum power allows since
#             the accepted value was last confirmed
#   pending   a candidate; accepted once `need` consecutive candidates agree (each one not lower
#             than and within the rate bound of the previous one). The OLDEST of those `need`
#             reads is accepted, so every accepted value is confirmed by need-1 later reads.
#   ok        the read equals the accepted value, or a value was accepted with this read
#
# Rate bound: |delta| <= ceil(rate * dt) + 1 counts, rate = max_kw * 1000 / unit_wh counts/h,
# dt = time since the accepted value was last confirmed.
# need = confirm (3), or confirm_new (5) for the first value (no stored state), after a change of
# the digit boxes, and when the accepted value was not confirmed for more than 24 h.
# Recovery: accept() (manual, from the page or FerrarisAccept) and the automatic re-base after
# rebase_h hours AND rebase_n consistent contrary full reads (flagged "corrected").

class FerrarisPlaus
  static VERSION = 1
  static STALE_S = 86400          # longer without confirmation: the next acceptance needs confirm_new
  static SAVE_MIN_S = 900         # persist at most this often (urgent events excepted)
  static REFRESH_S = 21600        # a confirmation of an unchanged value is persisted if the stored one is older
  static DEF = {"plaus": true, "unit_wh": 100, "max_kw": 30, "dir": "up", "rebase": true,
                "rebase_h": 12, "rebase_n": 30, "confirm": 3, "confirm_new": 5}
  static LIMITS = {"unit_wh": [0.001, 100000], "max_kw": [0.01, 10000], "rebase_h": [1, 8760],
                   "rebase_n": [2, 10000], "confirm": [1, 50], "confirm_new": [1, 50]}

  var set                 # effective settings (see settings())
  var regs                # list of register maps, see new_reg()
  var dirty, urgent       # state changed since the last write; write without waiting
  var saved_s             # monotonic s of the last write (nil = never in this run)
  var seq                 # increments whenever an accepted value changes (for consumers)
  var listeners           # functions f(i, reg) called when an accepted value changes

  ############################################################ settings
  # Effective settings from a config map, tolerant: a missing or invalid key takes its default
  # (old configs without the keys), per-register lists are padded to nrows.
  static def settings(cfg, nrows)
    var D = FerrarisPlaus.DEF
    var s = {}
    for k : ["plaus", "rebase"]
      var v = cfg.find(k)
      s[k] = (type(v) == "bool") ? v : D[k]
    end
    for k : ["unit_wh", "rebase_h", "rebase_n", "confirm", "confirm_new"]
      var v = FerrarisPlaus.num(cfg.find(k), k)
      s[k] = (v != nil) ? v : D[k]
    end
    for k : ["rebase_n", "confirm", "confirm_new"] s[k] = int(s[k]) end
    var kw = cfg.find("max_kw")
    var dr = cfg.find("dir")
    s["max_kw"] = []
    s["dir"] = []
    for i : 0 .. nrows - 1
      var v = isinstance(kw, list) && i < size(kw) ? FerrarisPlaus.num(kw[i], "max_kw") : FerrarisPlaus.num(kw, "max_kw")
      s["max_kw"].push(v != nil ? v : D["max_kw"])
      var d = isinstance(dr, list) && i < size(dr) ? dr[i] : dr
      s["dir"].push((d == "up" || d == "both") ? d : D["dir"])
    end
    return s
  end

  # number within LIMITS[k], else nil
  static def num(v, k)
    if type(v) != "int" && type(v) != "real" return nil end
    var l = FerrarisPlaus.LIMITS.find(k)
    if l != nil && (v < l[0] || v > l[1]) return nil end
    if (k == "rebase_n" || k == "confirm" || k == "confirm_new") && v != int(v) return nil end
    return v
  end

  # Strict validation of the plausibility keys present in p (from the page or FerrarisSet).
  # Returns [clean map with only those keys, nil] or [nil, error text].
  static def validate(p, nrows)
    var o = {}
    for k : ["plaus", "rebase"]
      if p.contains(k)
        if type(p[k]) != "bool" return [nil, k + " must be true or false"] end
        o[k] = p[k]
      end
    end
    for k : ["unit_wh", "rebase_h", "rebase_n", "confirm", "confirm_new"]
      if p.contains(k)
        var v = FerrarisPlaus.num(p[k], k)
        if v == nil
          var l = FerrarisPlaus.LIMITS[k]
          return [nil, format("%s must be a %s from %s to %s", k,
                  (k == "unit_wh" || k == "rebase_h") ? "number" : "whole number", str(l[0]), str(l[1]))]
        end
        o[k] = v
      end
    end
    if p.contains("max_kw")
      var a = p["max_kw"]
      if !isinstance(a, list) a = [a] end
      if size(a) == 0 || size(a) > nrows && nrows > 0 return [nil, "max_kw needs one value per row"] end
      var c = []
      for v : a
        var x = FerrarisPlaus.num(v, "max_kw")
        if x == nil return [nil, "max_kw must be from 0.01 to 10000 kW"] end
        c.push(x)
      end
      o["max_kw"] = c
    end
    if p.contains("dir")
      var a = p["dir"]
      if !isinstance(a, list) a = [a] end
      if size(a) == 0 || size(a) > nrows && nrows > 0 return [nil, "dir needs one value per row"] end
      for v : a
        if v != "up" && v != "both" return [nil, "dir must be \"up\" or \"both\""] end
      end
      o["dir"] = a
    end
    var cn = o.find("confirm")
    var cb = o.find("confirm_new")
    if cn != nil && cb != nil && cb < cn return [nil, "confirm_new must not be smaller than confirm"] end
    return [o, nil]
  end

  ############################################################ state
  def init(set)
    self.set = set
    self.regs = []
    for i : 0 .. size(set["dir"]) - 1 self.regs.push(self.new_reg()) end
    self.dirty = false
    self.urgent = false
    self.seq = 0
    self.listeners = []
  end

  # a: accepted count (nil = none), t: last confirmation (utc s), since: when a got this value,
  # how: bootstrap/normal/floor/manual/rebase, corr: set by the automatic re-base,
  # fresh: boxes changed since a was accepted (next acceptance needs confirm_new),
  # st: t as last written; RAM only: chain [[v,t,kind]..], R (contrary run), last-read info
  def new_reg()
    return {"a": nil, "t": nil, "since": nil, "how": nil, "corr": false, "fresh": false, "st": nil,
            "chain": [], "R": nil, "rejects": 0, "state": "none", "reason": nil, "k": 0, "need": 0,
            "raw": nil, "cand": nil, "seen": nil}
  end

  # new settings (rows may have changed: then all state is dropped)
  def configure(set)
    var n = size(set["dir"])
    self.set = set
    if n != size(self.regs) self.reset(nil) end
  end

  # rows/digits changed -> forget everything; digit boxes moved -> next acceptance needs confirm_new
  def reconfigured()
    for r : self.regs
      r["chain"] = []
      r["R"] = nil
      if r["a"] != nil && !r["fresh"] r["fresh"] = true self.mark(true) end
    end
  end

  # forget the accepted value(s); the last read stays known (Accept current reading after a reset)
  def reset(i)
    var old = self.regs.copy()
    if i == nil
      self.regs = []
      for j : 0 .. size(self.set["dir"]) - 1 self.regs.push(self.new_reg()) end
    else
      self.regs[i] = self.new_reg()
    end
    if size(old) == size(self.regs)
      for j : 0 .. size(old) - 1
        if i == nil || i == j self.regs[j]["raw"] = old[j]["raw"] self.regs[j]["seen"] = old[j]["seen"] end
      end
    end
    self.seq += 1
    self.mark(true)
  end

  def empty()
    for r : self.regs if r["a"] != nil return false end end
    return true
  end

  # map to persist: only the accepted values (RAM-only parts are rebuilt by reading)
  def state(rows)
    var l = []
    for r : self.regs
      l.push({"a": r["a"], "t": r["t"], "since": r["since"], "how": r["how"], "corr": r["corr"], "fresh": r["fresh"]})
    end
    return {"v": self.VERSION, "rows": rows, "reg": l}
  end

  # restore from a persisted map; ignored (false) when it does not fit rows
  def load(m, rows)
    if !isinstance(m, map) || !isinstance(m.find("reg"), list) return false end
    if m.find("v") != self.VERSION || !isinstance(m.find("rows"), list) return false end
    if size(m["rows"]) != size(rows) || size(m["reg"]) != size(self.regs) return false end
    for i : 0 .. size(rows) - 1
      if int(m["rows"][i]) != int(rows[i]) return false end
    end
    for i : 0 .. size(self.regs) - 1
      var s = m["reg"][i]
      var r = self.new_reg()
      if isinstance(s, map) && type(s.find("a")) == "int" && type(s.find("t")) == "int"
        r["a"] = s["a"]
        r["t"] = s["t"]
        r["st"] = s["t"]
        r["since"] = type(s.find("since")) == "int" ? s["since"] : s["t"]
        r["how"] = s.find("how")
        r["corr"] = s.find("corr") == true
        r["fresh"] = s.find("fresh") == true
      end
      self.regs[i] = r
    end
    return true
  end

  def mark(urgent)
    self.dirty = true
    if urgent self.urgent = true end
  end

  # seconds until the state should be written: nil = nothing to write, 0 = now
  def save_wait(now_s)
    if !self.dirty return nil end
    if self.urgent || self.saved_s == nil || now_s < self.saved_s return 0 end   # < : clock wrapped
    var w = self.SAVE_MIN_S - (now_s - self.saved_s)
    return w > 0 ? w : 0
  end

  def saved(now_s)
    self.dirty = false
    self.urgent = false
    self.saved_s = now_s
    for r : self.regs r["st"] = r["t"] end
  end

  ############################################################ decision
  def rate(i)                      # counts per hour
    return real(self.set["max_kw"][i]) * 1000.0 / real(self.set["unit_wh"])
  end

  def bound(i, dt)
    if dt == nil || dt < 0 dt = 0 end
    import math
    var x = self.rate(i) * dt / 3600.0
    return int(math.ceil(x - 0.001)) + 1     # -0.001: float rounding must not add a count
  end

  # v (at t) consistent with an earlier value p = [v, t]
  def cons(i, p, v, t)
    var d = v - p[0]
    if self.set["dir"][i] == "up" && d < 0 return false end
    return (d < 0 ? -d : d) <= self.bound(i, t - p[1])
  end

  def need(r, t)
    if r["a"] == nil || r["fresh"] || t - r["t"] > self.STALE_S return self.set["confirm_new"] end
    return self.set["confirm"]
  end

  # One normal read of register i.
  #   ds: list of digits, an int 0..9 for a confident digit, nil for an uncertain one;
  #       nil instead of a list = the read failed
  #   t:  utc seconds, nil if the clock is not set
  # Returns the register map (state, reason, k, need, a, ...).
  def step(i, ds, t)
    var r = self.regs[i]
    r["seen"] = t
    r["k"] = 0
    r["need"] = 0
    r["cand"] = nil
    if ds == nil r["raw"] = nil return self.hold(r, "read_error") end
    var raw = ""
    var unc = []
    for j : 0 .. size(ds) - 1
      if ds[j] == nil raw += "?" unc.push(j) else raw += str(ds[j]) end
    end
    r["raw"] = raw
    if t == nil return self.hold(r, "no_time") end
    var kind = "full"
    var v
    if size(unc) > 0
      if size(unc) != 1 || unc[0] != size(ds) - 1 || r["a"] == nil return self.hold(r, "uncertain") end
      var pre = self.value(ds, size(ds) - 1)
      var apre = r["a"] / 10
      if pre == apre return self.hold(r, "last_drum_moving") end
      if pre < apre && self.set["dir"][i] == "up"
        # whole range pre*10 .. pre*10+9 below the accepted value: same rule as for a full read
        if pre * 10 + 9 >= r["a"] - 1 return self.hold(r, "jitter") end
        return self.reject(i, r, "decrease", pre * 10 + 9, t, "floor")
      end
      v = pre * 10
      kind = "floor"
    else
      v = self.value(ds, size(ds))
    end
    r["cand"] = v
    var need = self.need(r, t)
    if r["a"] == nil
      return self.chain(i, r, v, t, kind, need, "bootstrap")
    end
    var d = v - r["a"]
    if d == 0
      # same as accepted: confirmed by this read
      r["t"] = t
      r["fresh"] = false
      r["chain"] = [[v, t, kind]]
      r["R"] = nil
      if r["st"] == nil || t - r["st"] >= self.REFRESH_S self.mark(false) end
      r["state"] = "ok"
      r["reason"] = nil
      return r
    end
    if self.set["dir"][i] == "up" && d < 0
      if d == -1 return self.hold(r, "jitter") end
      return self.reject(i, r, "decrease", v, t, kind)
    end
    if (d < 0 ? -d : d) > self.bound(i, t - r["t"]) return self.reject(i, r, "rate", v, t, kind) end
    r["R"] = nil
    return self.chain(i, r, v, t, kind, need, kind == "floor" ? "floor" : "normal")
  end

  # value of the first n digits
  def value(ds, n)
    var v = 0
    for j : 0 .. n - 1 v = v * 10 + ds[j] end
    return v
  end

  def hold(r, why)
    r["state"] = "held"
    r["reason"] = why
    return r
  end

  def chain(i, r, v, t, kind, need, how)
    var c = r["chain"]
    if size(c) > 0 && !self.cons(i, c[-1], v, t) c = [] end
    c.push([v, t, kind])
    while size(c) > need c.remove(0) end
    r["chain"] = c
    r["need"] = need
    r["k"] = size(c)
    if size(c) < need
      r["state"] = "pending"
      r["reason"] = how == "bootstrap" ? "first" : nil
      return r
    end
    var e = c[0]                       # the oldest of `need` consistent reads
    var was = r["a"]
    if was == nil how = "bootstrap"
    elif e[0] == was how = r["how"]              # unchanged: keep how it was accepted
    else how = e[2] == "floor" ? "floor" : "normal"
    end
    self.set_acc(i, r, e[0], e[1], how, was == nil)
    r["state"] = "ok"
    r["reason"] = nil
    return r
  end

  # accepted value change (or confirmation); urgent: write without waiting
  def set_acc(i, r, v, t, how, urgent)
    var changed = r["a"] != v
    r["a"] = v
    r["t"] = t
    if changed || r["since"] == nil r["since"] = t end
    r["how"] = how
    r["fresh"] = false
    r["R"] = nil
    if changed || urgent
      self.mark(urgent)
      self.seq += 1
      for f : self.listeners
        try f(i, r) except .. as e, m print("FER: accept listener: " + str(m)) end
      end
    elif r["st"] == nil || t - r["st"] >= self.REFRESH_S
      self.mark(false)
    end
  end

  def reject(i, r, why, v, t, kind)
    r["rejects"] += 1
    r["state"] = "rejected"
    r["reason"] = why
    if kind != "full" || !self.set["rebase"] return r end
    var R = r["R"]
    if R != nil && self.cons(i, [R["v"], R["t"]], v, t)
      R["v"] = v
      R["t"] = t
      R["n"] += 1
    else
      R = {"v": v, "t": t, "t0": t, "n": 1}
      r["R"] = R
    end
    if R["n"] >= self.set["rebase_n"] && R["t"] - R["t0"] >= self.set["rebase_h"] * 3600
      r["chain"] = [[v, t, kind]]
      r["corr"] = true
      self.set_acc(i, r, v, t, "rebase", true)
      r["state"] = "ok"
      r["reason"] = "rebase"
    end
    return r
  end

  # manual acceptance (the user compared with the meter). Returns nil or an error text.
  def accept(i, v, t, ndig)
    if i < 0 || i >= size(self.regs) return "no such row" end
    if t == nil return "the device clock is not set" end
    if type(v) != "int" || v < 0 || (ndig != nil && ndig > 0 && v >= self.pow10(ndig)) return "bad value" end
    var r = self.regs[i]
    r["chain"] = [[v, t, "full"]]
    r["corr"] = false
    self.set_acc(i, r, v, t, "manual", true)
    r["since"] = t
    r["state"] = "ok"
    r["reason"] = "manual"
    return nil
  end

  static def pow10(n)
    var p = 1
    for j : 1 .. n p *= 10 end
    return p
  end

  # a value typed by the user: digits only (leading zeros allowed); nil if anything else
  static def parse(s)
    if type(s) == "int" return s >= 0 ? s : nil end
    if type(s) != "string" return nil end
    if size(s) == 0 || size(s) > 9 return nil end
    var v = 0
    for j : 0 .. size(s) - 1
      var c = s[j]
      if c < "0" || c > "9" return nil end
      v = v * 10 + int(c)
    end
    return v
  end

  # read failed: every register holds
  def fail(t)
    for i : 0 .. size(self.regs) - 1 self.step(i, nil, t) end
  end

  ############################################################ output
  # per register, for MQTT / FerrarisLast / /fer_st / the page / a LoRaWAN uplink
  def status(names, now)
    var l = []
    for i : 0 .. size(self.regs) - 1
      var r = self.regs[i]
      var o = {"name": (names != nil && i < size(names)) ? str(names[i]) : str(i + 1),
               "value": r["a"], "kwh": self.kwh(r["a"], self.set["unit_wh"]),
               "time": r["t"], "since": r["since"],
               "age": (r["t"] != nil && now != nil) ? now - r["t"] : nil,
               "how": r["how"], "state": r["state"], "reason": r["reason"],
               "raw": r["raw"], "cand": r["cand"], "corrected": r["corr"], "rejects": r["rejects"],
               "contrary": r["R"] != nil ? r["R"]["n"] : 0}
      if r["state"] == "pending" o["k"] = r["k"] o["n"] = r["need"] end
      if r["fresh"] o["fresh"] = true end
      l.push(o)
    end
    return l
  end

  # accepted values only (nil value = none yet): what a consumer such as a LoRaWAN uplink may send
  def accepted()
    var l = []
    for r : self.regs
      l.push({"value": r["a"], "time": r["t"], "since": r["since"], "corrected": r["corr"],
              "kwh": self.kwh(r["a"], self.set["unit_wh"])})
    end
    return l
  end

  # kWh as text with the decimals the unit gives (100 Wh -> "5950.5"): exact integer arithmetic, so
  # no single-precision float noise ("2003.599976") ends up in the JSON
  static def kwh(v, u)
    if v == nil return nil end
    if type(u) == "int" && u > 0 && v <= 2000000000 / u
      var wh = v * u
      var d = (u % 1000 == 0) ? 0 : ((u % 100 == 0) ? 1 : ((u % 10 == 0) ? 2 : 3))
      var s = str(wh / 1000)
      if d > 0 s += "." + format("%03i", wh % 1000)[0 .. d - 1] end
      return s
    end
    return format("%.3f", v * real(u) / 1000.0)
  end

  # f(i, reg) is called whenever an accepted value changes
  def add_listener(f) self.listeners.push(f) end
end
