#!/bin/sh
# Host tests of the ferraris app (native Berry, no device):
#   berry/test_plaus.be  the decision logic in ferraris_plaus.be (pure Berry)
#   berry/test_glue.be   ferraris.be / ferraris_ui.be around it, with mocks of tasmota, webserver,
#                        cam, TFL, light, path and crypto (berry/mock); the app's files on the FS root
#                        are redirected to a temporary directory
#                        and, at its end, ferraris_lw.be with the LoRaWAN app (apps/lorawan; LORAWAN_APP=<dir>
#                        if it is not next to this app; without it those checks are listed as "skip:")
#   berry/test_lw.be     LoRaWAN payload encoder and send policy in ferraris_lw.be (pure Berry) and the
#                        bridge decoder bridge/LwDecoFerraris.be
# Needs a native Berry interpreter: BERRY=/path/to/berry (Tasmota's lib/libesp32/berry, `make`).
# usage: apps/ferraris/test/run_berry_test.sh [test .be ...]   (default: every berry/test_*.be)
set -e
D=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$D/.." && pwd)
BERRY=${BERRY:-berry}
# the LoRaWAN app (apps/lorawan, a separate app) for the LoRaWAN part of test_glue.be
LW=${LORAWAN_APP:-$SRC/../lorawan}
[ $# -gt 0 ] || set -- "$D"/berry/test_*.be
fails=0
for T in "$@"; do
  T=$(cd "$(dirname "$T")" && pwd)/$(basename "$T")
  W=${TMPDIR:-/tmp}/ferraris_berry_test; rm -rf "$W"; mkdir -p "$W"
  for f in "$SRC"/*.be; do
    sed -e "s#\"/ferraris.json\"#\"$W/ferraris.json\"#" -e "s#\"/ferraris_state.json\"#\"$W/ferraris_state.json\"#" \
        -e "s#\"/lorawan_keys.json\"#\"$W/lorawan_keys.json\"#" -e "s#\"/lorawan_state.json\"#\"$W/lorawan_state.json\"#" "$f" > "$W/$(basename "$f")"
  done
  cp "$SRC"/*.html "$W"/
  LWV=""
  if [ -f "$LW/lorawan.be" ]; then
    mkdir -p "$W/lorawan"
    for f in "$LW"/*.be; do
      sed -e "s#\"/lorawan_keys.json\"#\"$W/lorawan_keys.json\"#" -e "s#\"/lorawan_state.json\"#\"$W/lorawan_state.json\"#" "$f" > "$W/lorawan/$(basename "$f")"
    done
    cp "$LW"/*.html "$W/lorawan/"
    LWV="global._LWAPP='$W/lorawan'"
  fi
  { echo "import global"; echo "global._SRC='$W'"; echo "global._BRIDGE='$SRC/bridge'"; echo "global._OUT='$W'"; echo "global._TEST='$D/berry'"; echo "$LWV"
    echo "var _f=open(\"$T\") var _s=_f.read() _f.close() compile(_s)()"; } > "$W/run.be"
  echo "== $(basename "$T")"
  out=$(cd "$W" && "$BERRY" "$W/run.be" 2>&1) || true
  echo "$out" | grep -v '^ok: '
  echo "$out" | grep -q '^all passed$' || fails=$((fails + 1))
done
exit $fails
