| Supported Targets | ESP32-C5 | ESP32-C6 | ESP32-P4 |
| ----------------- | -------- | -------- | -------- |

# LP UART SML Example

The LP core reads SML telegrams (smart-meter IR head) from the LP UART, parses them with
[sml_parser](https://github.com/olliiiver/sml_parser) and stores the values of up to 10 configured
OBIS codes in LP RAM. Tasmota/Berry reads the values and edits the OBIS table through `ULP.get_mem/set_mem`.

Values are stored as the meter sends them: a raw **int64** plus the meter's scaler (value = raw × 10^scaler).
A float can't hold a 500 kWh counter with the 0.01 Wh resolution an AS2020 sends; Berry's reals are 32-bit
floats too, so the driver formats the exact decimal from the two words (`value_str()`, JSON, web rows).
The LP core also extracts the meter's **secIndex** (SML_Time choice 1 in actSensorTime/refTime/valTime,
a seconds counter, +1 per telegram on the AS2020) and records whether the last telegram had one.

## Wiring

| | ESP32-C6 / C5 | ESP32-P4 |
|---|---|---|
| LP UART RX (meter IR head TX) | GPIO4 | GPIO15 |
| LP UART TX (unused) | GPIO5 | GPIO14 |

The LP UART pins are fixed (IOMUX); the driver rejects any other pin. **9600 baud, 8N1** (the usual SML setting).

### Loopback demo without a meter

`sml_test_send` (or "Send eHZ telegram" on the page) opens an HP serial port with TX on **GPIO7**
and sends a recorded eHZ telegram. Bridge **GPIO7 -> GPIO4**. It contains:

| OBIS | unit | value |
|---|---|---|
| 1-0:1.8.0 (`0100010800ff`) | 30 (Wh) | 2993.0 |
| 1-0:1.8.1 (`0100010801ff`) | 30 (Wh) | 123456.7 |
| 1-0:1.8.2 (`0100010802ff`) | 30 (Wh) | 0.0 |
| 1-0:15.7.0 (`01000f0700ff`) | 27 (W) | 1213.3 |

`sml_test_send as2020` ("Send AS2020 telegram") sends an AS2020-like telegram (Honeywell/Elster): a real capture
with the meter ID, client ID and transaction ID replaced by dummies (`test/make_as2020_dummy.py`). On every send
the secIndex follows the HP clock, 16.7.0 cycles through 20..56 W and 1.8.0 integrates it; the message and
transport CRCs are recomputed.

| OBIS | unit | scaler | value |
|---|---|---|---|
| 1-0:1.8.0 | 30 (Wh) | -2 (uint32) | 523767.69 Wh and up |
| 1-0:2.8.0 | 30 (Wh) | -2 (uint24) | 95323.64 Wh |
| 1-0:16.7.0 | 27 (W) | -1 (int16) | 20.0..56.0 W |

The profile "Loopback demo" configures the codes of both telegrams. `sml_test_send crc` sends the eHZ telegram with one value byte
changed (the CRC no longer matches, so it must be rejected), `sml_test_send junk` sends 32 garbage bytes.
The HP port (GPIO6/7) is only opened on the first send.

## LP core lifetime: attach, don't reload

The LP core is meant to run the same binary the whole time. LP RAM and the LP core survive an HP restart
(verified on a C6: `Restart 1` and a panic, `Restart -1`; not verified: watchdog reset, OTA), so on every (re)load
the driver first checks LP RAM:

1. the version word `lp_sml_version` (`0x534D4C03`),
2. the code itself (`.vector/.text/.rodata`, everything below `obis_configs`) against the embedded binary,
3. the heartbeat `lp_heartbeat`, which the LP main loop increments, must move.

If all three match, Berry **attaches**: no `ULP.load`/`ULP.run`, and the OBIS table, the values and the counters are kept.
Otherwise (power-on, new binary, stopped core) it loads the binary, writes the load time to `lp_load_stamp`
and restores the table from the JSON file. "Reload LP core" on the page (or `sml_reload`) forces a load.

## Persistence: `/lp_uart_sml.json`

```json
{"version":1,"table":[{"obis":"0100010800ff","name":"Import","unit":30,"scaler":-1}, ...]}
```

Every save on the page (or `sml_table <json>`) writes LP RAM (live) **and** this file. The file is used after a fresh
load; if it's missing or invalid, the binary's defaults stay: 1.8.0 and 2.8.0 (Wh) and 16.7.0 (W), which most
SML meters send (eHZ, AS2020, ISKRA, ...). Names only live in Berry and
this file. `set_obis_config` writes LP RAM only and is not saved.

## Web UI: `/lp_uart_sml` (Configuration -> LP UART SML)

- **OBIS table**: code (`1-0:1.8.0*255`, `1.8.0` or hex `0100010800ff`; the other form is shown below the field),
  name, DLMS unit (dropdown, or "other" with a code), scaler 10⁻³..10³, live value and age, delete. "Add" adds
  an empty row or a preset (1.8.0/2.8.0 and tariffs, 16.7.0, 15.7.0, 36/56/76.7.0, 32/52/72.7.0, 31/51/71.7.0, 14.7.0).
  Errors (bad code, duplicates, bad names, table full) are shown before anything is written.
- **Scaler**: SML telegrams carry their own scaler and the LP core uses the meter's. The scaler set here is what
  you expect: it sets the decimals and the preview (`raw 29930 × 10⁻¹ = 2993.0 Wh`). If the meter sends another
  scaler the preview says so.
- **Learn**: the LP core remembers the last 8 numeric codes it saw that aren't in the table (or are, with another unit),
  with unit, scaler and raw value, from telegrams with a good CRC only. "Add" puts the code into the table with
  its unit and scaler and saves.
- **Profiles, import, export**: eHZ/generic, Honeywell (Elster) AS2020, EasyMeter Q3A, ISKRA MT175, loopback demo (typical codes; check them with
  learn mode). Export/import the table as the JSON above. Both only fill the form; Save applies it.
- **Diagnostics**: LP core state ("running since …, attached" or "freshly loaded"), heartbeat, LP UART pins/baud
  (and the `ULP.uart_init` error, if any), telegrams OK, CRC rejects, bad bytes, last good telegram (stale after 60 s),
  LP stack high-water mark, test/bad-CRC/garbage telegrams, reload.
- **LP RAM**: a map of the 8 KB LP RAM and the regions grouped by purpose, derived from the ulp2berry symbol table;
  the raw symbols are under "Advanced".

The page itself (`lp_uart_sml_page.be`) is compiled on demand and dropped afterwards, so its HTML/JS doesn't stay
in the heap. `lp_uart_sml_config.be` (always loaded) serves the live status (`GET /lp_uart_sml?st=1`, polled every 2 s)
and the actions (`POST`).

Main page and teleperiod/`Status 10` use the names: `"SML":{"Import":2993.0,"Power":1213.3}`; the web rows show the
unit and the OBIS code as tooltip.

## Tasmota commands

| command | |
|---|---|
| `sml_table` | table with names; `sml_table [{"obis":"1.8.0","name":"Import","unit":30,"scaler":-1},...]` validates, writes and saves |
| `sml_learn` | codes seen in telegrams but not in the table |
| `sml_diag` | LP state, counters, telegram age, stack |
| `sml_reload` | load the LP binary again (resets LP RAM), restore the table from the JSON file |
| `sml_test_send [ehz\|as2020\|crc\|junk]` | demo: send a test telegram on GPIO7 |
| `get_obis_values`, `get_obis_configs`, `get_obis_config <i>`, `get_obis_value <i>` | table/values (`get_obis_values`: exact value, raw, meter scaler) |
| `set_obis_config <i>,<obis>,<unit>,<scaler>` | set entry `i` (0..9) in LP RAM only (not saved) |

## LP RAM

8192 B (`CONFIG_ULP_COPROC_RESERVE_MEM`). Learn mode adds 128 B ring + 20 B counters/masks + 12 B scalers and ~0.5 KB code;
the static image ends at 0x50001C4C, which leaves 932 B for the stack (the read buffer in `main` was cut from 256 to 64 B).
Measured high-water mark: 272 B.

## Tests (host)

- `test/run_host_test.sh [captures...]` compiles `sml.c` and `main.c` natively (stubs in `test/stub`) and runs every
  telegram in `test/telegrams/` (eHZ, three AS2020-like) plus any `.hex` files or directories given (one telegram per
  line, e.g. real captures). Each telegram must reach `SML_FINAL` without bad bytes, every numeric OBIS entry must be
  reported once (the AS2020's last entry used to come twice), and known values and secIndex are checked.
- `test/run_berry_test.sh <rendered dir>` runs the rendered Berry files natively against mocks (`test/berry/`):
  exact decimals, the AS2020 test telegram (rebuilt byte for byte, CRCs), table rewrite, attach, the page.
  It needs a native Berry (`BERRY=…/lib/libesp32/berry/berry`, `make` in Tasmota's Berry dir).
- `test/make_as2020_dummy.py capture.hex…` makes such test telegrams from real captures without the meter's identity.

## Build

Build the LP binary with ESP-IDF v5.5 (`idf.py set-target esp32c6 && idf.py build`, or the repo's Docker image),
then render the Berry files with `ulp2berry -r -w`. Copy all `lp_uart_sml*.be` and `ulp2berry.be` to the file system.
Load the result manually first (`br load("/lp_uart_sml.autoexec.be")`); only rename it to `autoexec.be` once it has run cleanly.
