#!/bin/sh
# Native Berry test of the rendered driver against mocks of ULP/tasmota/webserver.
# usage: test/run_berry_test.sh <dir with the rendered lp_uart_sml*.be + ulp2berry.be> [test .be]
# Needs a native Berry interpreter: BERRY=/path/to/berry (Tasmota's lib/libesp32/berry, `make`).
set -e
D=$(cd "$(dirname "$0")" && pwd)
R=$(cd "$1" && pwd); T=${2:-$D/berry/test_driver.be}
BERRY=${BERRY:-berry}
W=${TMPDIR:-/tmp}/lp_uart_sml_berry_test; rm -rf "$W"; mkdir -p "$W"
cp "$R"/*.be "$W"/
sed -i.bak "s#\"/lp_uart_sml.json\"#\"$W/lp_uart_sml.json\"#" "$W/lp_uart_sml.be"
{ echo "import global"; echo "global._MOCK='$D/berry'"; echo "global._OUT='$W'"; echo "global._TEST='$D'"
  echo "global._hb_addr=$(grep -o 'HEARTBEAT_ADDR = [0-9]*' "$W/lp_uart_sml.be" | grep -o '[0-9]*$')"
  cat "$D/berry/prelude.be"
  echo "var _f=open(\"$T\") var _s=_f.read() _f.close() compile(_s)()"; } > "$W/run.be"
cd "$W" && "$BERRY" "$W/run.be"
