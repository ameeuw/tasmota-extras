import sys
sys.path().push(global._MOCK)
class Driver end
class serial_cls
  static SERIAL_8N1 = 0x800001C
  var sent
  def init(rx, tx, b, c) self.sent = [] end
  def write(b) self.sent.push(b) global._serial_last = b end
end
global.serial = serial_cls
class tasmota_cls
  var ms, drivers, cmds, resp, web, wd, rtc_utc_override
  def init() self.wd = global._OUT + '/' self.ms = 1000 self.drivers = [] self.cmds = {} self.resp = "" self.web = "" end
  def millis() self.ms += 10 return self.ms end
  def arch() return "esp32c6" end
  def add_driver(d) self.drivers.push(d) end
  def add_cmd(n, f) self.cmds[n] = f end
  def resp_cmnd(r) global._last_resp = r end
  def response_append(s) self.resp += s end
  def web_send_decimal(s) self.web += s end
  def get_free_heap() return 0 end
  def delay(ms) self.ms += ms if global._lp_alive global._hb() end end
  def rtc() return {"utc": self.rtc_utc_override != nil ? self.rtc_utc_override : 1765660000} end
  def publish_result(p, t) global._published = p end
  def cmd(n, p)
    import json
    self.cmds[n](n, 0, p, json.load(p))
    return global._last_resp
  end
end
global.tasmota = tasmota_cls()


global._lp_alive = true
