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

**Inverted read heads.** Some IR read heads drive their TX inverted (idle low). Then the LP core sees only bad
bytes and no telegrams, and `sml_diag` shows a `hint`. Tick **invert RX** on the page (Diagnostics, LP UART row) or
send `sml_invert 1`. `ULP.uart_init` and the IDF LP UART config have no inversion option, so Berry writes the flag
to LP RAM (`lp_uart_invert`) and the LP core sets the LP UART's `rxd_inv` bit on its next loop pass (and again
whenever the HP side re-inits the UART). It applies live, without a reload: the table, the values and the history
ring stay, and the parser resyncs on the next telegram. The setting is saved in the JSON file.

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

1. the version word `lp_sml_version` (`0x534D4C04`),
2. the code itself (`.vector/.text/.rodata`, everything below `obis_configs`) against the embedded binary,
3. the heartbeat `lp_heartbeat`, which the LP main loop increments, must move.

If all three match, Berry **attaches**: no `ULP.load`/`ULP.run`, and the OBIS table, the values and the counters are kept.
Otherwise (power-on, new binary, stopped core) it loads the binary, writes the load time to `lp_load_stamp`
and restores the table from the JSON file. "Reload LP core" on the page (or `sml_reload`) forces a load.

## Persistence: `/lp_uart_sml.json`

```json
{"version":2,"table":[{"obis":"0100010800ff","name":"Import","unit":30,"scaler":-1,"hist":"auto"}, ...],
 "hist":{"interval":900,"wake":80},"uart":{"invert":false}}
```

(`version` 1 files, without `hist`, still load. Without `uart`, the invert flag in LP RAM is kept, 0 after a load.)

Every save on the page (or `sml_table <json>`) writes LP RAM (live) **and** this file. The file is used after a fresh
load; if it's missing or invalid, the binary's defaults stay: 1.8.0 and 2.8.0 (Wh) and 16.7.0 (W), which most
SML meters send (eHZ, AS2020, ISKRA, ...). Names only live in Berry and
this file. `set_obis_config` writes LP RAM only and is not saved.

## History: a ring in LP RAM

The HP core may sleep for up to a day; the LP core keeps one **record per interval** (default 15 min) in a ring in
LP RAM, and Berry drains it when the HP core runs.

- **Columns**: each table row has a history mode: `counter`, `profile`, `off` or `auto` (counter for Wh/varh,
  profile for W, V, A, Hz, VA/var; off otherwise). Up to 6 columns.
  - counter: the meter's value at the interval end as a signed 32-bit delta to a 64-bit base in the ring header
    (set from the first value; ±2³¹ raw units, e.g. ±21 GWh at 10⁻² Wh). The per-interval consumption is the
    difference to the record before.
  - profile: mean, min and max of all telegrams in the interval as int16 in the **row's scaler** (the meter's scaler
    is converted; out of range: clamped to ±32767 and flagged). Choose the scaler so the range fits:
    W with scaler 0 covers ±32.7 kW.
- **Record**: 6-byte header (seq low byte, flags, time) + 4 B per counter + 6 B per profile column; for the AS2020
  default (2 counters + power) 20 B. Flags: `1` time is the meter's secIndex, `2` no telegram in the interval,
  `4` a profile value was clamped, `8` a counter had another scaler than the base (value dropped), `16` first record.
- **Time**: the secIndex (meter seconds counter) of the last telegram in the interval, if the meter sends one,
  else the LP timer (RC_SLOW clock, nominally 531.25 units/s; 578 measured on a C6, i.e. 9 % off). At each drain Berry maps both to UTC: the
  secIndex through the last telegram's secIndex and its LP time; LP times through the LP rate measured against NTP
  between the last drain and now (`src` in the JSON: `sec`, `lp`, or `est` = from the schedule when the
  secIndex is implausible). Intervals end on UTC multiples of the interval: Berry measures the LP clock against
  NTP, corrects the interval length and moves the current interval's end back onto the grid when it drifts
  (`first_end_lt`, applied once by the LP core); `ts` is then the exact interval end.
- **Size**: the ring is 1940 B (`HIST_DATA_BYTES`): 96 records = **24 h** at 15 min with the AS2020 table,
  64 records with the 6-column loopback demo. The 8 KB LP RAM (code, table, learn mode, ring, stack) doesn't leave
  room for more; a longer interval stretches it (30 min = 48 h).
- **Full ring**: the oldest record is dropped (one before the oldest stays as reference for the first delta) and
  `overflows` counts it. With `wake` (default 80 %, 0 = off) the LP core asks the HP core to wake up once that many
  records are unread (`ulp_lp_core_wakeup_main_processor`, repeated with every further record). That only helps if
  the HP core sleeps with the ULP as a wake source (`ULP.sleep()`, i.e. deep sleep); while it runs, the drain handles it.
- **Start**: after a load the LP core only starts with its first wake-up (`ULP.wake_period`, 5 s), so the ring is
  started from `every_second` once the heartbeat moves; the status shows "waiting for the LP core" until then.
  `wakes` counts since the load, `overflows` since the ring start.
- **Layout**: the ring header holds magic, write/read index (single producer, single consumer: LP writes `write_seq`,
  Berry writes `read_seq`), interval, columns with their bases, overflow and wake counters, and the NTP calibration pair.
  A new table, mode or interval restarts the ring (unread records are dropped); attaching after an HP restart keeps it.

### Drain

`sml_hist_drain` (or the page's "Drain now", or automatically with every new record while MQTT is connected)
publishes the unread records with `tasmota.publish_result` (`tele/<topic>/RESULT`, or `tele/<topic>/SML_HIST` with `SetOption4 1`)
in batches of ≤900 B and advances the read index. Without MQTT the batches go to the console only, in batches of
≤600 B (Tasmota cuts log lines at ~700 chars); the command answers with a summary. The page's "Drain now" shows
the JSON.

```json
{"SML_HIST":{"iv":900,"from":0,"to":1,"left":0,"ov":0,"rec":[
 {"seq":0,"ts":1765659799,"src":"sec","fl":17,"Import":{"v":523767.70,"d":0.01},"Export":{"v":95323.64,"d":0.00},
  "Power":{"mean":22,"min":22,"max":23}},
 {"seq":1,"ts":1765659900,"src":"lp","fl":2,"Import":{"v":523767.70,"d":0.00},"Export":{"v":95323.64,"d":0.00},"Power":null}]}}
```

`ts` is the interval end (UTC; `null` without NTP, then `t` carries the raw time; counters are the values of the
interval's last telegram), `v` the counter value and `d`
the consumption in the interval (`null` when the record before is gone), `left` the records still unread after
this batch, `ov` the overflow counter.

### LoRaWAN uplinks

`lp_uart_sml_lora.be` (compiled on demand) turns the records into compact uplinks: **hourly aggregates** (default)
or a **daily summary**, split so every payload fits a maximum size, e.g. 51 B (EU868 DR0–2, SF12–10) or 222 B
(DR5, SF7). The C6 has no LoRa radio, so `sml_lora [hour|day] [max]` only returns the payloads (hex) for the unread
records; a board with a radio would send them (e.g. with Tasmota's `LoRaWanSend`) and then `sml_hist_drain`.
Only complete periods (UTC hours/days) are encoded. The TTN v3 formatter is `lora/ttn_decoder.js`.

Format version 1 (all multi-byte fields big endian, varints LEB128):

| bytes | |
|---|---|
| 1 | version `0x01` |
| 1 | flags: bits 0–1 period (1 = hour, 2 = day), bit 2 absolute counter values present, bit 3 last period incomplete |
| 4 | start of the first period, UTC seconds |
| 1 | number of columns |
| 2 or 5 per column | OBIS id (1 = 1.8.0, 2 = 2.8.0, 3 = 16.7.0, 4/5 = 1.8.1/2, 6/7 = 2.8.1/2, 8 = 15.7.0, 9–11 = 36/56/76.7.0, 12–14 = 32/52/72.7.0, 15–17 = 31/51/71.7.0, 18 = 14.7.0, 19/20 = 3.8.0/4.8.0; 0 = followed by C, D, E), then bit 7 profile, bits 0–3 scaler + 8 |
| varint per counter (if bit 2) | value + 1 at the end of the first period (0 = unknown) |
| per period, per column | counter: zigzag(consumption) + 1 (0 = unknown); profile: zigzag(mean) + 1 (0 = no data), mean − min, max − mean |

Periods follow each other without gaps until the end of the payload. Counters are sent in Wh/varh (the column's
scaler if it is ≥ 0); the consumption is the difference of the rounded meter values, so the hours add up exactly.
Profiles keep the row's scaler. Absolute values go into the first uplink of a batch (`abs` option: `first`, `all`,
`none`). For the AS2020 table (2 counters + power) an hour takes ~5 B: 22 hours fit 4 uplinks of ≤51 B
(23 B header with absolute values) or one of 126 B; a daily summary is 25 B.

Decoded (TTN):

```json
{"version":1,"period_s":3600,"t0":"2025-12-12T00:00:00.000Z","partial":false,
 "columns":[{"obis":"1.8.0","kind":"counter","scaler":0},{"obis":"2.8.0","kind":"counter","scaler":0},{"obis":"16.7.0","kind":"profile","scaler":0}],
 "periods":[{"start":"2025-12-12T00:00:00.000Z","end":"2025-12-12T01:00:00.000Z",
   "1.8.0":{"d":36,"v":523804},"2.8.0":{"d":0,"v":95324},"16.7.0":{"mean":36,"min":20,"max":56}}, ...]}
```

## Web UI: `/lp_uart_sml` (Configuration -> LP UART SML)

- **OBIS table**: code (`1-0:1.8.0*255`, `1.8.0` or hex `0100010800ff`; the other form is shown below the field),
  name, DLMS unit (dropdown, or "other" with a code), scaler 10⁻³..10³, history mode, live value and age, delete. "Add" adds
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
- **History**: fill level, unread records and capacity, oldest/newest timestamps, overflows, time source and
  LP clock rate, columns, wake threshold and wake requests, last drain; interval/wake settings; "Drain now"
  (shows the JSON).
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
| `sml_diag` | LP state, counters, telegram age, stack, RX invert (`invert` = setting, `invert_hw` = bit read back by the LP core), `hint` |
| `sml_invert [0\|1]` | show or set (live, saved) the RX inversion |
| `sml_reload` | load the LP binary again (resets LP RAM), restore the table from the JSON file |
| `sml_hist` | history status; `sml_hist {"interval":900,"wake":80}` sets and saves interval (s) and wake threshold (%) |
| `sml_hist_read [n]` | the next `n` (10) unread records as JSON, without draining |
| `sml_hist_drain [n]` | publish (MQTT) or print the unread records and advance the read index |
| `sml_lora [hour\|day] [max]` | LoRaWAN payloads (hex) for the unread records (not drained) |
| `sml_test_send [ehz\|as2020\|crc\|junk]` | demo: send a test telegram on GPIO7 |
| `get_obis_values`, `get_obis_configs`, `get_obis_config <i>`, `get_obis_value <i>` | table/values (`get_obis_values`: exact value, raw, meter scaler) |
| `set_obis_config <i>,<obis>,<unit>,<scaler>` | set entry `i` (0..9) in LP RAM only (not saved) |

## LP RAM

8192 B (`CONFIG_ULP_COPROC_RESERVE_MEM`; Tasmota's `ULP.get_mem`/`set_mem` reach words 0..2047, so a larger reserve
wouldn't help without a firmware change). Layout of this build:

| | bytes |
|---|---|
| code + rodata (`-Os -flto -msave-restore`, LP UART FIFO read directly, no newlib; everything below `obis_configs`) | 4876 |
| OBIS table, raw values, scalers, modes, counters, learn ring (128 B), parser state | ~700 |
| history ring: header 168 B + data 1940 B | 2108 |
| stack (`end` .. `__stack_top` 0x50001FF0) | 508 |

The variables Berry uses are marked `LP_SHARED` (`used, externally_visible`) so LTO keeps their symbols and
never assumes it sees all their accesses. The LP core paints the stack area at start; Berry reports the
high-water mark (`sml_diag` `stack_peak`): 160 B measured on a C6 while parsing telegrams and closing intervals,
which leaves ~350 B. `HIST_DATA_BYTES` sets the ring size.

## Tests (host)

- `test/run_host_test.sh [captures...]` compiles `sml.c` and `main.c` natively (stubs in `test/stub`) and runs every
  telegram in `test/telegrams/` (eHZ, three AS2020-like) plus any `.hex` files or directories given (one telegram per
  line, e.g. real captures). Each telegram must reach `SML_FINAL` without bad bytes, every numeric OBIS entry must be
  reported once (the AS2020's last entry used to come twice), and known values and secIndex are checked.
- `test/run_berry_test.sh <rendered dir>` runs the rendered Berry files natively against mocks (`test/berry/`):
  exact decimals, the AS2020 test telegram (rebuilt byte for byte, CRCs), table rewrite, attach, the page.
  It needs a native Berry (`BERRY=…/lib/libesp32/berry/berry`, `make` in Tasmota's Berry dir).
- `test/berry/test_hist.be` (run by `run_berry_test.sh`): ring start/restart on table, mode and interval changes, and a drain
  of a ring written by the real `main.c` (`run_host_test.sh -d ring.bin`): deltas, mean/min/max, timestamps, JSON, chunking.
- `test/berry/test_lora.be` + `test/lora_roundtrip.js` (run by `run_berry_test.sh`, needs `node`): the Berry encoder
  encodes 22 h of records written by `main.c` (`run_host_test.sh -D day.bin`: a telegram a minute, a 2 h gap) hourly
  and daily at 51 and 222 B; the TTN decoder decodes them and every period is compared with aggregates computed
  independently from the drained JSON.
- `test/make_as2020_dummy.py capture.hex…` makes such test telegrams from real captures without the meter's identity.

## Build

Build the LP binary with ESP-IDF v5.5 (`idf.py set-target esp32c6 && idf.py build`, or the repo's Docker image),
then render the Berry files with `ulp2berry -r -w`. Copy all `lp_uart_sml*.be` and `ulp2berry.be` to the file system.
Load the result manually first (`br load("/lp_uart_sml.autoexec.be")`); only rename it to `autoexec.be` once it has run cleanly.
