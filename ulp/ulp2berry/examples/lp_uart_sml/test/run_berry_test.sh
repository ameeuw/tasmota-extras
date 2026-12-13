#!/bin/sh
# Native Berry test of the rendered driver against mocks of ULP/tasmota/webserver.
# usage: test/run_berry_test.sh <dir with the rendered lp_uart_sml*.be + ulp2berry.be> [test .be ...]
#   default: berry/test_driver.be and berry/test_hist.be (the latter drains a ring
#   written by the C host test, so it builds that first)
# Needs a native Berry interpreter: BERRY=/path/to/berry (Tasmota's lib/libesp32/berry, `make`).
set -e
D=$(cd "$(dirname "$0")" && pwd)
R=$(cd "$1" && pwd); shift
[ $# -gt 0 ] || set -- "$D/berry/test_driver.be" "$D/berry/test_hist.be" "$D/berry/test_lora.be"
fails=0
for T in "$@"; do
BERRY=${BERRY:-berry}
W=${TMPDIR:-/tmp}/lp_uart_sml_berry_test; rm -rf "$W"; mkdir -p "$W"
"$D/run_host_test.sh" -d "$W/ring.bin" -D "$W/day.bin" >/dev/null
cp "$R"/*.be "$W"/
sed -i.bak "s#\"/lp_uart_sml.json\"#\"$W/lp_uart_sml.json\"#" "$W/lp_uart_sml.be"
{ echo "import global"; echo "global._MOCK='$D/berry'"; echo "global._OUT='$W'"; echo "global._TEST='$D'"; echo "global._RING='$W/ring.bin'"; echo "global._DAY='$W/day.bin'"
  for v in HEARTBEAT_ADDR:_hb_addr HIST_ADDR:_hist_addr OBIS_CONFIGS_ADDR:_cfg_addr HIST_MODE_ADDR:_mode_addr; do
    echo "global.${v#*:}=$(grep -o "${v%%:*} = [0-9]*" "$W/lp_uart_sml.be" | grep -o '[0-9]*$')"; done
  cat "$D/berry/prelude.be"
  echo "var _f=open(\"$T\") var _s=_f.read() _f.close() compile(_s)()"; } > "$W/run.be"
echo "== $(basename "$T")"
out=$(cd "$W" && "$BERRY" "$W/run.be" 2>&1) || true
echo "$out" | grep -v '^ok: '
echo "$out" | grep -q '^all passed$' || fails=$((fails + 1))
# LoRaWAN round trip: the Berry encoder's payloads through the TTN decoder
if [ "$(basename "$T")" = test_lora.be ]; then
  if command -v node >/dev/null; then node "$D/lora_roundtrip.js" "$W/lora.json" || fails=$((fails + 1))
  else echo "node not found: LoRaWAN decoder not tested"; fi
fi
done
exit $fails
