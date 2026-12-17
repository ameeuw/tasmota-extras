# Host test of the app glue in ferraris.be / ferraris_ui.be around the plausibility check, with mocks
# of tasmota, webserver, cam, TFL, light, path (test/berry/mock). File paths are redirected to a
# temporary directory by run_berry_test.sh (global._OUT).
import global
import json
import sys
sys.path().push(global._TEST + "/mock")
global._fails = 0
global._n = 0
def check(c, m)
  global._n = global._n + 1
  if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end
end
global._logs = []
def log(s, l) global._logs.push(str(s)) if global.contains("_verbose") print("LOG " + s) end end
global.log = log
class img_cls static RGB888 = 1 def init() end end
global.img = img_cls
class tasmota_cls
  var ms, utc, timers, cmds, resp, published, drivers, wd, opt0, lora, lora_cfg, rules
  def init() self.ms = 100000 self.utc = 1765900000 self.timers = {} self.cmds = {} self.drivers = [] self.wd = "" self.opt0 = false
    self.lora = [] self.rules = {}
    self.lora_cfg = {"Region": "EU868", "Frequency": 433.0, "Bandwidth": 125.0, "SpreadingFactor": 9, "OutputPower": 10}
  end
  def add_rule(t, f, id) self.rules[id] = f end
  def remove_rule(t, id) if self.rules.contains(id) self.rules.remove(id) end end
  def millis() return self.ms end
  def rtc() return {"utc": self.utc, "local": self.utc} end
  def time_str(t) return str(t) end
  def set_timer(ms, f, id) self.timers[id != nil ? id : str(size(self.timers))] = [self.ms + ms, f] end
  def remove_timer(id) if self.timers.contains(id) self.timers.remove(id) end end
  def add_cmd(n, f) self.cmds[n] = f end
  def add_driver(d) self.drivers.push(d) end
  def remove_driver(d) var i = self.drivers.find(d) if i != nil self.drivers.remove(i) end end
  def resp_cmnd(r) self.resp = r end
  def resp_cmnd_error() self.resp = '{"err":1}' end
  def resp_cmnd_failed() self.resp = '{"failed":1}' end
  def publish_result(p, t) self.published = p end
  def get_option(n) return self.opt0 end
  def get_free_heap() return 1 end
  def cmd(n, idx, p)
    import string
    if string.find(n, "LoRa") == 0
      # radio driver: every command is recorded; a LoRaConfig with arguments applies them (and on the
      # device sends one empty frame); the bare query answers like the driver (frequency 1 decimal)
      var a = string.split(n, " ", 1)
      if a[0] == "LoRaConfig"
        if size(a) > 1 var j = json.load(a[1]) for k : j.keys() self.lora_cfg[k] = j[k] end self.lora.push(n) end
        var c = {}
        for k : self.lora_cfg.keys() c[k] = self.lora_cfg[k] end
        c["Frequency"] = real(format("%.1f", self.lora_cfg["Frequency"]))
        return {"LoRaConfig": c}
      end
      self.lora.push(n)
      return {}
    end
    self.resp = nil self.cmds[n](n, idx, p) return json.load(self.resp)
  end
  # advance the clocks; run due timers
  def run(s)
    var end_ms = self.ms + int(s * 1000)
    while true
      var best = nil
      for k : self.timers.keys() if self.timers[k][0] <= end_ms && (best == nil || self.timers[k][0] < self.timers[best][0]) best = k end end
      if best == nil break end
      var e = self.timers[best]
      self.timers.remove(best)
      self.utc += (e[0] - self.ms) / 1000
      self.ms = e[0]
      e[1]()
    end
    self.utc += (end_ms - self.ms) / 1000
    self.ms = end_ms
  end
end
global.tasmota = tasmota_cls()
import webserver
var T = global.tasmota
var SF = global._OUT + "/ferraris_state.json"
var CF = global._OUT + "/ferraris.json"
import os
def rd(fn) var f = open(fn) var s = f.read() f.close() return s end
def wr(fn, s) var f = open(fn, "w") f.write(s) f.close() end
wr(CF, '{"rows":[6,6],"thr":0.6,"mode":10,"rois":[[1,1,20,32],[2,1,20,32],[3,1,20,32],[4,1,20,32],[5,1,20,32],[6,1,20,32],[1,50,20,32],[2,50,20,32],[3,50,20,32],[4,50,20,32],[5,50,20,32],[6,50,20,32]],"bgr":false,"frames":1,"auto":0,"names":["I","II"]}')
var cfg0 = rd(CF)

# load the app as from loose files (tasmota.wd = _OUT/)
T.wd = global._OUT + "/"
def boot()
  global.ferraris = nil
  var f = open(global._OUT + "/ferraris.be") var s = f.read() f.close()
  compile(s)()
  global.ferraris_ui.web_add_handler()
  return global.ferraris
end
global.load = def (fn) var f = open(fn) var s = f.read() f.close() compile(s)() return true end
var F = boot()
check(F != nil && F.plaus != nil && F.plaus.set["unit_wh"] == 100, "app loaded, check on with defaults for an old config")
check(!os.path.exists(SF), "no state file at start")

# a normal read: res = [[digit, conf]...] as the TFL loop leaves it
def feed(r1, r2)
  var res = []
  for s : [r1, r2] for j : 0 .. size(s) - 1 res.push(s[j] == "?" ? [3, 0.09] : (s[j] == "N" ? [10, 0.9] : [int(s[j]), 1.0])) end end
  F.job = {"rois": F.cfg["rois"], "rows": F.cfg["rows"], "thr": 0.6, "test": false}
  F.res = res
  F.t0 = T.ms
  F.busy = true
  F.finish()
  T.run(60)
  return F.last
end
var l = feed("059505", "020036")
check(l["rows"] == ["059505", "020036"] && l["accepted"][0]["state"] == "pending" && l["accepted"][0]["n"] == 5, "first read: published fields unchanged, accepted pending 1/5")
check(json.load(T.published)["Ferraris"]["accepted"][1]["raw"] == "020036", "accepted state in the MQTT result")
for i : 1 .. 3 feed("059505", "02003?") end
check(!os.path.exists(SF) && F.st_writes == 0, "4 reads: nothing accepted, no file")
l = feed("059505", "020036")
check(l["accepted"][0]["state"] == "ok" && l["accepted"][0]["value"] == 59505 && l["accepted"][0]["kwh"] == "5950.5" && l["accepted"][1]["state"] == "pending", "row I bootstrapped after 5 reads, row II still pending (" + json.dump(l["accepted"][1]) + ")")
check(os.path.exists(SF) && F.st_writes == 1, "bootstrap written at once")
var sj = json.load(rd(SF))
check(sj["reg"][0]["a"] == 59505 && sj["reg"][1]["a"] == nil && sj["rows"] == [6, 6], "state file: " + rd(SF))
# rising value: throttled writes
for i : 1 .. 4 feed("059505", "020036") end
check(F.st_writes == 2, "row II bootstrapped: second write (" + str(F.st_writes) + ")")
var w0 = F.st_writes
for i : 1 .. 30 feed(format("%06i", 59505 + i / 2), "020036") end
check(F.plaus.regs[0]["a"] > 59510 && F.st_writes - w0 <= 3, "30 reads in 30 min with a rising value: " + str(F.st_writes - w0) + " writes")
check(T.timers.contains("ferraris_state") || !F.plaus.dirty, "a pending change has a flush timer")
T.run(1000)
check(!F.plaus.dirty && json.load(rd(SF))["reg"][0]["a"] == F.plaus.regs[0]["a"], "timer flushed the pending change")
# Commands
var r = T.cmd("FerrarisState", 1, "")
check(r["FerrarisState"][0]["name"] == "I" && r["FerrarisState"][1]["value"] == 20036, "FerrarisState")
r = T.cmd("FerrarisLast", 1, "")
check(r["Ferraris"]["accepted"] != nil && r["Ferraris"]["rows"] != nil, "FerrarisLast carries accepted")
r = T.cmd("FerrarisAccept", 2, "020040")
check(r["FerrarisAccept"]["value"] == 20040 && r["FerrarisAccept"]["how"] == "manual" && json.load(rd(SF))["reg"][1]["a"] == 20040, "FerrarisAccept2 020040, written at once")
r = T.cmd("FerrarisAccept", 2, "0200x0")
check(r["FerrarisAccept"]["err"] != nil, "FerrarisAccept rejects non-digits")
r = T.cmd("FerrarisAccept", 2, "")
check(r["FerrarisAccept"]["value"] == 20036, "FerrarisAccept2 without value takes the last read")
feed("05950?", "020036")
r = T.cmd("FerrarisAccept", 1, "")
check(r["FerrarisAccept"]["err"] != nil, "FerrarisAccept without value refuses an uncertain last read: " + str(r))
r = T.cmd("FerrarisInject", 1, '{"raw":["059999","020036"]}')
check(r["FerrarisInject"]["err"] == "test hook disabled", "test hook disabled by default")
F.test_hook = true
r = T.cmd("FerrarisInject", 1, '{"raw":["089999","020036"]}')
check(r["FerrarisInject"][0]["state"] == "rejected", "test hook: injected read rejected")
F.test_hook = false
# restart: pending change flushed before restart, state reloaded
F.plaus.regs[0]["a"] -= 1  F.plaus.mark(false)
var want = F.plaus.regs[0]["a"]
for d : T.drivers if d == F d.save_before_restart() end end
check(json.load(rd(SF))["reg"][0]["a"] == want, "save_before_restart writes the pending change")
T.drivers = []
F = boot()
check(F.plaus.regs[0]["a"] == want && F.plaus.regs[1]["a"] == 20036, "after a restart the accepted values are back")
l = feed(format("%06i", want), "020036")
check(l["accepted"][0]["state"] == "ok", "after restart the same value confirms at once")
# reset
r = T.cmd("FerrarisReset", 2, "")
check(r["FerrarisReset"][1]["value"] == nil && r["FerrarisReset"][0]["value"] == want, "FerrarisReset2")
r = T.cmd("FerrarisAccept", 2, "")
check(r["FerrarisAccept"].find("value") == 20036 && r["FerrarisAccept"]["how"] == "manual", "after a reset FerrarisAccept2 still takes the last read")
r = T.cmd("FerrarisReset", 0, "")
check(!os.path.exists(SF), "FerrarisReset0: all rows, file removed")
# web: settings validation and save
webserver.args = {"j": json.dump({"rois": F.cfg["rois"], "rows": [6, 6], "mode": 10, "unit_wh": 0})}
webserver.handlers["2/fer_save"]()
check(json.load(webserver.take())["err"] != nil, "/fer_save rejects unit_wh 0")
webserver.args = {}
webserver.handlers["1/fer_cfg"]()
var c = json.load(webserver.take())
check(c["pset"]["max_kw"] == [30, 30] && !c["cfg"].contains("unit_wh"), "/fer_cfg: defaults in pset, ferraris.json untouched")
check(rd(CF) == cfg0, "ferraris.json unchanged so far")
# bootstrap again, then a box change -> fresh
for i : 1 .. 5 feed("059600", "020100") end
check(F.plaus.regs[0]["a"] == 59600, "bootstrapped again")
var rois = F.cfg["rois"].copy() rois[0] = [9, 9, 20, 32]
webserver.args = {"j": json.dump({"rois": rois, "rows": [6, 6], "mode": 10, "max_kw": [20, 40], "dir": ["up", "both"], "unit_wh": 100})}
webserver.handlers["2/fer_save"]()
c = json.load(webserver.take())
check(c["cfg"]["max_kw"] == [20, 40] && F.plaus.set["dir"] == ["up", "both"] && F.plaus.regs[0]["fresh"], "save: settings applied, box change -> next acceptance needs 5")
check(json.load(rd(SF))["reg"][0]["fresh"] == true, "box change written at once")
# rows change -> reset
webserver.args = {"j": json.dump({"rois": rois[0..10], "rows": [6, 5], "mode": 10})}
webserver.handlers["2/fer_save"]()
check(json.load(webserver.take())["cfg"]["rows"] == [6, 5], "saved rows 6,5")
check(F.plaus.empty() && !os.path.exists(SF), "digits per row changed: accepted values reset")
# /fer_acc and /fer_reset
feed("059600", "02010")
webserver.args = {"j": '{"row":0,"value":"059601"}'}
webserver.handlers["2/fer_acc"]()
var a = json.load(webserver.take())
check(a["acc"][0]["value"] == 59601 && os.path.exists(SF), "/fer_acc")
webserver.args = {"j": '{"row":5,"value":"1"}'}
webserver.handlers["2/fer_acc"]()
check(json.load(webserver.take())["err"] == "no such row", "/fer_acc bad row")
webserver.args = {"j": '{"row":-1}'}
webserver.handlers["2/fer_reset"]()
check(json.load(webserver.take())["acc"][0]["value"] == nil && !os.path.exists(SF), "/fer_reset all")
webserver.handlers["1/fer_st"]()
var st = json.load(webserver.take())
check(st.contains("acc") && st["st_writes"] > 0, "/fer_st: acc and st_writes")
# check off: behaves as before
T.cmd("FerrarisSet", 1, '{"plaus":false}')
l = feed("059600", "02010")
check(F.plaus == nil && !l.contains("accepted") && !os.path.exists(SF), "check off: no accepted field, no state file")
r = T.cmd("FerrarisSet", 1, '{"max_kw":[-3]}')
check(r["FerrarisSet"]["err"] != nil, "FerrarisSet validates")
check(F.accepted() == nil, "accepted() nil while off")
T.cmd("FerrarisSet", 1, '{"plaus":true}')
check(F.plaus != nil && F.accepted()[0]["value"] == nil && F.accepted()[0]["name"] == "I", "accepted() API")
# no clock
T.utc = 1000
l = feed("059600", "02010")
check(l["accepted"][0]["reason"] == "no_time", "clock not set: held")


# ---------------------------------------------------------------- LoRaWAN (ferraris_lw.be through the LoRaWAN app lorawan.tapp)
# The LoRaWAN app is a separate app (apps/lorawan). run_berry_test.sh copies it into global._LWAPP when it
# finds it (LORAWAN_APP=<dir>, or ../lorawan next to this app); radio and AES are mocked. Without it only the
# "not installed" and "too old" cases run (the others are listed as "skip:").
import string
import introspect
T.utc = 1797530000
T.cmd("FerrarisSet", 1, '{"plaus":true}')
var KF = global._OUT + "/lorawan_keys.json"
var NF = global._OUT + "/lorawan_state.json"
var FAKE = "00112233445566778899AABBCCDDEEFF"     # obviously fake test key
var seen = []                                      # every answer of a route or command, searched for the key below
def web(m, u, args) webserver.args = args != nil ? args : {} webserver.handlers[str(m) + u]() var r = webserver.take() seen.push(r) return r end
def ups() var n = 0 for c : T.lora if string.find(c, "LoRaSend5 ") == 0 n += 1 end end return n end
def errlog() var n = 0 for l : global._logs if string.find(l, "_error") >= 0 || string.find(l, "rror:") >= 0 n += 1 end end return n end
# n seconds: timers, and every_second() of every driver that has one (Tasmota calls it once a second)
def sec(n) for i : 1 .. n T.run(1) for d : T.drivers.copy() if introspect.get(d, "every_second") != nil d.every_second() end end end end
def lw_boot()
  T.wd = global._LWAPP + "/"
  var f = open(global._LWAPP + "/autoexec.be") var s = f.read() f.close()
  compile(s)()
  global.lorawan_ui.web_add_handler()
  T.wd = global._OUT + "/"
  return global.lorawan
end
def reset_all() global.lorawan = nil global.lorawan_ui = nil T.drivers = [] T.rules = {} T.timers = {} end
check(size(T.lora) == 0, "no radio command at all since boot, through every read above")
var lst = json.load(web(1, "/fer_st"))["lw"]
check(lst["on"] == false && lst["avail"] == true && lst["app"] == "missing" && lst["err"] == nil, "/fer_st lw: off, LoRaWAN app not installed, no error while off")
c = json.load(web(1, "/fer_cfg"))
check(c["lwset"]["lw"] == false && c["lwset"]["lw_space"] == 15 && c["lwset"]["lw_hb"] == 60 && !c["cfg"].contains("lw"), "/fer_cfg lwset: defaults, nothing added to the config")
r = T.cmd("FerrarisSet", 1, '{"lw_hb":3}')
check(r["FerrarisSet"]["err"] != nil, "FerrarisSet validates lw_hb")
check(json.load(web(2, "/fer_save", {"j": json.dump({"rois": F.cfg["rois"], "rows": F.cfg["rows"], "mode": 10, "lw_space": 30, "lw_hb": 20})}))["err"] != nil, "/fer_save: heartbeat below spacing refused")
check(!webserver.handlers.contains("2/fer_lw_keys"), "no key route in the ferraris app any more")
# --- absent: on, but no LoRaWAN app
T.cmd("FerrarisAccept", 1, "059600")
T.cmd("FerrarisAccept", 2, "02010")
r = T.cmd("FerrarisSet", 1, '{"lw":true}')
check(r["FerrarisSet"]["lw"] == true && json.load(rd(CF))["lw"] == true, "FerrarisSet lw on, saved in ferraris.json")
sec(30)
lst = json.load(web(1, "/fer_st"))["lw"]
check(lst["app"] == "missing" && string.find(str(lst["err"]), "not installed") >= 0 && size(T.lora) == 0, "absent: status says \"LoRaWAN app not installed\", nothing sent: " + str(lst["err"]))
check(json.load(json.dump(T.cmd("FerrarisLwSend", 1, "")))["FerrarisLwSend"] == global.FerrarisLwApp.app_text("missing"), "absent: FerrarisLwSend answers \"not installed\"")
l = feed("059600", "02010")
check(l["accepted"][0]["state"] == "ok" && l["accepted"][1]["state"] == "ok" && F.lw.holding != true, "absent: reads and the plausibility check unaffected")
webserver.handlers["1/ferraris"]() var pg = webserver.take() seen.push(pg)
check(string.find(pg, "LoRaWAN app not installed") >= 0 && string.find(pg, "href=/lorawan") >= 0 && string.find(pg, "id=flwa") < 0 && string.find(pg, "fer_lw_keys") < 0, "page: \"not installed\" text, link to /lorawan, no key form")
check(errlog() == 0, "absent: no error in the log")
# --- too old: global.lorawan is the node of the ferraris app 1.6.0 (no api)
class old_node var st def init() self.st = {} end def joined() return true end def uplink(p, b) return nil end end
global.lorawan = old_node()
sec(31)
lst = json.load(web(1, "/fer_st"))["lw"]
check(lst["app"] == "old" && string.find(str(lst["err"]), "too old") >= 0 && size(T.lora) == 0 && errlog() == 0, "too old (no api): status says so, nothing sent, no error: " + str(lst["err"]))
global.lorawan = nil

if !global.contains("_LWAPP")
  print("skip: LoRaWAN app not found (set LORAWAN_APP=<tasmota-extras>/apps/lorawan): load order after/before, uplinks, holds, restart")
else
  # --- the LoRaWAN app loads AFTER the ferraris app
  var LW = lw_boot()
  check(LW.api == 1 && size(T.lora) == 0 && !LW.on(), "LoRaWAN app loaded after ferraris: off, nothing sent")
  sec(31)
  lst = json.load(web(1, "/fer_st"))["lw"]
  check(lst["app"] == "ok" && lst["app_on"] == false && string.find(str(lst["err"]), "off") >= 0 && size(T.lora) == 0, "ferraris finds it at use time; app off: refused, nothing sent (" + str(lst["err"]) + ")")
  web(2, "/lw_keys", {"j": json.dump({"deveui": "70B3D57ED00000FE", "joineui": "0000000000000000", "appkey": FAKE})})
  T.cmd("LwEnable", 1, "1")
  check(size(T.lora) == 3 && T.lora[0] == "LoRaOption6 1" && string.find(T.lora[2], "LoRaConfig {") == 0 && T.lora_cfg["Frequency"] == 433.175 && T.lora_cfg["OutputPower"] == 2, "LwEnable 1: radio set once (433.175 MHz, 2 dBm)")
  sec(31)
  check(ups() == 1 && LW.node.joining != nil && LW.want_join, "ferraris sends, the app is not joined: Join Request")
  var N = LW.node
  var body = bytes("010203" + "130000" + "04030201" + "00" + "01")       # JoinNonce, NetID, DevAddr 0x01020304 (LE), DLSettings, RxDelay
  T.rules["lorawan_node"]("20" + (body + N.mic4(N.appkey, bytes("20") + body)).tohex(), "LoRaReceived", {"RSSI": -55, "SNR": 9.5})
  sec(4)
  def frm(c) var phy = bytes(string.split(c, " ")[1]) return [phy, N.crypt(bytes(N.st["appskey"]), N.st["devaddr"], phy.get(6, 2), 0, phy[9 .. size(phy) - 5])] end
  var u = frm(T.lora[-1])
  check(N.joined() && F.lw.joins == 1 && ups() == 2 && F.lw.last_kind == "start" && F.lw.last_fcnt == 0 && F.lw.ups == 1, "joined event -> start uplink, FCnt 0")
  check(u[0][8] == 20 && size(u[1]) == 14 && u[1][0 .. 4].tohex() == "121200E8D0" && u[1][7] == 0x05 && u[1][8 .. 10].tohex() == "0007DA" && u[1][13] == 0x05, "FPort 20, payload bytes unchanged (059600 / 02010, start, both new): " + u[1].tohex())
  check(u[1] == global.FerrarisLw.encode(F.accepted(), 100, T.utc, false, true, nil), "payload = the encoder's bytes for the accepted values")
  lst = json.load(web(1, "/fer_st"))["lw"]
  check(lst["joined"] && lst["devaddr"] == "01020304" && lst["fcnt"] == 1 && lst["last_kind"] == "start" && lst["app_on"] && lst["keys"] && lst["err"] == nil, "/fer_st lw: joined, DevAddr, FCnt, last uplink")
  # 30 min of reads without a change: nothing
  var n0 = ups()
  for i : 1 .. 30 feed("059600", "02010") end
  check(ups() == n0, "30 reads (30 min) without a change: no uplink")
  # a read holds the radio: another consumer's frame waits until it is done
  F.busy = true F.lw.busy_changed()
  check(LW.status()["holds"] == ["ferraris"], "a read is running: the ferraris app holds the LoRaWAN radio")
  LW.send(99, bytes("99"))
  sec(5)
  check(ups() == n0 && LW.status()["queue"] == [99], "another consumer's frame (FPort 99) waits during the read")
  F.busy = false F.lw.read_done()
  T.run(0.1)
  check(ups() == n0 + 1 && frm(T.lora[-1])[0][8] == 99 && size(LW.status()["holds"]) == 0, "read done: hold released, FPort 99 sent")
  n0 = ups()
  T.run(5)
  # a change: event 0.5 s after the read that accepted it (spacing long passed)
  feed("059601", "02010") feed("059601", "02010")
  check(ups() == n0, "candidate pending: no uplink")
  F.job = {"rois": F.cfg["rois"], "rows": F.cfg["rows"], "thr": 0.6, "test": false}
  var res = [] var dg = "05960102010" for i : 0 .. size(dg) - 1 res.push([int(dg[i]), 1.0]) end
  F.res = res F.t0 = T.ms F.busy = true F.finish()
  check(F.plaus.regs[0]["a"] == 59601 && ups() == n0 && T.timers.contains("ferraris_lw"), "third read accepts 059601: uplink not yet (waits 0.5 s)")
  T.run(0.4)
  check(ups() == n0, "0.4 s after the read: still nothing")
  T.run(0.3)
  u = frm(T.lora[-1])
  check(ups() == n0 + 1 && F.lw.last_kind == "event" && u[0][8] == 20 && u[1][1] == 0x0A && u[1][7] == 0x05 && u[1][13] == 0x01, "event uplink ~0.5 s after the read, row I new: " + u[1].tohex())
  var tev = T.ms
  T.run(60)
  for i : 1 .. 3 feed("059602", "02010") end
  check(F.plaus.regs[0]["a"] == 59602 && ups() == n0 + 1, "second change 4 min after the event: held back")
  var tev2 = nil
  for i : 1 .. 15
    feed("059602", "02010")
    if ups() == n0 + 2 && tev2 == nil tev2 = T.ms end
  end
  check(tev2 != nil && tev2 - tev >= 15 * 60000 && tev2 - tev < 17 * 60000, "sent with the first read after 15 min: " + str((tev2 - tev) / 1000) + " s after the event")
  # heartbeat: no reads, ticks only
  var nh = ups()
  var thb = nil
  for i : 1 .. 65 T.run(59) sec(1) if ups() > nh && thb == nil thb = T.ms end end
  check(thb != nil && thb - tev2 >= 3600000 && thb - tev2 < 3660000 && F.lw.last_kind == "heartbeat", "heartbeat 60 min after the last uplink")
  check(frm(T.lora[-1])[1][1] == 0x02, "heartbeat flags: unit only")
  # radio outside the band: the LoRaWAN app refuses, ferraris shows why and tries again later
  F.lw.pol.last_up -= 3600000
  T.lora_cfg["Frequency"] = 868.1
  sec(2)
  check(ups() == nh + 1 && string.find(str(F.lw.err), "radio outside limits") >= 0, "radio at 868.1 MHz: not sent (" + str(F.lw.err) + ")")
  T.lora_cfg["Frequency"] = 433.175
  sec(35)
  check(ups() == nh + 2 && F.lw.err == nil, "radio back: sent after the retry delay")
  # FerrarisLwSend: queued in the app, goes out after the duty cycle
  r = T.cmd("FerrarisLwSend", 1, "")
  check(r["FerrarisLwSend"] == "queued" && ups() == nh + 2, "FerrarisLwSend right after an uplink: queued")
  sec(3)
  check(ups() == nh + 3 && F.lw.last_kind == "manual", "... and sent after the duty-cycle gap")
  var fc = N.st["fcnt"]
  check(json.load(rd(NF))["fcnt"] == fc, "FCnt saved with every uplink (" + str(fc) + ")")
  # --- restart, LoRaWAN app loaded BEFORE ferraris: session kept, no join
  var nj = N.stats["join_req"]
  reset_all()
  LW = lw_boot()
  F = boot()
  N = LW.node
  var nu = ups()
  sec(25)
  check(N.joined() && N.stats["join_req"] == 0 && ups() == nu + 1 && F.lw.last_kind == "start" && N.st["fcnt"] == fc + 1, "restart, LoRaWAN app first: session kept, no join, start uplink with FCnt " + str(fc))
  # --- restart, LoRaWAN app loaded AFTER ferraris
  fc = N.st["fcnt"]
  reset_all()
  F = boot()
  sec(22)
  LW = lw_boot()
  N = LW.node
  nu = ups()
  sec(35)
  check(N.joined() && N.stats["join_req"] == 0 && ups() == nu + 1 && F.lw.last_kind == "start" && N.st["fcnt"] == fc + 1 && F.lw.app == LW, "restart, LoRaWAN app last: ferraris finds it, session kept, start uplink with FCnt " + str(fc))
  # the LoRaWAN app switched off: ferraris is refused, nothing on the radio
  T.cmd("LwEnable", 1, "0")
  var nl = size(T.lora)
  F.lw.pol.last_up -= 3600000
  for i : 1 .. 20 feed("059602", "02010") end
  sec(120)
  lst = json.load(web(1, "/fer_st"))["lw"]
  check(size(T.lora) == nl && lst["app_on"] == false && string.find(str(lst["err"]), "off") >= 0, "LoRaWAN app off: ferraris refused (" + str(lst["err"]) + "), no radio command")
  T.cmd("LwEnable", 1, "1")
  sec(35)
  check(size(T.lora) == nl + 4 && ups() == nu + 2, "on again: radio set, the waiting heartbeat goes out")
  # ferraris LoRaWAN off: nothing more, hold released
  T.cmd("FerrarisSet", 1, '{"lw":false}')
  nl = size(T.lora)
  F.busy = true F.lw.busy_changed()
  check(size(LW.status()["holds"]) == 0, "ferraris LoRaWAN off: it does not hold the radio")
  F.busy = false
  for i : 1 .. 20 feed("059602", "02010") end
  for i : 1 .. 70 T.run(59) sec(1) end
  check(size(T.lora) == nl, "ferraris LoRaWAN off: no frame in 90 min")
  # on but the plausibility check off: unavailable
  T.cmd("FerrarisSet", 1, '{"lw":true,"plaus":false}')
  sec(5)
  lst = json.load(web(1, "/fer_st"))["lw"]
  check(size(T.lora) == nl && lst["avail"] == false && string.find(str(lst["err"]), "plausibility") >= 0, "check off: LoRaWAN unavailable, nothing sent")
  T.cmd("FerrarisSet", 1, '{"plaus":true}')
  seen.push(json.dump(T.cmd("LwNode", 1, "")))
  check(errlog() == 0, "no error in the log")
end

# the AppKey is never returned or logged by the ferraris app
seen.push(web(1, "/fer_cfg")) seen.push(web(1, "/fer_st")) seen.push(json.dump(T.cmd("FerrarisLw", 1, "")))
webserver.handlers["1/ferraris"]() pg = webserver.take() seen.push(pg)
seen.push(rd(CF)) seen.push(global._logs.concat("\n"))
var all = seen.concat("\n")
check(string.find(all, FAKE) < 0 && string.find(string.tolower(all), string.tolower(FAKE)) < 0,
      "no route, command, page, config or log line contains the AppKey (" + str(size(all)) + " chars searched)")
check(string.find(rd(CF), "appkey") < 0 && string.find(rd(CF), "AppKey") < 0 && string.find(rd(CF), "deveui") < 0, "ferraris.json has no key fields")
print(format("%i checks, %i failed", global._n, global._fails))
if global._fails == 0 print("all passed") end
