# Host test of the lorawan app: lorawan.be (API), lorawan_node.be, lorawan_ui.be, with mocks of tasmota
# (time injected: millis/utc advance only in run()), webserver and crypto (test/berry/mock). Key and state
# files are redirected to a temporary directory by run_berry_test.sh (global._OUT).
import global
import json
import string
import sys
import os
sys.path().push(global._TEST + "/mock")
global._fails = 0
global._n = 0
def check(c, m)
  global._n = global._n + 1
  if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end
end
global._logs = []
global.log = def (s, l) global._logs.push(str(s)) if global.contains("_verbose") print("LOG " + s) end end

class tasmota_cls
  var ms, utc, timers, cmds, resp, drivers, wd, lora, lora_cfg, rules
  def init() self.ms = 100000 self.utc = 1797530000 self.timers = {} self.cmds = {} self.drivers = [] self.wd = ""
    self.lora = [] self.rules = {}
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

# ---------------------------------------------------------------- installed, no keys, off
var A = boot()
check(A != nil && A.api == 1 && global.lorawan == A, "app loads, global.lorawan with api 1")
check(size(T.lora) == 0 && !A.on() && !A.started, "installed without keys and state: off, no radio command at all")
var st = json.load(web(1, "/lw_st"))
check(st["on"] == false && st["keys"] == false && st["joined"] == false && st["api"] == 1 && st["radio_ok"] == true, "/lw_st: off, no keys, radio settings inside the limits")
check(A.send(20, bytes("01")) == "off" && !A.ready(), "send while off: \"off\"")
check(A.send(0, bytes("01")) == "bad port" && A.send(224, bytes("01")) == "bad port" && A.send(20, "01") == "payload must be bytes", "bad port / payload type refused")
var r = cmd("LwEnable 1")
check(r["LwEnable"] == "no keys" && size(T.lora) == 0 && A.on() && !A.started, "LwEnable 1 without keys: stays silent (\"no keys\")")
check(A.send(20, bytes("01")) == "no keys", "send without keys: \"no keys\"")
cmd("LwEnable 0")
T.run(120)
check(size(T.lora) == 0, "120 s idle: nothing sent")

# ---------------------------------------------------------------- keys: write-only route
check(json.load(web(2, "/lw_keys", {"j": json.dump({"deveui": "70B3D57ED00000FE", "joineui": "0000000000000000", "appkey": "XYZ"})}))["err"] != nil && !os.path.exists(KF), "bad AppKey refused, no key file")
check(json.load(web(2, "/lw_keys", {"j": json.dump({"deveui": "0000000000000000", "joineui": "0000000000000000", "appkey": FAKE})}))["err"] != nil, "DevEUI all zeros refused")
check(json.load(web(2, "/lw_keys", {"j": "{bad"}))["err"] == "bad json", "bad JSON refused")
var kr = json.load(web(2, "/lw_keys", {"j": json.dump({"deveui": "70b3d57e:d0:00:00:fe", "joineui": "0000000000000000", "appkey": string.tolower(FAKE)})}))
check(kr["st"]["keys"] == true && kr["st"]["deveui"] == "70B3D57ED00000FE" && kr["st"]["on"] == false, "keys saved (lower case, colons): keys yes, DevEUI shown, still off")
check(json.load(rd(KF))["AppKey"] == FAKE && json.load(rd(KF))["DevEUI"] == "70B3D57ED00000FE" && size(json.load(rd(KF))) == 3, "key file format unchanged: DevEUI, JoinEUI, AppKey (upper case hex)")
check(size(T.lora) == 0, "keys alone send nothing")

# ---------------------------------------------------------------- on: radio set once, no join without demand
ev = []
A.on_event(def (e, i) ev.push([e, i]) end)
var bad_cb = def (e, i) raise "boom", "handler error" end
A.on_event(bad_cb)
st = json.load(web(2, "/lw_do", {"j": '{"act":"on"}'}))["st"]
check(st["on"] && st["started"] && T.lora[0] == "LoRaOption6 1" && T.lora[1] == "LoRaSend4" && string.find(T.lora[2], "LoRaConfig {") == 0 && size(T.lora) == 3, "switched on (page): inverted RX, raw mode, one LoRaConfig: " + str(T.lora))
check(T.lora_cfg["Frequency"] == 433.175 && T.lora_cfg["OutputPower"] == 2 && T.lora_cfg["SpreadingFactor"] == 9 && T.lora_cfg["Bandwidth"] == 125, "radio 433.175 MHz, 2 dBm, SF9, 125 kHz")
check(json.load(rd(NF))["on"] == true, "on/off saved in /lorawan_state.json")
T.run(600)
check(txs() == 0 && !A.node.joined(), "on, keys, no session, no consumer: no Join Request in 10 min")

# ---------------------------------------------------------------- join on demand, back-off
check(A.send(20, bytes("0102")) == "not joined", "send while not joined: \"not joined\"")
T.run(0.1)
check(txs() == 1 && size(last_phy()) == 23 && A.node.joining != nil, "... and the app sends a Join Request (23 bytes)")
check(A.send(20, bytes("0102")) == "busy", "send while joining: \"busy\"")
T.run(10)
check(size(evs("join failed")) == 1 && evs("join failed")[0]["reason"] == "no Join Accept" && size(global._logs.concat("\n")) > 0, "no answer: \"join failed\" event (a raising handler does not stop the others)")
check(string.find(global._logs.concat("\n"), "event handler") >= 0, "the raising handler is logged")
T.run(45)
check(txs() == 1, "no second Join Request 55 s after the first")
T.run(10)
check(txs() == 2, "second Join Request after the 60 s back-off")
T.run(100)
check(txs() == 2, "third not before 120 s")
T.run(30)
check(txs() == 3, "third after 120 s more")
# a hold also holds the Join Request
A.hold("cam", 400000)
T.run(330)
check(txs() == 3 && A.status()["holds"] == ["cam"], "a hold keeps the Join Request back (300 s back-off passed)")
A.release("cam")
T.run(0.1)
check(txs() == 4, "release: Join Request at once")
var N = A.node
var body = bytes("010203" + "130000" + "04030201" + "00" + "01")       # JoinNonce, NetID, DevAddr 0x01020304 (LE), DLSettings, RxDelay
def accept() T.rules["lorawan_node"]("20" + (body + N.mic4(N.appkey, bytes("20") + body)).tohex(), "LoRaReceived", {"RSSI": -55, "SNR": 9.5}) end
accept()
check(N.joined() && N.st["devaddr"] == 0x01020304 && size(evs("joined")) == 1 && evs("joined")[0]["devaddr"] == "01020304", "Join Accept: joined, \"joined\" event, DevAddr 01020304")
check(A.ready() && A.status()["fcnt"] == 0 && A.status().find("next_join_s") == nil, "ready(), FCnt 0")

# ---------------------------------------------------------------- send, sent event, payload
var n0 = txs()
check(A.send(20, bytes("AABBCC")) == nil, "send: queued (nil)")
check(txs() == n0, "not sent synchronously")
T.run(A.next_tx_ms() / 1000.0 + 0.1)
var phy = last_phy()
check(txs() == n0 + 1 && size(phy) == 16 && phy[8] == 20 && phy.get(6, 2) == 0, "sent: 16 bytes, FPort 20, FCnt 0")
check(N.crypt(bytes(N.st["appskey"]), N.st["devaddr"], 0, 0, phy[9 .. 11]) == bytes("AABBCC"), "FRMPayload decrypts to the payload")
var se = evs("sent")
check(size(se) == 1 && se[0]["fport"] == 20 && se[0]["fcnt"] == 0 && se[0]["size"] == 3 && se[0]["airtime_ms"] > 100, "\"sent\" event: FPort 20, FCnt 0, 3 bytes, airtime " + str(se[0]["airtime_ms"]) + " ms")
check(json.load(rd(NF))["fcnt"] == 1, "FCnt saved with the uplink")
check(A.next_tx_ms() > 1000, "next_tx_ms(): duty cycle wait " + str(A.next_tx_ms()) + " ms")
# duty cycle: a second frame waits, opts now refuses
check(A.send(99, bytes("01"), {"now": true}) == "duty cycle", "opts now during the duty-cycle gap: \"duty cycle\"")
var w = A.next_tx_ms()
check(A.send(99, bytes("01")) == nil, "send FPort 99: queued")
T.run(w / 1000.0 - 0.2)
check(txs() == n0 + 1 && A.status()["queue"] == [99], "waits for the duty cycle")
T.run(0.5)
check(txs() == n0 + 2 && last_phy()[8] == 99, "FPort 99 sent when the duty cycle allows")
# replaced by newer
T.run(A.next_tx_ms() / 1000.0 + 1)
A.hold("x")
A.send(30, bytes("11"))
A.send(30, bytes("2222"))
T.run(1)
check(txs() == n0 + 2 && A.status()["queue"] == [30], "held: one frame waits for FPort 30")
A.release("x")
T.run(0.1)
phy = last_phy()
check(txs() == n0 + 3 && phy[8] == 30 && size(phy) == 15 && N.crypt(bytes(N.st["appskey"]), N.st["devaddr"], phy.get(6, 2), 0, phy[9 .. 10]) == bytes("2222"), "only the newer FPort 30 frame was sent")
T.run(30)
check(txs() == n0 + 3, "and nothing more")
# fairness: port 40 re-queues all the time, port 41 still gets through
var p40 = 0, p41 = 0
var fair = def (e, i) if e == "sent" if i["fport"] == 40 p40 += 1 A.send(40, bytes("40")) elif i["fport"] == 41 p41 += 1 end end end
A.on_event(fair)
A.send(40, bytes("40"))
T.run(0.1)
A.send(41, bytes("41"))
T.run(30)
check(p40 >= 2 && p41 == 1, "fair: FPort 41 sent while FPort 40 re-queues after every uplink (40: " + str(p40) + ", 41: " + str(p41) + ")")
A.remove_handler(fair)
A.queue = {}
check(A.ev_cbs.find(fair) == nil, "remove_handler removes the event handler")
check(A.status()["airtime_1h_ms"] > 0 && A.status()["airtime_1h_ms"] < 36000, "airtime in the last hour: " + str(A.status()["airtime_1h_ms"]) + " ms (< 10 %)")

# ---------------------------------------------------------------- holds time out
T.run(10)
A.hold("crashed", 5000)
A.send(50, bytes("50"))
T.run(4)
check(A.status()["queue"] == [50] && txs() > 0 && last_phy()[8] != 50, "hold of 5 s: frame waits")
T.run(2)
check(last_phy()[8] == 50 && string.find(global._logs.concat("\n"), "hold 'crashed' timed out") >= 0, "the hold ends by itself after 5 s (logged), frame sent")
A.hold("long", 99999999)
check(A.holds["long"] - T.ms == 600000, "a hold is at most 10 min")
A.release("long")
A.hold("default")
check(A.holds["default"] - T.ms == 60000, "default hold 60 s")
A.release("default")
A.release("never-held")
# ttl
T.run(10)
A.hold("t")
A.send(60, bytes("60"), {"ttl": 3})
T.run(5)
A.release("t")
T.run(1)
check(last_phy()[8] != 60 && evs("send failed")[-1]["fport"] == 60 && evs("send failed")[-1]["reason"] == "expired", "ttl 3 s: dropped with \"send failed\" (expired)")

# ---------------------------------------------------------------- refusal outside the band / above 10 dBm
T.run(10)
var nb = txs()
T.lora_cfg["Frequency"] = 868.1
check(A.send(20, bytes("01")) == nil, "radio changed behind the app's back: still queued ...")
T.run(1)
check(txs() == nb && evs("send failed")[-1]["reason"] == "radio outside limits" && string.find(str(A.err), "outside") >= 0, "... but not sent (LoRaConfig checked before every frame): " + str(A.err))
T.lora_cfg["Frequency"] = 433.175 T.lora_cfg["OutputPower"] = 14
A.send(20, bytes("01")) T.run(1)
check(txs() == nb && string.find(str(A.err), "dBm") >= 0, "14 dBm: refused")
T.lora_cfg["OutputPower"] = 2
A.send(20, bytes("01")) T.run(1)
check(txs() == nb + 1 && A.err == nil, "back at 2 dBm: sent")
N.st["radio"] = {"OutputPower": 20}
check(A.send(20, bytes("01")) == "radio outside limits" && !A.ready() && N.tx(bytes("00")) == false && N.uplink(20, bytes("00")) == "radio refused", "state file edited to 20 dBm: send, the node's tx() and uplink() refuse")
N.st.remove("radio")
r = cmd('LwRadio {"OutputPower":11}')
check(string.find(r["LwRadio"], "refused") == 0 && N.st.find("radio") == nil, "LwRadio 11 dBm refused")
r = cmd('LwRadio {"Frequency":868.1}')
check(string.find(r["LwRadio"], "refused") == 0, "LwRadio 868.1 MHz refused")
r = cmd('LwRadio {"Frequency":"x"}')
check(string.find(r["LwRadio"], "refused") == 0, "LwRadio with a text frequency refused")
var nl = size(T.lora)
r = cmd('LwRadio {"OutputPower":3}')
check(r["LwRadio"]["OutputPower"] == 3 && string.find(T.lora[-1], "LoRaConfig {") == 0 && size(T.lora) == nl + 3 && T.lora_cfg["OutputPower"] == 3, "LwRadio 3 dBm accepted and applied (one LoRaConfig)")
cmd('LwRadio {"OutputPower":2}')
check(A.max_len(9) == 115 && A.send(20, bytes().resize(116)) == "too long", "payload above 115 bytes at SF9: \"too long\"")

# ---------------------------------------------------------------- downlinks
var dl = []
var dcb = def (p, pl, info) dl.push([p, pl, info]) end
A.on_downlink(5, dcb)
var dany = []
A.on_downlink(nil, def (p, pl, info) dany.push(p) end)
def down(mt, fc, port, plain, badmic)
  var da = N.st["devaddr"]
  var m = bytes() m.add(mt << 5, 1) m.add(da, 4) m.add(0, 1) m.add(fc & 0xFFFF, 2) m.add(port, 1)
  m = m .. N.crypt(bytes(N.st["appskey"]), da, fc, 1, plain)
  var mic = N.frame_mic(bytes(N.st["nwkskey"]), da, fc, 1, m)
  if badmic mic[0] = mic[0] ^ 1 end
  m = m .. mic
  T.rules["lorawan_node"](m.tohex(), "LoRaReceived", {"RSSI": -60, "SNR": 8})
end
down(3, 0, 5, bytes("C0FFEE"))
check(size(dl) == 1 && dl[0][0] == 5 && dl[0][1] == bytes("C0FFEE") && dl[0][2]["fcnt"] == 0 && dl[0][2]["confirmed"] == false && dany == [5], "unconfirmed downlink on FPort 5 decrypted, delivered to its handler and the catch-all")
down(3, 1, 6, bytes("01"))
check(size(dl) == 1 && dany == [5, 6], "FPort 6: only the catch-all")
down(3, 2, 5, bytes("02"), true)
check(size(dl) == 1 && N.stats["mic_fail"] == 1, "wrong MIC: dropped")
down(3, 1, 5, bytes("03"))
check(size(dl) == 1, "replayed FCntDown: dropped")
down(5, 3, 5, bytes("04"))
check(size(dl) == 2 && dl[1][2]["confirmed"] && N.ack, "confirmed downlink: delivered, ACK pending")
T.run(A.next_tx_ms() / 1000.0 + 1)
A.send(20, bytes("05")) T.run(0.5)
check(last_phy()[5] == 0x20 && !N.ack, "next uplink carries ACK")
A.remove_handler(dcb)
down(3, 4, 5, bytes("05"))
check(size(dl) == 2 && json.load(rd(NF))["fcnt_down"] == 4, "removed downlink handler not called; FCntDown saved")

# ---------------------------------------------------------------- restart: session and on/off kept, no join
var fc = N.st["fcnt"]
var nj = N.stats["join_req"]
T.lora = []
T.drivers = []
T.rules = {}
T.timers = {}
A = boot()
N = A.node
T.run(30)
check(A.on() && A.started && N.joined() && N.st["fcnt"] == fc && N.stats["join_req"] == 0 && txs() == 0, "after a restart: on, session restored (FCnt " + str(fc) + "), no Join Request")
check(size(T.lora) == 3 && string.find(T.lora[2], "LoRaConfig {") == 0, "a restart sets the radio again (one LoRaConfig: the driver keeps the frequency with 1 decimal)")
A.send(20, bytes("06")) T.run(0.5)
check(last_phy().get(6, 2) == fc && json.load(rd(NF))["fcnt"] == fc + 1, "first uplink after the restart continues the frame counter")
# a state file of the ferraris app 1.6.0 (no "on" key): the app stays off until switched on
var old = json.load(rd(NF))
old.remove("on")
wr(NF, json.dump(old))
T.lora = [] T.drivers = [] T.rules = {} T.timers = {}
A = boot()
N = A.node
A.on_event(def (e, i) ev.push([e, i]) end)
T.run(60)
check(!A.on() && size(T.lora) == 0 && N.joined(), "1.6.0 state file (no \"on\"): session read, app off, no radio command")
check(A.send(20, bytes("07")) == "off", "send: \"off\"")
r = cmd("LwEnable 1")
T.run(1)
check(r["LwEnable"] == "ON" && size(T.lora) == 3 && N.stats["join_req"] == 0 && A.ready(), "upgrade step LwEnable 1: radio set, session reused, no join")
A.send(20, bytes("08")) T.run(0.5)
check(last_phy().get(6, 2) == fc + 1, "frame counter continues after the upgrade")

# ---------------------------------------------------------------- keys again: same keys keep the session, new ones forget it
T.run(10)
kr = json.load(web(2, "/lw_keys", {"j": json.dump({"deveui": "70B3D57ED00000FE", "joineui": "0000000000000000", "appkey": FAKE})}))
check(kr["st"]["joined"] == true && N.st["fcnt"] == fc + 2, "same keys again: session kept")
nj = txs()
kr = json.load(web(2, "/lw_keys", {"j": json.dump({"deveui": "70B3D57ED00000FD", "joineui": "0000000000000001", "appkey": FAKE2})}))
check(kr["st"]["joined"] == false && kr["st"]["deveui"] == "70B3D57ED00000FD" && txs() == nj, "new keys: session forgotten, no Join Request by itself")
check(A.send(20, bytes("09")) == "not joined", "send: not joined (join starts)")
T.run(0.5)
check(txs() == nj + 1 && N.joining != nil, "Join Request with the new keys")
T.run(10)
# LwJoin / LwForget / page actions
r = cmd("LwJoin")
T.run(A.next_tx_ms() / 1000.0 + 0.5)
check(r["LwJoin"] == "started" && txs() == nj + 2, "LwJoin: Join Request at once (no back-off)")
accept()
check(N.joined(), "joined")
r = cmd("LwForget")
check(r["LwForget"] == "done" && !N.joined(), "LwForget: session forgotten")
T.run(600)
check(txs() == nj + 2, "after LwForget nothing is sent without a consumer")
st = json.load(web(2, "/lw_do", {"j": '{"act":"join"}'}))["st"]
T.run(A.next_tx_ms() / 1000.0 + 0.5)
check(txs() == nj + 3, "page Join now: Join Request")
accept()
st = json.load(web(2, "/lw_do", {"j": '{"act":"forget"}'}))["st"]
check(st["joined"] == false, "page Forget session")
check(json.load(web(2, "/lw_do", {"j": '{"act":"x"}'}))["err"] == "unknown action", "page: unknown action refused")
cmd("LwJoin") T.run(A.next_tx_ms() / 1000.0 + 0.5) accept()
check(A.ready(), "joined again")
# off: queue dropped, radio silent
A.hold("y")
A.send(70, bytes("70"))
st = json.load(web(2, "/lw_do", {"j": '{"act":"off"}'}))["st"]
check(st["on"] == false && evs("send failed")[-1]["reason"] == "off" && !T.rules.contains("lorawan_node"), "page off: waiting frame dropped (\"send failed\": off), receive rule removed")
A.release("y")
nl = size(T.lora)
for i : 1 .. 10 A.send(20, bytes("01")) T.run(60) end
check(size(T.lora) == nl, "off: no radio command in 10 min of send() calls")
check(A.send(20, bytes("01")) == "off", "send while off: \"off\"")

# ---------------------------------------------------------------- self test, page, no secrets anywhere
r = cmd("LwSelfTest")
check(r["LwSelfTest"].contains("ok"), "LwSelfTest runs (vectors need the real AES: device only)")
seen.push(json.dump(cmd("LwNode")))
web(1, "/lw_st")
webserver.handlers["1/lorawan"]() var pg = webserver.take() seen.push(pg)
check(string.find(pg, "id=lka") >= 0 && string.find(pg, "/lw_keys") >= 0 && string.find(pg, "confirm(") < 0 && string.find(pg, "prefers-color-scheme:dark") >= 0, "page: key form, no confirm(), light/dark")
seen.push(rd(NF)) seen.push(global._logs.concat("\n"))
var all = seen.concat("\n")
check(string.find(all, FAKE) < 0 && string.find(string.tolower(all), string.tolower(FAKE)) < 0 && string.find(all, FAKE2) < 0,
      "no route, command, page, state file or log line contains an AppKey (" + str(size(all)) + " chars searched)")
print(format("%i checks, %i failed", global._n, global._fails))
if global._fails == 0 print("all passed") end
