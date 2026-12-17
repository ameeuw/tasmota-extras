# lw_ping.be -- smallest consumer of the LoRaWAN app (example, not packed into lorawan.tapp)
#
# Sends a 3-byte counter on FPort 99 every `every` minutes through global.lorawan, logs the
# events of its own port, and prints downlinks on FPort 99. Load it by hand:
#   Br load("/lw_ping.be")              then  Br lw_ping.stop()  to stop it
# It looks the app up each time (the LoRaWAN app may load after this file, or be missing).

import global
import introspect

class lw_ping_cls
  static FPORT = 99
  var every, n, app, cb, dcb

  def init(every_min)
    self.every = every_min != nil ? every_min : 15
    self.n = 0
    self.cb = def (ev, info) if info.find("fport") == nil || info["fport"] == self.FPORT log(f"PING: {ev} {info}", 2) end end
    self.dcb = def (p, pl, info) log(f"PING: downlink {pl.tohex()}", 2) end
    tasmota.add_driver(self)
    tasmota.set_timer(5000, / -> self.tick(), "lw_ping")
  end

  # the app, or nil if it is not installed or too old; handlers follow a reloaded app
  def lw()
    var a = global.contains("lorawan") ? global.lorawan : nil
    if a == nil || introspect.get(a, "api") == nil || a.api < 1 return nil end
    if a != self.app
      self.app = a
      a.on_event(self.cb)
      a.on_downlink(self.FPORT, self.dcb)
    end
    return a
  end

  def tick()
    tasmota.set_timer(self.every * 60000, / -> self.tick(), "lw_ping")
    var a = self.lw()
    if a == nil log("PING: LoRaWAN app not installed (or older than API 1)", 2) return end
    var p = bytes()
    p.add(self.n, -3)
    var e = a.send(self.FPORT, p)
    if e == nil self.n += 1 end
    var t = e != nil ? e : "queued"
    log(f"PING: send #{self.n}: {t}", 2)
  end

  def stop()
    tasmota.remove_timer("lw_ping")
    tasmota.remove_driver(self)
    if self.app != nil self.app.remove_handler(self.cb) self.app.remove_handler(self.dcb) end
  end
end

if global.contains("lw_ping") && global.lw_ping != nil global.lw_ping.stop() end
global.lw_ping = lw_ping_cls(global.contains("lw_ping_min") ? global.lw_ping_min : 15)
