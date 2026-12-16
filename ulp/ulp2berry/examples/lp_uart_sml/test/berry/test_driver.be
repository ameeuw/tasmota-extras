# Driver test (native Berry, mocks in this dir). Run via ../run_berry_test.sh
import json
import string
import sys
sys.path().push(global._OUT)
import ULP
import webserver
global._fails = 0
def check(c, m) if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end end
def hexfile(n) var f = open(global._TEST + "/telegrams/" + n) var s = f.read() f.close() return string.tr(s, "\n", "") end

import lp_uart_sml_hb_hook
import lp_uart_sml
import lp_uart_sml_config
var sml = lp_uart_sml.lp_uart_sml
var C = lp_uart_sml.lp_uart_sml_class

# 1. cold start: load, binary defaults (1.8.0, 2.8.0, 16.7.0)
check(ULP.loads == 1 && sml.lp_state == "loaded", "cold start loads the binary")
var t = sml.get_table()
check(size(t) == 3 && t[0]["name"] == "Import" && t[1]["name"] == "Export" && t[2]["name"] == "Power", "default table " + json.dump(t))

# 2. exact decimals from int64 words
check(C.dec64(52376769, 0, -2) == "523767.69", "dec64 523767.69")
check(C.dec64(-224, -1, -1) == "-22.4", "dec64 negative")
check(C.dec64(5, 0, -3) == "0.005", "dec64 leading zeros")
check(C.dec64(0, 0, -2) == "0.00", "dec64 zero")
check(C.dec64(12, 0, 2) == "1200", "dec64 positive scaler")
check(C.dec64(0, 1, 0) == "4294967296", "dec64 2^32")
check(C.dec64(-1, 0x7fffffff, 0) == "9223372036854775807", "dec64 int64 max")
check(C.dec64(0, 0x80000000, 0) == "-9223372036854775808", "dec64 int64 min")
check(C.dec64(0xffffffff, 0, -2) == "42949672.95", "dec64 uint32 max")

# 3. AS2020 test telegram: rebuilding the dummy capture with its own values gives the same bytes
var b = C.as2020_telegram(40513042, 52376769, 224)
check(b.tohex() == string.toupper(hexfile("as2020-dummy-1.hex")), "as2020_telegram == as2020-dummy-1 (CRCs)")
b = C.as2020_telegram(40513044, 52376770, 225)
check(b.tohex() == string.toupper(hexfile("as2020-dummy-3.hex")), "as2020_telegram == as2020-dummy-3 (CRCs)")
check(C.ehz_bin().tohex() == string.toupper(hexfile("ehz.hex")), "ehz test telegram == telegrams/ehz.hex")
var t1 = sml.next_as2020()
tasmota.ms += 10000
var t2 = sml.next_as2020()
check(t2.get(112, -4) > t1.get(112, -4) && t2.get(176, -4) > t1.get(176, -4), "next_as2020: secIndex and import move")
check(sml.send_test("as2020") == 256 && sml.send_test("") == 319, "send_test kinds")

# 4. raw values in LP RAM -> exact output
def put_raw(i, lo, hi, sc) sml.set_obis_raw(i, [lo, hi, sc]) end
put_raw(0, 52376769, 0, -2)
put_raw(1, 9532364, 0, -2)
put_raw(2, -224 & 0xffffffff, -1, -1)
check(sml.value_str(0) == "523767.69" && sml.value_str(2) == "-22.4", "value_str")
check(sml.meter_scaler(1) == -2 && sml.meter_scaler(2) == -1, "meter scalers written")
tasmota.resp = "" sml.json_append()
check(tasmota.resp == ',"SML":{"Import":523767.69,"Export":95323.64,"Power":-22.4}', "json_append " + tasmota.resp)
webserver.buf = []
lp_uart_sml_config.lp_uart_sml_config.send_status()
var st = json.load(webserver.take())
check(st != nil && st["v"]["0100010800ff"][0] == 523767.69, "status JSON is valid, exact value")

# 5. table rewrite keeps raw values with their codes
var e = sml.set_table([{"obis":"16.7.0","name":"Power","unit":27,"scaler":0},{"obis":"1.8.0","name":"Import","unit":30,"scaler":-2}])
check(size(e) == 0 && sml.value_str(1) == "523767.69" && sml.value_str(0) == "-22.4", "values moved with their codes")
check(sml.value_str(2) == "0", "cleared slot is 0")

# 6. attach: same binary + running heartbeat -> no load
var sml2 = C()
check(ULP.loads == 1 && sml2.lp_state == "attached" && sml2.value_str(1) == "523767.69", "attach keeps LP RAM")

# 6b. RX inversion: live, saved, the ring and the table stay; attach keeps it; hint
var ep = sml.hget(C.H_EPOCH)
check(sml.diagnostics()["invert"] == false && ULP.mem[C.INVERT_ADDR] == 0, "invert off by default")
check(sml.set_invert("1") == nil && ULP.mem[C.INVERT_ADDR] == 1 && sml.uart_invert == true, "sml_invert 1 sets the LP word")
check(sml.hget(C.H_EPOCH) == ep && sml.value_str(1) == "523767.69", "invert change keeps the ring and the values")
var jf = open(C.CONFIG_FILE) var js = json.load(jf.read()) jf.close()
check(js["uart"]["invert"] == true && size(js["table"]) == 2, "invert saved in the JSON file with the table")
check(sml.set_invert("maybe") != nil && sml.uart_invert == true, "invalid invert value rejected")
check(sml.diagnostics()["invert_hw"] == nil, "invert_hw nil until the LP core reads the register back")
ULP.mem[C.INV_STATE_ADDR] = 0x101
check(sml.diagnostics()["invert_hw"] == true, "invert_hw from the LP read-back")
var sml3 = C()
check(ULP.loads == 1 && sml3.lp_state == "attached" && sml3.uart_invert == true && ULP.mem[C.INVERT_ADDR] == 1, "attach keeps invert")
ULP.mem[C.UNEXPECTED_COUNT_ADDR] = 5000
check(sml3.diagnostics()["hint"] != nil, "hint with many bad bytes and no telegram")
ULP.mem[C.UNEXPECTED_COUNT_ADDR] = 0
check(sml3.diagnostics()["hint"] == nil, "no hint without bad bytes")
tasmota.cmd("sml_invert", "0")
check(string.find(global._last_resp, '"invert":false') > 0 && ULP.mem[C.INVERT_ADDR] == 0, "command sml_invert 0 " + global._last_resp)

# 6c. secIndex timestamps on the UTC grid (real AS2020 ring, 900 s): the LP core closed the
# intervals 0-2 s after the grid point, which used to put two records on the same ts
var tc = {"utc": 1797258645, "now": 4905472, "rate": 568.124878, "sec_ok": true, "sec": 40574436, "sec_lt": 4905030,
          "next": 5392073, "iv_lt": 511609, "iv": 900, "w": 9, "grid": true}
var tts = [40567193, 40568092, 40568993, 40569892, 40570793, 40571692, 40572593, 40573492, 40574392]
var tok = true
for k:0..size(tts)-1
  var x = C.rec_ts(tc, k, 1, tts[k])
  if x[0] != 1797251400 + 900 * k || x[1] != "sec" tok = false print(f"  rec {k}: {x}") end
end
check(tok, "secIndex timestamps: one per grid point")

# 7. the page compiles and renders
webserver.buf = []
var page_class = compile(global._OUT + "/lp_uart_sml_page.be", "file")()
page_class().send_page()
var html = webserver.take()
check(string.find(html, "Honeywell (Elster) AS2020") > 0 && string.find(html, "Send AS2020 telegram") > 0 && string.find(html, "</html>") > 0, f"page renders ({size(html)} B)")

if global._fails print(f"{global._fails} FAILED") else print("all passed") end
