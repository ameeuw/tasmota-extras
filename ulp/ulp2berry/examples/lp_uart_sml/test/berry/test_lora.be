# LoRaWAN encoder test (native Berry), part 1 of the round trip: encodes a
# day of records written by main.c (host_test -D) and writes the records and
# the payloads to lora.json; lora_roundtrip.js decodes them with the TTN
# formatter and checks them against the records.
import json
import sys
sys.path().push(global._OUT)
import ULP
global._fails = 0
def check(c, m) if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end end

import lp_uart_sml_hb_hook
import lp_uart_sml
var C = lp_uart_sml.lp_uart_sml_class
global._hist_addr = C.HIST_ADDR
global._cfg_addr = C.OBIS_CONFIGS_ADDR
global._mode_addr = C.HIST_MODE_ADDR
var sml = C()
var H = C.HIST_ADDR
var L = compile(global._OUT + "/lp_uart_sml_lora.be", "file")()

# Berry helpers
check(L.rdiv(15, 10) == 2 && L.rdiv(-15, 10) == -2 && L.rdiv(14, 10) == 1, "rdiv rounds half away")
var dm = L.divmod64(0x2b8c8a81, 1, 100)    # 0x1_2b8c8a81 = 5025598081
check(dm[1] == 81 && dm[0][0] == 50255980 && dm[0][1] == 0, "divmod64")
check(L.uvarint(bytes(), 300, 0).tohex() == "AC02" && L.uvarint(bytes(), 0, 1).tohex() == "8080808010", "uvarint")
check(L.nvarint(bytes(), nil).tohex() == "00" && L.nvarint(bytes(), -1).tohex() == "02" && L.nvarint(bytes(), 1).tohex() == "03", "nvarint")

# the day ring
C.LT_NOMINAL = 1.0   # the host test's LP time unit is 1 s (rate bounds are nominal/2..2x)
var f2 = open(global._DAY, "rb") var img = f2.readbytes() f2.close()
for i:0..img.size()/4-1 ULP.mem[H + i] = img.geti(i * 4, 4) end
var f3 = open(global._DAY + ".json") var meta = json.load(f3.read()) f3.close()
ULP.mem[C.SEC_INDEX_ADDR] = meta["sec"]
ULP.mem[C.SEC_LT_ADDR] = meta["sec_lt"]
ULP.mem[C.SEC_FLAGS_ADDR] = meta["sec_flags"]
# UTC so that LP time 100000 is 2025-12-12 00:00:00 UTC (1765497600)
var utc = tasmota.rtc()["utc"]
var off = 1765497600 - 100000
tasmota.rtc_utc_override = meta["now"] + off
ULP.mem[H + 15] = meta["now"] + off - 50000
ULP.mem[H + 16] = meta["now"] - 50000
var r = sml.hist_read(nil)
check(size(r["recs"]) == 88 && r["recs"][0]["ts"] == 1765497600 + 900, f"88 records, first ends 00:15 ({r['recs'][0]['ts']})")

var out = {"records": [], "cols": [], "cases": []}
for c:r["cols"] out["cols"].push({"obis": c["obis"], "mode": c["mode"], "scaler": c["scaler"]}) end
for x:r["recs"] out["records"].push({"ts": x["ts"], "v": x["v"]}) end
for cs:[[3600, 51, "first"], [3600, 222, "all"], [86400, 51, "first"], [3600, 222, "none"]]
  var e = L.encode(r, {"period": cs[0], "max": cs[1], "abs": cs[2], "complete": false})
  var hx = []
  for p:e["payloads"]
    if size(p) > cs[1] check(false, f"payload {size(p)} B > {cs[1]}") end
    hx.push(p.tohex())
  end
  check(e["err"] == nil && size(hx) > 0, f"period {cs[0]} max {cs[1]} abs {cs[2]}: {size(hx)} uplinks, {e['periods']} periods, sizes {[size(hx[0])/2, size(hx[-1])/2]}")
  out["cases"].push({"period": cs[0], "max": cs[1], "abs": cs[2], "payloads": hx})
end
var e = L.encode(r, {"period": 3600, "max": 51})
check(e["periods"] == 22 && e["next"] == 1765497600 + 22 * 3600, f"complete hours only: {e['periods']}")
e = L.encode(r, {"period": 86400, "max": 51})
check(e["periods"] == 0, "daily: the day isn't complete yet")
e = L.encode(r, {"period": 3600, "max": 12})
check(e["err"] != nil, "too small max -> error: " + str(e["err"]))
var resp = json.load(tasmota.cmd("sml_lora", "hour 222"))
check(resp["sml_lora"]["periods"] == 22 && size(resp["sml_lora"]["payloads"]) == 1, "sml_lora hour 222")
resp = json.load(tasmota.cmd("sml_lora", "day"))
check(resp["sml_lora"]["periods"] == 0 && resp["sml_lora"]["err"] == nil, "sml_lora day: nothing complete")
var f = open(global._OUT + "/lora.json", "w") f.write(json.dump(out)) f.close()
if global._fails print(f"{global._fails} FAILED") else print("all passed") end
