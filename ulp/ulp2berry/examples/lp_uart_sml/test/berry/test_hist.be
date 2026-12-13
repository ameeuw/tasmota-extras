# History ring test (native Berry): the driver starts/configures the ring
# (mock LP core in lp_uart_sml_hb_hook.be), then drains a ring image written
# by the C host test (host_test -d), i.e. records made by the real main.c.
import json
import string
import sys
sys.path().push(global._OUT)
import ULP
import webserver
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

# 1. fresh load starts the ring with the default table: 2 counters + 1 profile
var st = sml.hist_status()
check(st["running"] && size(st["cols"]) == 3 && st["cols"][0]["mode"] == "counter" && st["cols"][2]["mode"] == "profile", "ring started: " + json.dump(st["cols"]))
check(st["cap"] == 96 && st["rec_bytes"] == 20 && st["interval"] == 900, f"geometry cap {st['cap']} rec {st['rec_bytes']} B")
check(st["wake_at"] == 77, f"wake at 80 % = {st['wake_at']} records")
check(ULP.mem[H + 12] == int(900 * C.LT_NOMINAL + 0.5), "interval_lt from the nominal LP clock")

# 2. modes: profile power off -> restart with 2 columns; mode saved in the JSON
var e = sml.set_table([{"obis":"1.8.0","name":"Import","unit":30,"scaler":-2},{"obis":"2.8.0","name":"Export","unit":30,"scaler":-2},
                       {"obis":"16.7.0","name":"Power","unit":27,"scaler":0,"hist":"off"}])
st = sml.hist_status()
check(size(e) == 0 && size(st["cols"]) == 2 && st["epoch"] == 2, "mode off -> restart, 2 columns")
var f = open(sml.CONFIG_FILE) var js = json.load(f.read()) f.close()
check(js["version"] == 2 && js["table"][2]["hist"] == "off" && js["hist"]["interval"] == 900, "JSON v2 with modes and settings")
e = sml.set_table([{"obis":"1.8.0","name":"Import","unit":30,"scaler":-2},{"obis":"2.8.0","name":"Export","unit":30,"scaler":-2},
                   {"obis":"16.7.0","name":"Power","unit":27,"scaler":0,"hist":"auto"}])
check(sml.hist_status()["epoch"] == 3, "mode auto again -> restart")
e = sml.set_table([{"obis":"1.8.0","name":"Import","unit":30,"scaler":-2},{"obis":"2.8.0","name":"Export","unit":30,"scaler":-2},
                   {"obis":"16.7.0","name":"Power","unit":27,"scaler":0,"hist":"auto"}])
check(sml.hist_status()["epoch"] == 3, "same layout -> no restart")
check(sml.set_hist_cfg(100, 50) == nil && sml.hist_status()["epoch"] == 4 && ULP.mem[H + 17] == 100, "new interval -> restart")
check(sml.set_hist_cfg(nil, 0) == nil && sml.hist_status()["epoch"] == 4 && ULP.mem[H + 14] == 0, "wake off, no restart")
check(sml.set_hist_cfg(5, nil) != nil, "interval 5 s rejected")

# 3. drain a ring made by main.c (host_test -d): 1 LP unit = 1 s
C.LT_NOMINAL = 1.0   # the host test's LP time unit is 1 s (rate bounds are nominal/2..2x)
var f2 = open(global._RING, "rb") var img = f2.readbytes() f2.close()
for i:0..img.size()/4-1 ULP.mem[H + i] = img.geti(i * 4, 4) end
var f3 = open(global._RING + ".json") var meta = json.load(f3.read()) f3.close()
ULP.mem[C.SEC_INDEX_ADDR] = meta["sec"]
ULP.mem[C.SEC_LT_ADDR] = meta["sec_lt"]
ULP.mem[C.SEC_FLAGS_ADDR] = meta["sec_flags"]
var utc = tasmota.rtc()["utc"]
ULP.mem[H + 15] = utc - 1000        # NTP calibration point: rate 1.0
ULP.mem[H + 16] = meta["now"] - 1000
check(sml.lt_per_s() == 1.0, f"LP rate from the calibration point: {sml.lt_per_s()}")
var r = sml.hist_read(nil)
var recs = r["recs"]
check(size(recs) == 3 && r["left"] == 0 && r["next"] == 3, f"3 records read, {size(recs)}")
def v(k, c) return recs[k]["v"][c] end
check(v(0, 0)[0] == "523767.70" && v(0, 0)[1] == "0.01", "rec0 Import 523767.70 (+0.01 from the base)")
check(v(0, 1)[0] == "95323.64" && v(0, 1)[1] == "0.00", "rec0 Export unchanged")
check(v(0, 2)[0] == "22" && v(0, 2)[1] == "22" && v(0, 2)[2] == "23", "rec0 Power mean/min/max 22/22/23 W")
# the intervals are on the UTC grid (utc % 100 == 0): the last telegram's time rounds up to the interval end
check(recs[0]["src"] == "sec" && recs[0]["ts"] == utc - 200, f"rec0 ts from secIndex (telegram at {utc - (meta['now'] - 1099)}), on the grid: {recs[0]['ts']}")
check(recs[0]["fl"] == 0x11, "rec0 flags first + secIndex")
check(recs[1]["src"] == "lp" && recs[1]["ts"] == utc - 100 && v(1, 2) == nil && v(1, 0)[1] == "0.00", "rec1: no telegram, LP time, power null")
check(v(2, 0)[0] == "523767.69" && v(2, 0)[1] == "-0.01" && recs[2]["ts"] == utc && recs[2]["src"] == "sec", "rec2 Import back to .69 (delta -0.01)")
var msgs = sml.hist_json(r, 900)
var j = json.load(msgs[0])
check(size(msgs) == 1 && j["SML_HIST"]["from"] == 0 && j["SML_HIST"]["to"] == 2 && size(j["SML_HIST"]["rec"]) == 3, "one JSON batch")
check(j["SML_HIST"]["rec"][0]["Import"]["v"] == 523767.70 && j["SML_HIST"]["rec"][1]["Power"] == nil, "JSON values")
print(msgs[0])
var small = sml.hist_json(r, 200)
check(size(small) == 3 && json.load(small[0])["SML_HIST"]["left"] == 2 && json.load(small[2])["SML_HIST"]["left"] == 0, "chunked: 3 messages, left counts down")
st = sml.hist_status()
check(st["records"] == 3 && st["oldest"] == recs[0]["ts"] && st["newest"] == recs[2]["ts"], "status oldest/newest")

# 4. drain without MQTT: printed, read index advanced, nothing left
var d = sml.hist_drain(1000)
check(d["records"] == 3 && !d["published"] && ULP.mem[H + 10] == 3 && sml.hist_unread()[1] == 0, "drain advances read_seq to 3")
check(size(sml.hist_read(nil)["recs"]) == 0, "nothing left")
# a second read with the reference record: read_seq 2 -> rec2 delta from rec1
ULP.mem[H + 10] = 2
r = sml.hist_read(nil)
check(size(r["recs"]) == 1 && r["recs"][0]["v"][0][1] == "-0.01", "first record of a batch: delta from the record before")

# 5. commands
var resp = tasmota.cmd("sml_hist_read", "5")
check(json.load(resp)["SML_HIST"]["rec"][0]["seq"] == 2, "sml_hist_read")
resp = tasmota.cmd("sml_hist_drain", "")
check(json.load(resp)["sml_hist_drain"]["records"] == 1, "sml_hist_drain")
resp = tasmota.cmd("sml_hist", "")
check(json.load(resp)["sml_hist"]["records"] == 0, "sml_hist")

if global._fails print(f"{global._fails} FAILED") else print("all passed") end
