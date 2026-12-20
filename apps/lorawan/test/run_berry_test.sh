#!/bin/sh
# Host tests of the lorawan app (native Berry, no device):
#   berry/test_lorawan.be  lorawan.be (API: queue, fairness, holds, join back-off, events, downlinks,
#                          band/power refusal, on/off, keys) and lorawan_ui.be (routes, page) with mocks
#                          of tasmota, webserver and crypto (berry/mock; crypto is NOT AES: the real
#                          vectors are checked on the device with LwSelfTest)
#   berry/test_eu868.be    EU868 (TTN): limits, duty cycle, joins, Join Accept/CFList, MAC commands, RX2,
#                          with a real AES-128 in Berry (berry/mock/aes_real.be) and independent vectors
#                          (gen_vectors.py)
# The key and state files on the FS root are redirected to a temporary directory.
# Needs a native Berry interpreter: BERRY=/path/to/berry (Tasmota's lib/libesp32/berry, `make`).
# usage: apps/lorawan/test/run_berry_test.sh [test .be ...]   (default: every berry/test_*.be)
set -e
D=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$D/.." && pwd)
BERRY=${BERRY:-berry}
[ $# -gt 0 ] || set -- "$D"/berry/test_*.be
fails=0
for T in "$@"; do
  T=$(cd "$(dirname "$T")" && pwd)/$(basename "$T")
  W=${TMPDIR:-/tmp}/lorawan_berry_test; rm -rf "$W"; mkdir -p "$W"
  for f in "$SRC"/*.be; do
    sed -e "s#\"/lorawan_keys.json\"#\"$W/lorawan_keys.json\"#" -e "s#\"/lorawan_state.json\"#\"$W/lorawan_state.json\"#" "$f" > "$W/$(basename "$f")"
  done
  cp "$SRC"/*.html "$W"/
  { echo "import global"; echo "global._SRC='$W'"; echo "global._OUT='$W'"; echo "global._TEST='$D/berry'"
    echo "var _f=open(\"$T\") var _s=_f.read() _f.close() compile(_s)()"; } > "$W/run.be"
  echo "== $(basename "$T")"
  out=$(cd "$W" && "$BERRY" "$W/run.be" 2>&1) || true
  echo "$out" | grep -v '^ok: '
  echo "$out" | grep -q '^all passed$' || fails=$((fails + 1))
done
exit $fails
