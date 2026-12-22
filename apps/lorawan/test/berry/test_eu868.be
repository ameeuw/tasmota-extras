# Host test of the EU868 region of the lorawan app (TTN): region limits, 1 % duty cycle incl. LoRaConfig frames,
# join back-off and stop after 8, Join Accept with CFList (independent vectors, real AES), channel hopping and
# RX2 with retune, MAC commands (FOpts / FPort 0, sticky answers), restart. Real AES: mock/aes_real.be.
import global
import json
import string
import sys
import os
sys.path().push(global._TEST + "/mock")
import crypto
import aes_real
aes_real.install(crypto)                             # real AES-128: MICs, keys and vectors are checked for real
global._fails = 0
global._n = 0
def check(c, m)
  global._n = global._n + 1
  if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end
end
global._logs = []
global.log = def (s, l) global._logs.push(str(s)) if global.contains("_verbose") print("LOG " + s) end end

class tasmota_cls
  var ms, utc, timers, cmds, resp, drivers, wd, lora, lora_cfg, rules, tl
  def init() self.ms = 100000 self.utc = 1797530000 self.timers = {} self.cmds = {} self.drivers = [] self.wd = ""
    self.lora = [] self.rules = {} self.tl = []
    self.lora_cfg = {"Region": "EU868", "Frequency": 433.0, "Bandwidth": 125.0, "SpreadingFactor": 9, "OutputPower": 10}
  end
  def add_rule(t, f, id) self.rules[id] = f end
  def remove_rule(t, id) if self.rules.contains(id) self.rules.remove(id) end end
  def millis() return self.ms end
  def rtc() return {"utc": self.utc, "local": self.utc} end
  def set_timer(ms, f, id) self.timers[id != nil ? id : "t" + str(size(self.timers))] = [self.ms + ms, f] end
  def remove_timer(id) if self.timers.contains(id) self.timers.remove(id) end end
  def add_cmd(n, f) self.cmds[n] = f end
  def add_driver(d) if self.drivers.find(d) == nil self.drivers.push(d) end end
  def remove_driver(d) var i = self.drivers.find(d) if i != nil self.drivers.remove(i) end end
  def resp_cmnd(r) self.resp = r end
  def cmd(n, mute)
    var a = string.split(n, " ", 1)
    if string.find(n, "LoRa") == 0
      # radio driver: every command is recorded; a LoRaConfig with arguments applies them (and on the
      # device sends one empty frame); the bare query answers like the driver (frequency 1 decimal)
      self.tl.push([self.ms, n])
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
    self.resp = nil
    var pj = nil
    var p = size(a) > 1 ? a[1] : ""
    try pj = json.load(p) except .. end
    self.cmds[a[0]](a[0], 1, p, pj)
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
        for d : self.drivers.copy() if global.contains("_tick") && global._tick try d.every_second() except .. end end end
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
global._tick = true
var T = global.tasmota
import webserver
def rd(fn) var f = open(fn) var s = f.read() f.close() return s end
def wr(fn, s) var f = open(fn, "w") f.write(s) f.close() end
var KF = global._OUT + "/lorawan_keys.json"
var NF = global._OUT + "/lorawan_state.json"
var FAKE = "00112233445566778899AABBCCDDEEFF"       # obviously fake test key
var FAKE2 = "FFEEDDCCBBAA99887766554433221100"
var seen = []                                        # every answer of a route or command, searched for the keys at the end
def web(m, u, args) webserver.args = args != nil ? args : {} webserver.handlers[str(m) + u]() var r = webserver.take() seen.push(r) return r end
def cmd(c) var r = T.cmd(c) seen.push(json.dump(r)) return r end
def txs() var n = 0 for c : T.lora if string.find(c, "LoRaSend5 ") == 0 n += 1 end end return n end
def last_phy() var i = size(T.lora) - 1 while i >= 0 if string.find(T.lora[i], "LoRaSend5 ") == 0 return bytes(string.split(T.lora[i], " ")[1]) end i -= 1 end return nil end
var ev = []
def evs(name) var l = [] for e : ev if e[0] == name l.push(e[1]) end end return l end

def boot()
  T.wd = global._OUT + "/"
  var f = open(global._OUT + "/autoexec.be") var s = f.read() f.close()
  compile(s)()
  global.lorawan_ui.web_add_handler()
  return global.lorawan
end

# ---------------------------------------------------------------- vectors (independent: Python 'cryptography', test/gen_vectors.py)
var K = "2B7E151628AED2A6ABF7158809CF4F3C"              # RFC 4493 key as a test AppKey
var JA_CF = "20EDE38770438DFABCEB89D0F2DF093651B1E75E237A7B3899A53B337881BEFD33"   # DevNonce 7, NetID 000013, DevAddr 260B1234, DL 03, RxDelay 5, CFList 867.1-867.9
var JA_NOCF = "2025928F412C53B0A5EBEE92D8C0113D82"                                 # same, RxDelay 1, no CFList
var NWK = "38373F8F5CC9111FDE6FCE998171A3A8"
var APP = "A9759E4BA4535E2EE52FC0E99127A3AE"
var DN0 = "6034120B260800000301FF00010608050374C2540EF92F9C"     # FCnt 0, FOpts LinkADRReq(DR0, TXPower 1, ChMask 00FF) DevStatusReq RXTimingSetupReq(5), FPort 3 C0FFEE
var DN1 = "6034120B26000100009ACE6CE0E1AC8D85364CC4242484317F60AE9B66"   # FCnt 1, FPort 0: RXParamSetupReq(DR3, 869.525) NewChannelReq(8, 868.8) DutyCycleReq(0) 0x7F 01 02
var UP0 = "4034120B26060000080307060008029EFE1425D61141"         # FCnt 0, FOpts 08 0307 060008, FPort 2 010203

def lcfg() var l = [] for c : T.lora if string.find(c, "LoRaConfig ") == 0 l.push(json.load(string.split(c, " ", 1)[1])) end end return l end
def sends() var l = [] for e : T.tl if string.find(e[1], "LoRaSend5 ") == 0 l.push(e) end end return l end
def runl(sec) while sec > 0 var d = sec > 300 ? 300 : sec T.run(d) sec -= d end end   # long runs in pieces (Berry stack)
def rx(hex, snr) T.rules["lorawan_node"](hex, "LoRaReceived", {"RSSI": -110, "SNR": snr != nil ? snr : 8}) end

# ---------------------------------------------------------------- self test with the real AES
var A = boot()
var N = A.node
var r = cmd("LwSelfTest")
check(r["LwSelfTest"]["ok"] == true, "LwSelfTest with a real AES: RFC 4493 CMAC and LoRaWAN MIC/encryption vectors pass")

# ---------------------------------------------------------------- region EU868: defaults and limits
web(2, "/lw_keys", {"j": json.dump({"deveui": "BA00000000000001", "joineui": "0000000000000000", "appkey": K})})
r = cmd("LwRegion EU868")
var R = r["LwRegion"]["Radio"]
check(r["LwRegion"]["Region"] == "EU868" && R["Frequency"] == 868.1 && R["SpreadingFactor"] == 12 && R["OutputPower"] == 14 && R["Region"] == 0, "LwRegion EU868: 868.1 MHz, SF12, 14 dBm, driver region 0")
check(size(T.lora) == 0, "switching the region while off sends nothing")
check(string.find(cmd('LwRadio {"OutputPower":15}')["LwRadio"], "refused") == 0, "EU868: 15 dBm refused")
check(string.find(cmd('LwRadio {"Frequency":869.525}')["LwRadio"], "refused") == 0, "EU868: 869.525 MHz (RX2 only) refused for transmitting")
check(string.find(cmd('LwRadio {"Frequency":868.6}')["LwRadio"], "refused") == 0, "EU868: 868.6 MHz (channel edge above 868.6) refused")
check(string.find(cmd('LwRadio {"Frequency":433.175}')["LwRadio"], "refused") == 0, "EU868: 433.175 MHz refused")
check(string.find(cmd('LwRadio {"Frequency":863.5}')["LwRadio"], "refused") == 0, "EU868: 863.5 MHz (sub-band not in the plan) refused")
check(cmd('LwRadio {"Frequency":867.1}')["LwRadio"]["Frequency"] == 867.1, "EU868: 867.1 MHz accepted")
cmd('LwRadio {"Frequency":868.1}')
check(N.in_band(868.5) && N.in_band(867.1) && !N.in_band(868.7) && !N.in_band(866.9), "band edges: 867.1 and 868.5 inside, 866.9 and 868.7 outside")

# ---------------------------------------------------------------- on (stock firmware): the LoRaConfig frame counts
r = cmd("LwEnable 1")
var c0 = lcfg()[0]
check(r["LwEnable"] == "ON" && c0["Frequency"] == 868.1 && c0["SpreadingFactor"] == 12 && c0["OutputPower"] == 14 && c0["Region"] == 0 && T.lora[0] == "LoRaOption6 1", "on: inverted RX, one LoRaConfig 868.1/SF12/14 dBm")
check(N.airtime(0) == 664 && N.stats["cfg_frames"] == 1 && A.next_tx_ms() >= 66000 && A.next_tx_ms() <= 66400, "stock firmware: its empty frame (664 ms at SF12) is counted, next frame after " + str(A.next_tx_ms()) + " ms (1 %)")
check(N.airtime(23) == 1483, "Join Request at SF12: 1483 ms on air")
var st = A.status()
check(st["region"] == "EU868" && st["duty_pct"] == 1.0 && st["limits"] == "867.00-868.60 MHz, 14 dBm", "status: region, 1 % duty cycle, limits")

# ---------------------------------------------------------------- joins: 1 %, >= 180 s apart, stop after 8
T.run(70)
N.st["devnonce"] = 6
A.send(2, bytes("01"))
T.run(0.1)
check(size(sends()) == 1 && size(last_phy()) == 23 && N.joining[0] == 7, "Join Request (DevNonce 7) after the duty-cycle wait")
check(size(lcfg()) == 1, "stock firmware: no retune (Join Request on 868.1 MHz, no LoRaConfig)")
runl(1800)
var s = sends()
var ok = true
for i : 1 .. size(s) - 1 if s[i][0] - s[i - 1][0] < 180000 ok = false end end
check(ok && size(s) == 4, "unanswered: " + str(size(s)) + " Join Requests in 30 min, at least 180 s apart")
check(A.air_hour(T.ms) <= 36000, "airtime in the last hour " + str(A.air_hour(T.ms)) + " ms <= 36 s (1 %)")
runl(20000)
check(size(sends()) == 8 && !A.want_join && string.find(str(A.err), "8 Join Requests unanswered") == 0, "stops after 8 unanswered Join Requests: " + str(A.err))
check(A.send(2, bytes("01")) == "not joined", "send: not joined")
runl(7200)
check(size(sends()) == 8 && A.status()["join_stop"], "after the stop no Join Request in 2 h, not even on send()")

# ---------------------------------------------------------------- Join Accept with CFList (independent vector)
N.st["devnonce"] = 6
r = cmd("LwJoin")
T.run(0.1)
check(r["LwJoin"] == "started" && size(sends()) == 9 && N.joining[0] == 7 && !A.status()["join_stop"], "LwJoin: joins again at once (DevNonce 7)")
rx(JA_CF)
var ss = N.st
check(N.joined() && ss["devaddr"] == 0x260B1234 && ss["nwkskey"] == NWK && ss["appskey"] == APP && ss["netid"] == 0x13, "Join Accept (TTN style, CFList) accepted: DevAddr 260B1234, NwkSKey and AppSKey = the independent vector")
check(ss["rx1_delay"] == 5 && ss["rx2_dr"] == 3 && ss["rx1_dro"] == 0, "DLSettings RX2 DR3, RX1DROffset 0, RxDelay 5 s stored")
check(ss["ch"] == [868.1, 868.3, 868.5, 867.1, 867.3, 867.5, 867.7, 867.9] && ss["chm"] == 0xFF, "CFList: 867.1-867.9 MHz added, 8 channels enabled")
check(json.load(rd(NF))["rx1_delay"] == 5, "session MAC settings saved")
var mic_bad = bytes(JA_CF) mic_bad[5] = mic_bad[5] ^ 1
N.joining = [7, T.ms]
var mf = N.stats["mic_fail"]
rx(mic_bad.tohex())
check(N.stats["mic_fail"] == mf + 1 && ss["devaddr"] == 0x260B1234, "a corrupted Join Accept fails the MIC and changes nothing")
N.joining = nil

# ---------------------------------------------------------------- MAC commands in FOpts, answers in the next uplink (vector)
var dl = []
A.on_downlink(3, def (p, pl, info) dl.push([p, pl]) end)
rx(DN0, 8)
check(size(dl) == 1 && dl[0][1] == bytes("C0FFEE"), "downlink FPort 3 with MAC commands in FOpts: payload delivered")
check(ss["chm"] == 0xFF && ss["pwr"] == 1 && ss["rx1_delay"] == 5 && ss["mac_sticky"] == ["08"] && ss["mac_up"] == ["0307", "060008"], "LinkADRReq (DR0 ok, ChMask, TXPower 1), DevStatusReq (margin 8), RXTimingSetupReq: answers queued")
check(N.power() == 14, "TXPower index 1 = 14 dBm (16 - 2), not above 14")
T.run(A.next_tx_ms() / 1000.0 + 1)
A.send(2, bytes("010203"))
T.run(0.1)
check(last_phy() == bytes(UP0), "uplink FCnt 0 with FOpts 08 0307 060008 = the independent vector byte for byte")
check(ss["mac_up"] == [] && ss["mac_sticky"] == ["08"], "after the uplink: one-time answers gone, RXTimingSetupAns stays (sticky)")
T.run(A.next_tx_ms() / 1000.0 + 1)
A.send(2, bytes("04"))
T.run(0.1)
check(last_phy()[5] == 0x01 && last_phy()[8] == 0x08, "sticky answer repeated in the next uplink (FOptsLen 1)")
# FPort 0: MAC commands in the encrypted FRMPayload, one refused, one unknown at the end
rx(DN1, -3)
check(ss["mac_sticky"] == ["0507"] && ss["mac_up"] == ["0701", "04"] && ss["rx2_f"] == 869.525 && ss["rx2_dr"] == 3 && N.stats["mac_unknown"] == 1, "FPort 0: RXParamSetupReq (sticky 0507), NewChannelReq 868.8 MHz refused (0701), DutyCycleReq (04), unknown 0x7F stops parsing")
check(ss["ch"] == [868.1, 868.3, 868.5, 867.1, 867.3, 867.5, 867.7, 867.9], "refused NewChannelReq added no channel")
T.run(A.next_tx_ms() / 1000.0 + 1)
A.send(2, bytes("05"))
T.run(0.1)
check(last_phy()[5] == 0x05 && last_phy()[8 .. 12] == bytes("0507070104"), "next uplink: FOpts 0507 0701 04")
rx(DN1, -3)
check(N.stats["down"] == 2, "replayed downlink (FCnt 1 again) ignored")
# a block of two LinkADRReq, ChMaskCntl 6 = all on; a DR change is refused (ADR off: the radio's DR stays)
N.mac(bytes("03500000610350000061"), {"SNR": 1})
check(ss["mac_up"][-2 ..] == ["0305", "0305"], "LinkADRReq block asking DR5: both answered 0305 (DR refused, nothing applied)")
N.mac(bytes("030F00006F"), {"SNR": 1})
check(ss["mac_up"][-1] == "0307" && ss["chm"] == 0xFF, "LinkADRReq DR/TXPower 15 (keep), ChMaskCntl 6: 0307")
N.mac(bytes("0603"), nil)
check(ss["mac_up"][-1] == "060000", "DevStatusReq without SNR: margin 0; a stray byte after it is ignored")
N.mac(bytes("0703184F8405"), nil)
check(ss["mac_up"][-1] == "0702", "NewChannelReq with a bad DR range (min > max): 0702")
N.mac(bytes("0708184F8450"), nil)
check(ss["mac_up"][-1] == "0703" && ss["ch"][8] == 867.1 && (ss["chm"] >> 8) & 1, "NewChannelReq channel 8 at 867.1 MHz: 0703, channel added")
N.mac(bytes("070800000050"), nil)
check(ss["mac_up"][-1] == "0703" && ss["ch"][8] == 0 && !((ss["chm"] >> 8) & 1), "NewChannelReq frequency 0: channel 8 removed")
N.mac(bytes("0900"), nil)
check(ss["mac_up"][-1] == "0703", "TxParamSetupReq (not used in EU868): ignored, no answer")
var wdc = N.dc()
N.mac(bytes("0408"), nil)
check(N.dc() == 256 && wdc == 100, "DutyCycleReq 8: 1/256 duty cycle from now on")
N.mac(bytes("0400"), nil)
check(N.dc() == 100, "DutyCycleReq 0: back to the region's 1 %")

# ---------------------------------------------------------------- retune (fixed firmware): channels, RX1/RX2
ss["mac_up"] = [] ss["mac_sticky"] = []
cmd("LwRetune 1")
T.run(A.next_tx_ms() / 1000.0 + 1)
var nl = size(T.lora)
var fs = {}
for i : 1 .. 12
  A.send(2, bytes("06"))
  T.run(A.next_tx_ms() / 1000.0 + 1)
end
var hop_ok = true
var last_f = T.lora_cfg["Frequency"]
for e : T.tl[nl ..]
  if string.find(e[1], "LoRaConfig ") == 0 var j = json.load(string.split(e[1], " ", 1)[1]) if j.contains("Frequency") last_f = j["Frequency"] end end
  if string.find(e[1], "LoRaSend5 ") == 0 fs[last_f] = true if !N.in_band(last_f) || T.lora_cfg["OutputPower"] > 14 hop_ok = false end end
end
check(hop_ok && size(fs) >= 4, "retune: uplinks hop over the 8 channels, all inside 867.0-868.6 MHz, <= 14 dBm (" + str(size(fs)) + " channels used)")
# RX2: forced (LwRx 2): the radio moves to 869.525 MHz SF9 just before RxDelay + 1 s
cmd("LwRx 2")
T.run(A.next_tx_ms() / 1000.0 + 1)
var t0 = size(T.tl)
A.send(2, bytes("07"))
T.run(0.1)
var tx_ms = sends()[-1][0]
T.run(10)
var rx2 = nil
for e : T.tl[t0 ..] if string.find(e[1], "LoRaConfig ") == 0 var j = json.load(string.split(e[1], " ", 1)[1]) if j.find("Frequency") == 869.525 rx2 = [e[0] - tx_ms, j] end end end
check(rx2 != nil && rx2[1]["SpreadingFactor"] == 9 && rx2[0] >= 5800 && rx2[0] <= 6000, "LwRx 2: RX2 869.525 MHz SF9 set " + str(rx2 != nil ? rx2[0] : nil) + " ms after the uplink (RxDelay 5 s + 1 s)")
check(T.lora_cfg["Frequency"] == 869.525 && A.send(2, bytes("08")) == nil, "listening on RX2 (not a transmit frequency)")
T.run(A.next_tx_ms() / 1000.0 + 1)
check(N.in_band(lcfg()[-1].find("Frequency", T.lora_cfg["Frequency"])) && N.in_band(T.lora_cfg["Frequency"]), "the next uplink retunes back into the band first (driver check passes)")
cmd("LwRx 0")
T.run(A.next_tx_ms() / 1000.0 + 10)                   # the last uplink's RX2 window is over
# auto: joins alternate RX1 / RX2
N.forget()
A.join_n = 0 A.next_join = nil
var j0 = size(T.tl)
var js = size(sends())
cmd("LwJoin")
T.run(10)
var tune2 = false
for e : T.tl[j0 ..] if string.find(e[1], "869.525") >= 0 tune2 = true end end
check(!tune2 && size(sends()) == js + 1 && [868.1, 868.3, 868.5].find(T.lora_cfg["Frequency"]) != nil, "auto, 1st Join Request: on a join channel, listens in RX1 (no RX2 tune)")
j0 = size(T.tl)
N.st["devnonce"] = 6                                  # the 2nd Join Request uses DevNonce 7 (the vector's)
js = size(sends())
for i : 1 .. 400 if size(sends()) > js break end T.run(1) end
T.run((sends()[-1][0] + 6000 - T.ms) / 1000.0)        # RX2 opens 6 s after the Join Request
for e : T.tl[j0 ..] if string.find(e[1], "869.525") >= 0 tune2 = true end end
check(tune2 && N.rxw == 2 && T.lora_cfg["SpreadingFactor"] == 12 && N.joining != nil && N.joining[0] == 7, "auto, 2nd Join Request: listens in RX2 (869.525 MHz, SF12 = DR0 as TTN sends the Join Accept there) when the window opens")
rx(JA_CF)
check(N.joined() && N.st["rxw"] == 2 && N.use_rx2(false), "Join Accept received in RX2: RX2 becomes the window for data downlinks (auto)")

# ---------------------------------------------------------------- restart: region, retune, session MAC settings kept
var fc = N.st["fcnt"]
T.lora = [] T.tl = [] T.drivers = [] T.rules = {} T.timers = {}
A = boot()
N = A.node
T.run(30)
check(A.on() && N.joined() && N.region() == "EU868" && N.retune() && N.st["rx1_delay"] == 5 && N.st["ch"][3] == 867.1 && N.stats["join_req"] == 0, "after a restart: EU868, retune, session and its MAC settings restored, no join")
T.run(A.next_tx_ms() / 1000.0 + 1)
A.send(2, bytes("09"))
T.run(0.1)
check(last_phy().get(6, 2) == fc, "frame counter continues (" + str(fc) + ")")
# duty cycle across a restart (restore_dc at boot): with a valid clock the rest of the last frame's 1 % off-time,
# without one (no NTP) all of it. The mock's clock is a float, so the times are set as integers here.
T.run(A.next_tx_ms() / 1000.0 + 1)
A.send(2, bytes("0A"))
T.run(0.1)
var air = N.airtime(size(last_phy()))
check(json.load(rd(NF))["last_tx"][1] == air, "the last frame's airtime is saved with the state (" + str(air) + " ms)")
var utc0 = T.utc
T.utc = 1797600000
N.st["last_tx"] = [1797599990, air] N.next_tx = 0
N.restore_dc()
check(N.tx_wait() == air * 100 - 10000, "restart 10 s after a frame: waits the rest of its off-time (" + str(N.tx_wait()) + " ms)")
T.utc = 1000
N.next_tx = 0
N.restore_dc()
check(N.tx_wait() == air * 100, "restart without a valid clock: waits the whole off-time (" + str(N.tx_wait()) + " ms)")
T.utc = utc0
T.lora = [] T.tl = [] T.drivers = [] T.rules = {} T.timers = {}
A = boot()
N = A.node
check(A.next_tx_ms() > 0 && N.stats["tx"] == 0, "after a real reboot the node waits too (" + str(A.next_tx_ms()) + " ms)")

# ---------------------------------------------------------------- back to EU433: the bridge setup as before
r = cmd("LwRegion EU433")
R = r["LwRegion"]["Radio"]
check(R["Frequency"] == 433.175 && R["OutputPower"] == 2 && R["SpreadingFactor"] == 9 && !N.joined() && !N.retune(), "LwRegion EU433: 433.175 MHz, 2 dBm, SF9, session forgotten, no retune (single channel)")
check(string.find(cmd('LwRadio {"OutputPower":11}')["LwRadio"], "refused") == 0 && string.find(cmd('LwRadio {"Frequency":868.1}')["LwRadio"], "refused") == 0, "EU433 limits again: 11 dBm and 868.1 MHz refused")

seen.push(rd(NF)) seen.push(global._logs.concat("\n"))
var all = seen.concat("\n")
check(string.find(all, K) < 0 && string.find(string.tolower(all), string.tolower(K)) < 0, "no route, command, state file or log line contains the AppKey")
print(format("%i checks, %i failed", global._n, global._fails))
if global._fails == 0 print("all passed") end
