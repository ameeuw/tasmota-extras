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
def log(s, l) if global.contains("_verbose") print("LOG " + s) end end
global.log = log
class img_cls static RGB888 = 1 def init() end end
global.img = img_cls
class tasmota_cls
  var ms, utc, timers, cmds, resp, published, drivers, wd, opt0
  def init() self.ms = 100000 self.utc = 1765900000 self.timers = {} self.cmds = {} self.drivers = [] self.wd = "" self.opt0 = false end
  def millis() return self.ms end
  def rtc() return {"utc": self.utc, "local": self.utc} end
  def time_str(t) return str(t) end
  def set_timer(ms, f, id) self.timers[id != nil ? id : str(size(self.timers))] = [self.ms + ms, f] end
  def remove_timer(id) if self.timers.contains(id) self.timers.remove(id) end end
  def add_cmd(n, f) self.cmds[n] = f end
  def add_driver(d) self.drivers.push(d) end
  def resp_cmnd(r) self.resp = r end
  def resp_cmnd_error() self.resp = '{"err":1}' end
  def resp_cmnd_failed() self.resp = '{"failed":1}' end
  def publish_result(p, t) self.published = p end
  def get_option(n) return self.opt0 end
  def get_free_heap() return 1 end
  def cmd(n, idx, p) self.resp = nil self.cmds[n](n, idx, p) return json.load(self.resp) end
  # advance the clocks; run due timers
  def run(s)
    var end_ms = self.ms + s * 1000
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
print(format("%i checks, %i failed", global._n, global._fails))
if global._fails == 0 print("all passed") end
