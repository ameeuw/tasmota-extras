# Host test of ferraris_lw.be (FerrarisLw: settings, payload encoder, send policy; pure Berry) and of
# the bridge decoder bridge/LwDecoFerraris.be. Time is injected (ms), no Tasmota calls.
import global
import json
global._fails = 0
global._n = 0
def check(c, m)
  global._n = global._n + 1
  if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end
end
# maps compare by identity in Berry: compare their content
def meq(a, b)
  if !isinstance(a, map) || !isinstance(b, map) || size(a) != size(b) return false end
  for k : a.keys() if !b.contains(k) || a[k] != b[k] return false end end
  return true
end
def load_file(fn) var f = open(fn) var s = f.read() f.close() return compile(s)() end
class tasmota_cls def rtc() return {"local": 1797530000, "utc": 1797530000} end end
global.tasmota = tasmota_cls()            # names only: the pure class makes no Tasmota calls
global.log = def (s, l) end
var L = load_file(global._SRC + "/ferraris_lw.be")
check(L != nil && L.FPORT == 20 && L.VERSION == 1, "ferraris_lw.be loads (FPort 20, version 1)")

# ---------------------------------------------------------------- settings
var s = L.settings({})
check(meq(s, {"lw": false, "lw_space": 15, "lw_hb": 60}), "old config: LoRaWAN off, 15 min spacing, 60 min heartbeat")
s = L.settings({"lw": "yes", "lw_space": 0, "lw_hb": 99999})
check(meq(s, {"lw": false, "lw_space": 15, "lw_hb": 60}), "invalid values take their defaults: " + json.dump(s))
s = L.settings({"lw": true, "lw_space": 30, "lw_hb": 10})
check(s["lw_hb"] == 30, "heartbeat shorter than the spacing is raised to it")
check(L.validate({"lw_space": 0}, nil)[1] != nil && L.validate({"lw_space": 1441}, nil)[1] != nil && L.validate({"lw_space": 2.5}, nil)[1] != nil &&
      L.validate({"lw_space": "5"}, nil)[1] != nil && L.validate({"lw_hb": 4}, nil)[1] != nil && L.validate({"lw": 1}, nil)[1] != nil, "validate rejects out-of-range, fractional, text and non-bool values")
check(L.validate({"lw_space": 30, "lw_hb": 20}, nil)[1] != nil, "validate: heartbeat below the spacing")
check(L.validate({"lw_hb": 10}, L.settings({}))[1] != nil, "validate: heartbeat 10 against the saved spacing 15")
var v = L.validate({"lw": true, "lw_space": 5, "lw_hb": 30, "rois": []}, nil)
check(v[1] == nil && meq(v[0], {"lw": true, "lw_space": 5, "lw_hb": 30}), "validate passes good values, only its own keys")
# duty cycle: the shortest allowed spacing keeps a 27-byte uplink (226 ms at SF9/125 kHz) under 1 %
check(226.0 / (L.LIMITS["lw_space"][0] * 60000) < 0.01, "shortest spacing (1 min) stays under 1 % duty cycle")

# ---------------------------------------------------------------- encoder
var now = 1797530000
check(L.unit_exp(1) == 0 && L.unit_exp(10) == 1 && L.unit_exp(100) == 2 && L.unit_exp(1000) == 3 && L.unit_exp(1000000) == 6 &&
      L.unit_exp(100.0) == 2 && L.unit_exp(2.5) == 7 && L.unit_exp(0.1) == 7 && L.unit_exp(10000000) == 7 && L.unit_exp(nil) == 7, "unit exponent")
# worked example of the README: row I nothing accepted, row II 020036 confirmed 7.5 min ago, heartbeat
var acc = [{"value": nil, "time": nil, "corrected": false}, {"value": 20036, "time": now - 450, "corrected": false}]
var p = L.encode(acc, 100, now, false, false, [[nil, false], [20036, false]])
check(p.tohex() == "1202000000FFFF00004E44000701", "golden, n = 2 heartbeat: " + p.tohex())
check(size(p) == 14 && size(p) + 13 == 27, "n = 2: 14 bytes payload, 27 bytes on air")
p = L.encode(acc, 100, now, true, true, nil)
check(p.tohex() == "121A000000FFFF00004E44000705", "golden, n = 2 start + event, row II new: " + p.tohex())
p = L.encode([{"value": 59505, "time": now, "corrected": true}], 1000, now, true, false, [[59504, false]])
check(p.tohex() == "110B00E871000007", "golden, n = 1, 1 kWh unit, corrected + new: " + p.tohex())
p = L.encode([{"value": nil}, {"value": nil}], 100, now, false, false, [[nil, false], [nil, false]])
check(p.tohex() == "1202000000FFFF00000000FFFF00", "nothing accepted: zero counts, age unknown, status 0: " + p.tohex())
p = L.encode([{"value": 5, "time": now - 70000 * 60}], 1, now, false, false, nil)
check(p[2 .. 7].tohex() == "000005FFFE05", "age saturates at 65534 min: " + p.tohex())
p = L.encode([{"value": 5, "time": now + 600}], 1, now, false, false, nil)
check(p[5 .. 6].tohex() == "0000", "time ahead of the clock: age 0")
p = L.encode([{"value": 5, "time": now}], 1, nil, false, false, nil)
check(p[5 .. 6].tohex() == "FFFF", "clock not set: age unknown")
p = L.encode([{"value": 0x1000005, "time": now}], 1, now, false, false, nil)
check(p[2 .. 7].tohex() == "00000500000D", "count above 0xFFFFFF: sent mod 2^24, overflow bit")
p = L.encode([{"value": 7, "time": now}], 2.5, now, false, false, nil)
check(p[1] == 0x07, "unit not a power of ten: e = 7")
var many = []
for i : 1 .. 16 many.push({"value": i, "time": now}) end
p = L.encode(many, 100, now, false, false, nil)
check(p[0] == 0x1F && size(p) == 92, "at most 15 registers (92 bytes)")

# ---------------------------------------------------------------- decoder (bridge)
global.LwDeco = nil
load_file(global._BRIDGE + "/LwDecoFerraris.be")
var D = global.LwDeco
check(D != nil && D.hashCheck == false, "decoder loads, no duplicate-payload filter")
var d = D.decodeUplink("ferraris", 2, -50, 20, bytes("1202000000FFFF00004E44000701"))
check(d["Version"] == 1 && d["Event"] == false && d["Start"] == false && d["WhPerCount"] == 100 && size(d["Registers"]) == 2, "decode header: " + json.dump(d))
check(meq(d["Registers"][0], {"Register": 1, "Accepted": false, "New": false}), "decode: row I nothing accepted")
check(meq(d["Registers"][1], {"Register": 2, "Accepted": true, "Count": 20036, "Wh": 2003600, "kWh": "2003.6", "AgeMin": 7, "Corrected": false, "New": false}), "decode: row II = 2003.6 kWh, 7 min: " + json.dump(d["Registers"][1]))
d = D.decodeUplink("ferraris", 2, -50, 20, bytes("110B00E871000007"))
check(d["Event"] && d["Registers"][0]["kWh"] == "59505" && d["Registers"][0]["Corrected"] && d["Registers"][0]["New"], "decode n = 1, 1 kWh unit")
d = D.decodeUplink("ferraris", 2, -50, 20, L.encode([{"value": 5, "time": now}], 1, now, false, false, nil))
check(d["Registers"][0]["kWh"] == "0.005" && d["Registers"][0]["Wh"] == 5, "decode 1 Wh unit: 0.005 kWh")
d = D.decodeUplink("ferraris", 2, -50, 20, L.encode([{"value": 123456, "time": now}], 10, now, false, false, nil))
check(d["Registers"][0]["kWh"] == "1234.56", "decode 10 Wh unit: 1234.56 kWh")
d = D.decodeUplink("ferraris", 2, -50, 20, L.encode([{"value": 7, "time": now}], 2.5, now, false, false, nil))
check(d.find("WhPerCount") == nil && d["Registers"][0]["Count"] == 7 && d["Registers"][0].find("kWh") == nil, "decode unknown unit: counts only")
d = D.decodeUplink("ferraris", 2, -50, 20, bytes("1202000000"))
check(d.find("Error") != nil, "decode: wrong length -> Error")
d = D.decodeUplink("ferraris", 2, -50, 20, bytes("2202000000FFFF00004E44000701"))
check(d.find("Error") != nil, "decode: unknown version -> Error")
d = D.decodeUplink("ferraris", 2, -50, 2, bytes("01"))
check(meq(d, {"Device": "Ferraris reader"}), "decode: other FPort -> base fields only")
check(D.add_web_sensor() != "", "web sensor line")

# ---------------------------------------------------------------- policy
def ctx(joined, acc, extra)
  var c = {"busy": false, "joined": joined, "joining": false, "tx_wait": 0, "acc": acc, "ok": true}
  if extra != nil for k : extra.keys() c[k] = extra[k] end end
  return c
end
var M = 60000
var P = L(L.settings({"lw": true}), 0)
var A = [{"value": nil}, {"value": 20036, "time": now, "corrected": false}]
check(P.decide(10000, ctx(false, A)) == nil, "nothing in the first 20 s after start")
check(P.decide(20000, ctx(false, A)) == "join", "then a join")
var off = L(L.settings({}), 0)
check(off.decide(30000, ctx(false, A)) == nil && off.decide(30000, ctx(true, A)) == nil, "LoRaWAN off: never anything")
check(P.decide(20000, ctx(false, A, {"ok": false})) == nil, "no keys / node error: nothing")
check(P.decide(20000, ctx(false, A, {"busy": true})) == nil, "a read is running: no join")
check(P.decide(20000, ctx(false, A, {"tx_wait": 100})) == nil, "duty cycle wait: nothing")
# join back-off
var t = 20000
var gaps = []
for i : 1 .. 8
  P.join_sent(t)
  check(P.decide(t + 9000, ctx(false, A, {"joining": true})) == nil, "join " + str(i) + ": waiting for the Join Accept")
  var nx = t + 10000
  while P.decide(nx, ctx(false, A)) == nil nx += 1000 end
  gaps.push((nx - t) / 1000)
  t = nx
end
check(gaps == [60, 120, 300, 600, 1800, 3600, 3600, 3600], "join back-off 1, 2, 5, 10, 30 min, then hourly: " + str(gaps))
# joined: first uplink at once
P.joined()
check(P.decide(t, ctx(true, A)) == "start", "joined: first uplink at once (start)")
var pl = P.payload(A, 100, now)
check(pl[1] == 0x12 && pl[13] == 0x05, "start uplink: start flag, row II new: " + pl.tohex())
P.uplink_sent(t, A)
check(P.decide(t + 1000, ctx(true, A)) == nil, "right after it: nothing")
check(P.decide(t + 59 * M, ctx(true, A)) == nil, "no change for 59 min: nothing")
check(P.decide(t + 60 * M, ctx(true, A)) == "heartbeat", "60 min: heartbeat")
pl = P.payload(A, 100, now)
check(pl[1] == 0x02 && pl[13] == 0x01, "heartbeat: no event/start flag, not new")
P.uplink_sent(t + 60 * M, A)
t += 60 * M
# a change 1 min later: waits for the spacing
var A2 = [{"value": nil}, {"value": 20037, "time": now, "corrected": false}]
check(P.decide(t + 1 * M, ctx(true, A2)) == nil, "changed 1 min after an uplink: held back by the 15 min spacing")
check(P.decide(t + 15 * M - 1000, ctx(true, A2)) == nil, "still held at 14:59")
check(P.decide(t + 15 * M, ctx(true, A2, {"busy": true})) == nil, "15 min but a read is running: held")
P.read_done(t + 15 * M + 3000)
check(P.decide(t + 15 * M + 3200, ctx(true, A2)) == nil, "0.2 s after the read: held")
check(P.decide(t + 15 * M + 3500, ctx(true, A2)) == "event", "0.5 s after the read: event uplink")
pl = P.payload(A2, 100, now)
check(pl[1] == 0x0A && pl[13] == 0x05 && pl[7] == 0x00, "event payload: event flag, row II new, row I not: " + pl.tohex())
P.uplink_sent(t + 15 * M + 3500, A2)
t += 15 * M + 3500
check(P.decide(t + 20 * M, ctx(true, A2)) == nil, "unchanged after the event: next one is the heartbeat")
check(P.next_in(t + 20 * M, A2) == 40 * M, "status: heartbeat in 40 min")
var A3 = [{"value": nil}, {"value": 20037, "time": now, "corrected": true}]
check(P.decide(t + 16 * M, ctx(true, A3)) == "event", "the corrected flag alone is a change too")
check(P.decide(t + 60 * M, ctx(true, A2)) == "heartbeat", "heartbeat 60 min after the event")
# a rejoin starts over
P.joined()
check(P.decide(t + 61 * M, ctx(true, A2)) == "start", "after a new join: start uplink at once")
# a 60-min simulation at 1-min reads with the default policy and a value rising every 2 min
var Q = L(L.settings({"lw": true}), 0)
Q.joined()
var sent = []
var val = 20000
for m : 1 .. 180
  if m % 2 == 0 val += 1 end
  var a = [{"value": val, "time": now, "corrected": false}]
  var tt = m * M
  Q.read_done(tt - 1000)
  var k = Q.decide(tt, ctx(true, a))
  if k != nil Q.uplink_sent(tt, a) sent.push(m) end
end
check(sent == [1, 16, 31, 46, 61, 76, 91, 106, 121, 136, 151, 166], "3 h, value changing every 2 min: one uplink per 15 min: " + str(sent))
var R = L(L.settings({"lw": true}), 0)
R.joined()
sent = []
for m : 1 .. 180
  var a = [{"value": 20000, "time": now, "corrected": false}]
  var k = R.decide(m * M, ctx(true, a))
  if k != nil R.uplink_sent(m * M, a) sent.push(m) end
end
check(sent == [1, 61, 121], "3 h, no change: start + hourly heartbeat: " + str(sent))

print(format("%i checks, %i failed", global._n, global._fails))
if global._fails == 0 print("all passed") end
