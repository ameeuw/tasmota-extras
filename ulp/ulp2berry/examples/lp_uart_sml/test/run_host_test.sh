#!/bin/sh
# Native host test of the LP core code (sml.c + main.c).
# usage: test/run_host_test.sh [more .hex files or dirs, e.g. real captures]
set -e
D=$(cd "$(dirname "$0")" && pwd)
OUT=${TMPDIR:-/tmp}/lp_uart_sml_host_test
cc -std=c11 -Wall -Wextra -Wno-unused-function -O1 -g -fsanitize=address,undefined \
  -I"$D/stub" -I"$D/../main/lp_core/lib" \
  -o "$OUT" "$D/host_test.c" "$D/../main/lp_core/lib/sml.c"
"$OUT" "$D/telegrams" "$@"
