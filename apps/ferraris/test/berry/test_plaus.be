# Host tests of ferraris_plaus.be (native Berry, no Tasmota needed). Run: apps/ferraris/test/run_berry_test.sh
import global
import json
global._fails = 0
global._n = 0
def check(c, m)
  global._n = global._n + 1
  if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end
end

var f = open(global._SRC + "/ferraris_plaus.be") var src = f.read() f.close()
compile(src)()
var P = global.FerrarisPlaus

var T0 = 1765900000
var M = 60
def sett(o, n)
  var c = {}
  if o != nil for k : o.keys() c[k] = o[k] end end
  return P.settings(c, n != nil ? n : 1)
end
# "059505" / "05950?" -> digit list (nil = uncertain)
def dg(s)
  var l = []
  for j : 0 .. size(s) - 1 l.push(s[j] == "?" ? nil : int(s[j])) end
  return l
end
# register 0 with accepted value A confirmed at tA (nil = none)
def reg(o, A, tA)
  var p = P(sett(o))
  if A != nil
    var r = p.regs[0]
    r["a"] = A r["t"] = tA r["since"] = tA r["st"] = tA r["how"] = "normal"
  end
  return p
end
# feed [t, "digits"] reads; returns list of "state[:reason]" strings
def run(p, seq)
  var out = []
  for e : seq
    var r = p.step(0, e[1] == nil ? nil : dg(e[1]), e[0])
    var s = r["state"]
    if s == "pending" s += format(" %i/%i", r["k"], r["need"])
    elif r["reason"] != nil s += ":" + r["reason"]
    end
    out.push(s)
  end
  return out
end
def every(n, step, d, t0)
  var l = []
  for i : 1 .. n l.push([(t0 != nil ? t0 : T0) + i * step, d]) end
  return l
end
def A(p) return p.regs[0]["a"] end

# --- 1 normal step
var p = reg(nil, 59505, T0)
var o = run(p, [[T0+60,"059506"],[T0+120,"059506"],[T0+180,"059506"],[T0+240,"059506"]])
check(o[0] == "pending 1/3" && o[1] == "pending 2/3" && o[2] == "ok" && A(p) == 59506, "1 normal step: " + str(o))
check(p.regs[0]["since"] == T0 + 60 && p.regs[0]["t"] == T0 + 240 && p.regs[0]["how"] == "normal", "1 accepted since its first read, confirmed by the last")

# --- 2 carry with a mid-carry misread (the substituted 069999 must never be accepted)
p = reg(nil, 59999, T0)
o = run(p, [[T0+60,"0?????"],[T0+120,"069999"],[T0+180,"060000"],[T0+240,"060000"],[T0+300,"060000"]])
check(o[0] == "held:uncertain" && o[1] == "rejected:rate" && A(p) == 60000 && o[4] == "ok", "2 carry with misread: " + str(o))
# --- 2b carry read low (050000)
o = run(reg(nil, 59999, T0), [[T0+60,"050000"],[T0+120,"060000"],[T0+180,"060000"],[T0+240,"060000"]])
check(o[0] == "rejected:decrease" && o[3] == "ok", "2b carry read low: " + str(o))

# --- 3 single misread of a high digit
p = reg(nil, 59505, T0)
o = run(p, [[T0+60,"089505"],[T0+120,"059505"],[T0+180,"059505"],[T0+240,"059505"]])
check(o[0] == "rejected:rate" && o[1] == "ok" && A(p) == 59505 && p.regs[0]["rejects"] == 1, "3 high digit misread: " + str(o))

# --- 4 low digit misread up (within the rate bound): not accepted, the next true read confirms
p = reg(nil, 59505, T0)
o = run(p, [[T0+60,"059508"],[T0+120,"059505"],[T0+180,"059505"],[T0+240,"059505"]])
check(o[0] == "pending 1/3" && o[1] == "ok" && A(p) == 59505, "4 low digit misread up: " + str(o))
# 4b the misread as the newest of the window is not what gets accepted (oldest of N is)
p = reg(nil, 59505, T0)
o = run(p, [[T0+60,"059506"],[T0+120,"059506"],[T0+180,"059509"]])
check(A(p) == 59506, "4b misread at the end of the window: accepted the confirmed 59506, got " + str(A(p)))

# --- 5 low digit misread down
p = reg(nil, 59505, T0)
o = run(p, [[T0+60,"059503"],[T0+120,"059504"],[T0+180,"059505"]])
check(o == ["rejected:decrease", "held:jitter", "ok"] && A(p) == 59505, "5 low digit misread down: " + str(o))

# --- 6 last drum between digits
p = reg(nil, 59505, T0)
o = run(p, [[T0+60,"05950?"],[T0+120,"05950?"],[T0+180,"059506"],[T0+240,"059506"],[T0+300,"059506"]])
check(o[0] == "held:last_drum_moving" && o[1] == "held:last_drum_moving" && o[4] == "ok" && A(p) == 59506, "6 last drum moving: " + str(o))

# --- 7 carry floor: prefix advanced, last drum uncertain -> lower bound prefix*10
p = reg(nil, 59509, T0)
o = run(p, [[T0+60,"05951?"],[T0+120,"05951?"],[T0+180,"05951?"]])
check(o == ["pending 1/3", "pending 2/3", "ok"] && A(p) == 59510 && p.regs[0]["how"] == "floor", "7 carry floor: " + str(o) + " A " + str(A(p)))
o = run(p, [[T0+240,"05951?"]])
check(o == ["held:last_drum_moving"], "7 after the floor: the same prefix holds")
# 7b floor below the accepted prefix within one count = jitter, further = decrease
p = reg(nil, 59510, T0)
check(run(p, [[T0+60,"05950?"]]) == ["held:jitter"], "7b floor range touches accepted-1: jitter")
p = reg(nil, 59530, T0)
check(run(p, [[T0+60,"05950?"]]) == ["rejected:decrease"], "7c floor range well below: decrease")
# 7d bootstrap with an uncertain last drum holds
check(run(reg(nil), [[T0+60,"05950?"]]) == ["held:uncertain"], "7d no accepted value: last drum uncertain holds")

# --- 8 idle / stale meter: the same value hourly is confirmed each time
p = reg(nil, 59505, T0)
o = run(p, every(30, 3600, "059505"))
var allok = true for s : o if s != "ok" allok = false end end
check(allok && A(p) == 59505 && p.regs[0]["t"] == T0 + 30 * 3600, "8 idle: 30 hourly reads all ok, confirmation time follows")
# 8b idle more than 24 h with the same value: still ok (same value confirms at once)
p = reg(nil, 59505, T0)
check(run(p, [[T0 + 30 * 3600, "059505"]]) == ["ok"], "8b same value after 30 h: ok at once")

# --- 9 restart with a stored value 2 h old (normal confirmation count)
p = P(sett())
check(p.load({"v":1,"rows":[6],"reg":[{"a":59505,"t":T0,"since":T0 - 100,"how":"normal"}]}, [6]), "9 state loaded")
o = run(p, every(3, M, "059540", T0 + 7200))
check(o == ["pending 1/3", "pending 2/3", "ok"] && A(p) == 59540, "9 restart 2 h later: " + str(o))

# --- 10 long outage (10 days): rate bound wide, but needs confirm_new (5)
p = reg(nil, 59505, T0)
o = run(p, every(5, M, "060705", T0 + 864000))
check(o[2] == "pending 3/5" && o[4] == "ok" && A(p) == 60705, "10 outage 10 d: " + str(o))

# --- 11 no clock
p = reg(nil, 59505, T0)
check(run(p, [[nil, "059505"]]) == ["held:no_time"] && p.regs[0]["raw"] == "059505", "11 no time: held")
check(run(p, [[T0 + 60, nil]]) == ["held:read_error"], "11b read error: held")

# --- 12 bootstrap with glare
p = reg(nil)
o = run(p, [[T0+60,"089505"],[T0+120,"089505"],[T0+180,"059505"],[T0+240,"059505"],[T0+300,"059505"],[T0+360,"059505"],[T0+420,"059505"]])
check(o[1] == "pending 2/5" && o[2] == "pending 1/5" && o[5] == "pending 4/5" && o[6] == "ok" && A(p) == 59505 && p.regs[0]["how"] == "bootstrap", "12 bootstrap with glare: " + str(o))
check(p.urgent && p.save_wait(100) == 0, "12 bootstrap is written at once")

# --- 13 wrong accepted value too high -> automatic re-base after 12 h and 30 reads
p = reg(nil, 89505, T0)
o = run(p, every(12 * 60 + 1, M, "059505"))
check(o[0] == "rejected:decrease" && o[-2] == "rejected:decrease" && o[-1] == "ok:rebase" && A(p) == 59505 && p.regs[0]["corr"], "13 wrong high, re-based after " + str(size(o)) + " reads: " + o[-1])
var st = p.status(["I"], T0 + 721 * 60)
check(st[0]["corrected"] == true && st[0]["how"] == "rebase", "13 status flags corrected")
# 13b 30 contrary reads in less than 12 h: no re-base
p = reg(nil, 89505, T0)
run(p, every(60, M, "059505"))
check(A(p) == 89505 && p.regs[0]["R"]["n"] == 60, "13b 60 contrary reads in 1 h: no re-base")
# 13c 12 h but fewer than 30 reads
p = reg(nil, 89505, T0)
run(p, every(20, 3600, "059505"))
check(A(p) == 89505, "13c 20 contrary reads over 20 h: no re-base")
# 13d re-base off
p = reg({"rebase": false}, 89505, T0)
run(p, every(12 * 60 + 1, M, "059505"))
check(A(p) == 89505, "13d automatic correction off: no re-base")

# --- 14 wrong accepted value too low -> re-base
p = reg(nil, 29505, T0)
o = run(p, every(12 * 60 + 1, M, "059505"))
check(o[0] == "rejected:rate" && o[-1] == "ok:rebase" && A(p) == 59505, "14 wrong low: " + o[0] + " .. " + o[-1])

# --- 15 direction both (export / reversing register)
p = reg({"dir": "both"}, 20036, T0)
o = run(p, every(3, M, "020030", T0 + 3600))
check(o == ["pending 1/3", "pending 2/3", "ok"] && A(p) == 20030, "15 dir both, down 6: " + str(o))
p = reg(nil, 20036, T0)
check(run(p, every(1, M, "020030", T0 + 3600)) == ["rejected:decrease"], "15b dir up, down 6: rejected")

# --- 16 burst at the limit (30 kW, 0.1 kWh/count = 5 counts/min)
p = reg(nil, 59505, T0)
var sq = [] for i : 1 .. 4 sq.push([T0 + i * M, format("%06i", 59505 + 5 * i)]) end
o = run(p, sq)
check(o == ["pending 1/3", "pending 2/3", "ok", "ok"] && A(p) == 59515, "16 burst at 30 kW: " + str(o) + " A " + str(A(p)))
# --- 17 over the limit
p = reg(nil, 59505, T0)
sq = [] for i : 1 .. 4 sq.push([T0 + i * M, format("%06i", 59505 + 8 * i)]) end
o = run(p, sq)
check(o == ["rejected:rate", "rejected:rate", "rejected:rate", "rejected:rate"] && A(p) == 59505, "17 over the limit: " + str(o))
# bound arithmetic: 300 counts/h for 60 s = 5 (+1)
check(p.bound(0, 60) == 6 && p.bound(0, 0) == 1 && p.bound(0, -5) == 1 && p.bound(0, 3600) == 301, "rate bound ceil(rate*dt)+1")
p = reg({"unit_wh": 1000, "max_kw": [3]})
check(p.bound(0, 3600) == 4, "unit 1 kWh, 3 kW: 3 counts/h +1")

# --- confirmation counts are settings
p = reg({"confirm": 1, "confirm_new": 2}, 59505, T0)
check(run(p, [[T0 + 60, "059506"]]) == ["ok"] && A(p) == 59506, "confirm 1: accepted at once")
p = reg({"confirm": 1, "confirm_new": 2})
check(run(p, [[T0 + 60, "059506"], [T0 + 120, "059506"]]) == ["pending 1/2", "ok"], "confirm_new 2 at bootstrap")

# --- box change: next acceptance needs confirm_new
p = reg(nil, 59505, T0)
p.saved(0)
p.reconfigured()
check(p.regs[0]["fresh"] && p.urgent, "reconfigured: fresh, written at once")
o = run(p, every(5, M, "059506"))
check(o[2] == "pending 3/5" && o[4] == "ok" && !p.regs[0]["fresh"], "after a box change 5 reads: " + str(o))
p = reg(nil, 59505, T0)
p.reconfigured()
check(run(p, [[T0 + 60, "059505"]]) == ["ok"] && !p.regs[0]["fresh"], "after a box change the unchanged value confirms at once")

# --- persistence throttling
p = reg(nil)
check(p.save_wait(0) == nil, "nothing to write at start")
run(p, every(5, M, "059505"))
check(p.save_wait(1000) == 0, "bootstrap: write now")
p.saved(1000)
check(p.save_wait(1001) == nil, "written: nothing pending")
run(p, every(3, M, "059506", T0 + 300))
check(A(p) == 59506 && p.save_wait(1100) == 800, "value change 100 s after a write: wait 800 s, got " + str(p.save_wait(1100)))
run(p, every(3, M, "059507", T0 + 500))
check(p.save_wait(1500) == 400 && p.save_wait(1900) == 0, "still one pending write; due 900 s after the last")
p.saved(1900)
var writes = 1
var now = 1900
for i : 1 .. 120          # 2 h of reads, value rising 1 count every 3 reads (one read per minute)
  now += 60
  p.step(0, dg(format("%06i", 59507 + i / 3)), T0 + 800 + i * 60)
  var w = p.save_wait(now)
  if w == 0 p.saved(now) writes += 1 end
end
check(A(p) > 59530 && writes <= 1 + 8 + 1, "120 reads with a rising value: " + str(writes) + " writes (at most one per 15 min)")
var w0 = writes
for i : 1 .. 120          # 2 h idle: the same value
  now += 60
  p.step(0, dg(format("%06i", A(p))), T0 + 8000 + i * 60)
  if p.save_wait(now) == 0 p.saved(now) writes += 1 end
end
check(writes - w0 <= 1, "120 idle reads: " + str(writes - w0) + " writes")
for i : 1 .. 400          # 6.7 h idle: the confirmation time is refreshed in the file every 6 h
  now += 60
  p.step(0, dg(format("%06i", A(p))), T0 + 16000 + i * 60)
  if p.save_wait(now) == 0 p.saved(now) writes += 1 end
end
check(writes - w0 >= 1 && writes - w0 <= 3, "6.7 h idle: the confirmation time is refreshed " + str(writes - w0) + " time(s)")
var s = p.state([6])
check(s["v"] == 1 && s["rows"] == [6] && s["reg"][0]["a"] == A(p) && size(json.dump(s)) < 200, "state map: " + json.dump(s))

# --- manual accept
p = reg(nil, 89505, T0)
p.saved(0)
check(p.accept(0, 59505, T0 + 60, 6) == nil && A(p) == 59505 && p.regs[0]["how"] == "manual" && p.regs[0]["since"] == T0 + 60, "manual accept sets the value")
check(p.save_wait(1) == 0, "manual accept is written at once")
check(run(p, [[T0 + 120, "059505"]]) == ["ok"], "after manual accept the meter value confirms")
check(p.accept(0, 1000000, T0, 6) == "bad value" && p.accept(0, 5, nil, 6) != nil && p.accept(3, 5, T0, 6) == "no such row", "manual accept validation")
check(P.parse("059505") == 59505 && P.parse("05950?") == nil && P.parse("") == nil && P.parse("-1") == nil && P.parse(42) == 42, "value parsing")
var seen = []
p.add_listener(def (i, r) seen.push([i, r["a"]]) end)
p.accept(0, 59600, T0 + 200, 6)
check(seen == [[0, 59600]], "listener called on acceptance: " + str(seen))
var q0 = p.seq
run(p, [[T0 + 260, "059600"]])
check(p.seq == q0 && size(seen) == 1, "no listener call for an unchanged confirmation")

# --- reset, row changes
p = P(sett(nil, 2))
p.regs[0]["a"] = 1 p.regs[0]["t"] = T0 p.regs[1]["a"] = 2 p.regs[1]["t"] = T0
p.saved(0)
p.reset(1)
check(p.regs[0]["a"] == 1 && p.regs[1]["a"] == nil && p.urgent && !p.empty(), "reset one row")
p.regs[1]["raw"] = "020036"
p.reset(1)
check(p.regs[1]["raw"] == "020036", "reset keeps the last read (for Accept current reading)")
p.reset(nil)
check(p.empty(), "reset all")
p = P(sett(nil, 2))
p.regs[0]["a"] = 1 p.regs[0]["t"] = T0
p.configure(sett(nil, 3))
check(size(p.regs) == 3 && p.empty() && p.urgent, "number of rows changed: state reset")
p = P(sett(nil, 2))
check(!p.load({"v":1,"rows":[6,5],"reg":[{"a":1,"t":T0},{"a":2,"t":T0}]}, [6,6]), "stored state for other digit counts ignored")
check(!p.load({"v":1,"rows":[6],"reg":[{"a":1,"t":T0}]}, [6,6]), "stored state for another row count ignored")
check(p.load({"v":1,"rows":[6,6],"reg":[{"a":1,"t":T0,"corr":true},{"a":nil,"t":nil}]}, [6,6]) && p.regs[0]["corr"] && p.regs[1]["a"] == nil, "stored state loaded, one row without value")
check(!p.load("junk", [6,6]) && !p.load({"v":2,"rows":[6,6],"reg":[]}, [6,6]), "junk / other version ignored")

# --- settings: old config without the keys -> defaults; tolerant of junk
s = P.settings({"mode":10,"rows":[6,6]}, 2)
check(s["plaus"] == true && s["unit_wh"] == 100 && s["max_kw"] == [30, 30] && s["dir"] == ["up", "up"] && s["rebase"] == true
      && s["rebase_h"] == 12 && s["rebase_n"] == 30 && s["confirm"] == 3 && s["confirm_new"] == 5, "old config: defaults " + json.dump(s))
s = P.settings({"max_kw": [10], "dir": ["both"], "unit_wh": "x", "confirm": 0, "plaus": 1}, 2)
check(s["max_kw"] == [10, 30] && s["dir"] == ["both", "up"] && s["unit_wh"] == 100 && s["confirm"] == 3 && s["plaus"] == true, "short lists padded, junk -> default")
check(P(P.settings({"unit_wh": 10, "max_kw": [30, 3]}, 2)).rate(1) == 300, "rate from unit and kW")
# --- settings validation (device side)
def v(m) return P.validate(m, 2) end
check(v({"unit_wh": 100, "max_kw": [30, 5.5], "dir": ["up", "both"], "rebase": false, "rebase_h": 6, "rebase_n": 10, "confirm": 2, "confirm_new": 4, "plaus": true})[1] == nil, "valid settings accepted")
check(size(v({})[0]) == 0, "no keys: nothing to change")
check(v({"unit_wh": 0})[1] != nil && v({"unit_wh": "100"})[1] != nil && v({"unit_wh": 2.5})[1] == nil, "unit_wh range / type")
check(v({"max_kw": [30, -1]})[1] != nil && v({"max_kw": [30, 30, 30]})[1] != nil && v({"max_kw": 20})[0]["max_kw"] == [20], "max_kw per row")
check(v({"dir": ["up", "down"]})[1] != nil && v({"dir": "both"})[0]["dir"] == ["both"], "dir values")
check(v({"confirm": 0})[1] != nil && v({"confirm": 2.5})[1] != nil && v({"confirm": 51})[1] != nil, "confirm range, whole numbers")
check(v({"confirm": 4, "confirm_new": 3})[1] != nil, "confirm_new >= confirm")
check(v({"rebase": "yes"})[1] != nil && v({"plaus": 0})[1] != nil, "booleans")
check(v({"rebase_h": 0})[1] != nil && v({"rebase_n": 1})[1] != nil, "re-base limits")

# --- status output
p = reg(nil, 59505, T0)
run(p, [[T0 + 60, "059506"]])
st = p.status(["I"], T0 + 90)
check(st[0]["name"] == "I" && st[0]["value"] == 59505 && st[0]["kwh"] == "5950.5" && st[0]["state"] == "pending" && st[0]["k"] == 1 && st[0]["n"] == 3
      && st[0]["age"] == 90 && st[0]["raw"] == "059506" && st[0]["cand"] == 59506, "status: " + json.dump(st))
check(p.accepted()[0]["value"] == 59505 && p.accepted()[0]["kwh"] == "5950.5", "accepted(): " + json.dump(p.accepted()))
check(P.kwh(20037, 100) == "2003.7" && P.kwh(59505, 1000) == "59505" && P.kwh(59505, 1) == "59.505" && P.kwh(5, 10) == "0.05"
      && P.kwh(nil, 100) == nil && P.kwh(4, 2.5) == "0.010", "kWh text per unit")
p.fail(T0 + 120)
check(p.regs[0]["state"] == "held" && p.regs[0]["reason"] == "read_error" && A(p) == 59505, "fail(): every row held")

print(format("%i checks, %i failed", global._n, global._fails))
if global._fails == 0 print("all passed") end
