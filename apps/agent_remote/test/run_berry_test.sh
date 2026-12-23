#!/bin/sh
# Host tests of the agent_remote app (native Berry, no device):
#   berry/test_agent_remote.be  agent_remote.be (HTTP ops, token, queue, ttl, answers, callback retries,
#                               commands) and agent_remote_ui.be (screens, buttons, dimming) with mocks of
#                               tasmota, webserver, webclient and lv (berry/mock: lv is a stub that tracks
#                               texts, hidden flags and click callbacks; nothing is drawn)
# The config file on the FS root is redirected to a temporary directory.
# Needs a native Berry interpreter (not installed system-wide). $BERRY is used if set,
# else `berry` on PATH.
# To build one: copy Tasmota's lib/libesp32/berry (+ berry_int64 next to it) somewhere and run `make` in it.
# usage: apps/agent_remote/test/run_berry_test.sh [test .be ...]   (default: every berry/test_*.be)
set -e
D=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$D/.." && pwd)
if [ -z "$BERRY" ]; then
  BERRY=$(command -v berry || true)
fi
if [ -z "$BERRY" ] || [ ! -x "$BERRY" ] && ! command -v "$BERRY" >/dev/null 2>&1; then
  echo "No native Berry interpreter found. Set BERRY=/path/to/berry, or build one:" >&2
  echo "  cp -R <Tasmota>/lib/libesp32/berry <Tasmota>/lib/libesp32/berry_int64 /some/dir/ && make -C /some/dir/berry" >&2
  exit 2
fi
echo "berry: $BERRY"
[ $# -gt 0 ] || set -- "$D"/berry/test_*.be
fails=0
for T in "$@"; do
  T=$(cd "$(dirname "$T")" && pwd)/$(basename "$T")
  W=${TMPDIR:-/tmp}/agent_remote_berry_test; rm -rf "$W"; mkdir -p "$W"
  for f in "$SRC"/*.be; do
    sed -e "s#\"/agent_remote.json\"#\"$W/agent_remote.json\"#" "$f" > "$W/$(basename "$f")"
  done
  { echo "import global"; echo "global._SRC='$W'"; echo "global._OUT='$W'"; echo "global._TEST='$D/berry'"
    echo "var _f=open(\"$T\") var _s=_f.read() _f.close() compile(_s)()"; } > "$W/run.be"
  echo "== $(basename "$T")"
  out=$(cd "$W" && "$BERRY" "$W/run.be" 2>&1) || true
  echo "$out" | grep -v '^ok: '
  echo "$out" | grep -q '^all passed$' || fails=$((fails + 1))
done
exit $fails
