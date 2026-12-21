# Ferraris meter reader (`ferraris.tapp`)

Reads the counter drums of a Ferraris (rotating disc) electricity meter with an ESP32-S3 camera
board running Tasmota. It takes a camera frame, cuts out one 20x32 window per digit (ROI), and
classifies each window with a small TFLite CNN (`dig-class11`: digits 0-9 plus "not a digit").
A web page on the device takes a picture, lets you draw the ROIs, runs test reads, and saves the config.

This replaces the earlier `pq_vision` code (`pq_vision.be`, `pq_vision_ui.be`,
`pq_vision_calibrator.be`, `pq_vision_rois.json`, and `snippets/pq_vision.be` on the `pq_vision`
branch). That code was built on the legacy webcam driver (`wcgetframe` / `wcconvertframe`, `Wc*`
commands), and it does not run on firmware built with the Berry `cam` module.

## Files

| file | in .tapp | purpose |
|---|---|---|
| `autoexec.be` | yes | entry point; loads `ferraris.be` from the archive (or from `/` when installed as loose files) |
| `ferraris.be` | yes | the app: camera, crops, TFL inference, commands, MQTT result |
| `ferraris_plaus.be` | yes | plausibility check of the readings (pure Berry, no Tasmota calls), see [Accepted reading](#accepted-reading-plausibility-check) |
| `ferraris_lw.be` | yes | optional [LoRaWAN uplink](#lorawan-uplink) of the accepted readings: payload encoder and send policy (pure Berry) and the glue that sends through the LoRaWAN app (`lorawan.tapp`) |
| `bridge/LwDecoFerraris.be` | no | decoder for a Tasmota LoRaWAN bridge (goes on the bridge, not on the reader) |
| `ferraris_ui.be` | yes | web UI driver and routes (`/ferraris`, `/fer_*`) |
| `ferraris_ui.html` | yes | the page (inline CSS/JS, no CDN; includes the LLM auto-configuration and its prompt), streamed from the archive in 1 KB chunks |
| `ferraris_default.json` | yes | bundled default config; **the ROIs are for one specific meter/camera mounting** and only an example |
| `manifest.json` | yes | name/version for Tasmota's Extension Manager |
| `tools/rgb2png.py`, `tools/draw_rois.py` | no | desktop helpers to inspect `FerrarisSnap` output (need Pillow) |
| `test/` | no | host tests (native Berry), see [Host tests](#host-tests) |
| model `dig-class11_2000_s2_q.tflite` | **no** | must be uploaded separately, see [Model](#model) |

## Firmware requirements

An ESP32-S3 with **PSRAM** (decoding a 640x480 frame to RGB888 needs about 900 KB). Tested on Tasmota
15.5.0.2 (fork `ameeuw/Tasmota` branch `vision-cam` @ `95098d0`) with an environment like this:

```ini
[env:tasmota32s3-qio_opi-vision-cam]
extends          = env:tasmota32_base
board            = esp32s3-qio_opi
build_flags      = ${env:tasmota32_base.build_flags}
                   -DUSE_WEBCAM
                   -DUSE_BERRY_CAM          ; Berry `cam` module (implies the setup-only webcam driver)
                   -DUSE_BERRY_IMAGE        ; Berry `img` class (JPEG -> RGB888, get_buffer crops)
                   -DUSE_BERRY_TF_LITE      ; Berry `TFL` module
                   -DESP_NN                 ; optimised kernels
lib_extra_dirs   = lib/libesp32, lib/libesp32_div, lib/lib_basic, lib/lib_ssl, lib/lib_rf,
                   lib/lib_i2c, lib/lib_div, lib/libesp32_ml
```

**Required fixes:** the ESP-NN softmax fix (see [below](#required-firmware-fix-esp-nn-softmax-first-inference-crash)),
and on the S3 this build fix.

**S3 build fix (upstream bug):** `xdrv_52_3_berry_webcam.ino` calls `WcSetup(WcBerry.mode)`, which is
ambiguous on the S3 because the ESP32-P4 CSI driver's `WcSetup(bool)` prototype is generated there too.
Cast the argument:

```diff
-    int result = WcSetup(WcBerry.mode);
+    int result = WcSetup((int32_t)WcBerry.mode);
```

Notes on this build:
- With the Berry `cam` module the legacy webcam interface is compiled out: no `Wc*` commands, no
  stream/`/snapshot.jpg`, and the camera stays off until the app calls `cam.setup()`. Sensor settings
  stored earlier with `Wc*` commands (exposure etc.) still apply, but they cannot be changed from this
  build.
- `cam.setup()` returns its argument, not the result; the app checks `cam.info()["width"]` instead.

## Install

1. Upload `dig-class11_2000_s2_q.tflite` to the file system root (Consoles -> Manage File system).
   The app loads the model once per boot (8 s after start), so restart after uploading it.
2. Upload `ferraris.tapp` to the root (`/ferraris.tapp`) or to `/.extensions/`. Tasmota runs every
   `*.tapp` in `/.extensions/` and `/` at boot, before `/autoexec.be`.
   For the optional [LoRaWAN uplink](#lorawan-uplink) also upload `lorawan.tapp` (the LoRaWAN app).
3. Make sure no `/autoexec.be` still loads an older copy of `ferraris.be` (a second copy is detected
   and skipped, but an old loose version without that check would register everything twice).
4. If the board has a light for the meter and the [light](#light) mode stays at `read` (default): run
   `SetOption0 0` once (do not save the power state). Otherwise every switch of the light writes
   Tasmota's settings to flash, see [Flash wear](#light).
5. `Restart 1`. The main menu now has a **Ferraris meter** button.

The app also runs as loose files: copy `autoexec.be`, `ferraris.be`, `ferraris_ui.be`,
`ferraris_ui.html` (and optionally `ferraris_default.json`) to the root.

Stopping it from the Extension Manager is not supported. The TFL task keeps a pointer into the
model buffer, so restart the device instead. For the same reason, use `Restart 1` after changing
`.be` files, not `BrRestart`.

## Where files live

`.tapp` archives are read-only (stored ZIP, opened as `/ferraris.tapp#<file>`; `tasmota.wd` holds
`/ferraris.tapp#` only while a file is being loaded, so the app records it at load time).

| what | path |
|---|---|
| live config (written by Save, `FerrarisRois`, `FerrarisSet`) | `/ferraris.json` (FS root) |
| default config, used while `/ferraris.json` does not exist | `ferraris_default.json` inside the archive (loose: `/ferraris_default.json`); else built-in defaults |
| model | `/<model>` on the FS root first, then inside the archive |
| UI page | `ferraris_ui.html` inside the archive (loose: `/ferraris_ui.html`) |
| `FerrarisSnap` output | `/ferraris_snap.jpg`, `/ferraris_crops.rgb` |
| accepted values (plausibility check) | `/ferraris_state.json` (FS root), only while a value is accepted |
| LoRaWAN keys and session | belong to the LoRaWAN app (`lorawan.tapp`): `/lorawan_keys.json`, `/lorawan_state.json`; never in `ferraris.json` |

To start over with the bundled defaults, delete `/ferraris.json` and restart.

## Commands

| command | effect |
|---|---|
| `FerrarisRead` | asynchronous read: capture, crop all ROIs, classify. The result is logged, published as `{"Ferraris":{...}}` on `stat/<topic>/FERRARIS`, and kept for `FerrarisLast` |
| `FerrarisLast` | last result: `{"Ferraris":{"rows":["036249","20980N"],"raw":[...],"digits":[...],"conf":[%...],"unc":[...],"ms":...,"time":...}}` |
| `FerrarisSnap` | writes `/ferraris_snap.jpg` (sensor JPEG) and `/ferraris_crops.rgb` (raw RGB888 mosaic of the exact model inputs, (n*20)x32). With light mode `read` it answers `{"FerrarisSnap":{"wait":ms}}`, takes the pictures once the light has settled and logs the result |
| `FerrarisRois [json]` | show or replace the ROI list `[[x,y,w,h],...]` (saved) |
| `FerrarisSet {"k":v,...}` | change `mode`, `frames`, `bgr`, `rows`, `names`, `thr`, `auto`, `model`, `light`, `light_ms` and the plausibility keys (saved) |
| `FerrarisAuto <s>` | read every s seconds, 0 = off (runtime only; the persistent interval is `auto`) |
| `FerrarisState` | accepted reading per row, see [Accepted reading](#accepted-reading-plausibility-check) |
| `FerrarisAccept<n> [digits]` | accept a value for row n (1 = first row) by hand, e.g. `FerrarisAccept1 059506`; without digits the last read of that row (refused if a digit was uncertain) |
| `FerrarisReset<n>` | forget the accepted value of row n; `FerrarisReset0` = all rows (note: `FerrarisReset` without a number is row 1) |
| `FerrarisLw` | [LoRaWAN](#lorawan-uplink) status (no keys; `app`: `ok`, `missing` = LoRaWAN app not installed, `old` = too old) |
| `FerrarisLwSend` | one LoRaWAN uplink of the accepted values now, handed to the LoRaWAN app (the spacing does not apply; its duty cycle and a running read still hold it back) |

The `Lw*` commands (`LwNode`, `LwEnable`, `LwJoin`, `LwForget`, `LwRadio`, `LwSelfTest`) belong to the LoRaWAN app (`lorawan.tapp`).

In the result:
- `accepted` (only while the plausibility check is on): the accepted reading per row, see below;
- `rows` uses the last good value for uncertain digits;
- `raw` is what the model saw (`N` = not a digit);
- `unc` lists the indices of uncertain digits (class N, or confidence below `thr`).

If no good value is known yet, an uncertain digit shows as `?`, or as `N` for not-a-digit. Last-good
values are kept in RAM only. They reset on reboot and when the ROIs change.

A read takes about 1 s per digit (12 digits: about 13 s), plus the light settle time (`light_ms`,
2.5 s) with light mode `read`.

To check the ROIs offline: `FerrarisSnap`, download the two files via `/ufsd?download=/...`, then
`python tools/rgb2png.py ferraris_crops.rgb <n*20> 32 crops.png 4` and
`python tools/draw_rois.py ferraris_snap.jpg rois.json out.png 2`
(rois as `[{"x":..,"y":..,"w":..,"h":..}]`).

## Web UI (`/ferraris`)

The page follows the order of the task in five numbered sections. On a wide screen the picture stays
in view on the left; on a phone the sections are stacked. It follows the light or dark setting of the
browser and loads nothing from outside the device.

1. **Picture and digit boxes**: **Take picture** fetches a fresh JPEG at the selected frame size (not
   stored). The ROI editor works on the picture:
   - drag a box to move it, use the yellow corner to resize it, arrow keys move by 1 px (Shift: resize),
     Delete removes it;
   - **Add box** and **Delete box**;
   - under *Exact positions and sizes*: a table with the row (register), order and x/y/w/h of each box,
     **Sort left to right**, and the lock to the 20:32 shape.
2. **Find the digits automatically** (optional): lets a vision model find the digit boxes, see
   [below](#auto-configuration-with-an-llm).
3. **Test read**: runs the model with the boxes and settings on the page, without saving them. It shows
   the assembled reading, and per digit the 20x32 crop the model saw, the value and the confidence
   (green: >= threshold; orange with `?`: below it; red `N` with a cross: not a digit). Test reads do
   not touch `FerrarisLast`, the last-good values or MQTT.
4. **Settings**: the auto-read interval and, for the [check of new readings](#accepted-reading-plausibility-check),
   the unit of the last drum and per register the maximum power and the direction; under *Advanced* the
   confidence threshold, row names, frame size, frames to average, BGR, the [light](#light) mode and settle
   time, and the rest of the check (on/off, confirmation counts, automatic correction). They take effect when saved. Changing the frame size scales the boxes with the picture; a
   button next to the message keeps the old pixel positions instead.
5. **Save** writes `/ferraris.json`. **Revert** re-reads it (and asks first if there are unsaved
   changes). While there are unsaved changes, Save and Revert stay in view at the bottom of the window
   (not while a proposal from the automatic setup waits for its check).

**LoRaWAN** (optional) shows the status of the [LoRaWAN uplink](#lorawan-uplink) (LoRaWAN app installed /
too old / off, DevEUI and device address, joined, last uplink, frame counter, next uplink, last error) with a
link to the **LoRaWAN node** page of the LoRaWAN app, which holds the keys. The on/off switch, spacing and
heartbeat are under Settings, *Advanced*.

**Accepted reading** shows per register the accepted value in kWh, since when it holds and how it was
accepted, the last read, and in plain words why the latest read was held back or rejected. **Accept
current reading** opens a field with the last read filled in: compare it with the meter, correct it, and
confirm it in the page. **Reset** asks in the page before it forgets the value. Neither uses a browser
dialog. The area is filled when the page loads, after a test read and after each action; **Refresh**
reads it again.

Routes: `GET /ferraris`, `GET /fer_cfg[?reload=1]`, `GET /fer_snap?mode=N`, `POST /fer_test j=<json>`,
`GET /fer_st`, `GET /fer_crops.bmp`, `POST /fer_save j=<json>`, `POST /fer_acc j={"row":0,"value":"059506"}`,
`POST /fer_reset j={"row":0}` (`-1` = all rows). With light mode `read`, `/fer_snap`
first answers `202 {"wait":ms}` (light on, exposure settling); the page asks again after that time.

## Light

The app switches the Tasmota light (on the test board: the WS2812 strip, `Power1`) with
`light.set({"power":...})`. Setting `light` (page: *Advanced*, *Light*):

| value | behaviour |
|---|---|
| `read` (default) | off when idle; on only for a picture. At start the app switches it off |
| `on` | always on (switched on at start), as before this setting existed |
| `none` | the app does not touch the light (for boards without a controllable light) |

Every picture goes through the same steps, so the page's picture, the snapshot for the LLM
auto-configuration, test reads and automatic reads are lit the same way:

1. light on (if it is not on already for another picture);
2. wait `light_ms` (default 2500 ms) in a timer, so the camera's auto exposure and white balance settle;
3. throw away the frame buffered from before (the camera keeps one frame), take the picture;
4. light off when no other picture needs it any more (a snapshot from the page during an automatic
   read does not switch it off under the read). Classification runs with the light off. Page
   pictures keep it on 1 s longer, so a second picture asked for at the same time is taken in the
   same lit period; a page that does not come back for its picture releases it 5 s after the wait.

The light also goes off on every error, and in any case 20 s after the settle time.

Settle time measured on the test board (640x480, the strip at `Dimmer 53`, light off for 8 s before):
crop brightness reached the level of a permanently lit picture only after about 2 s
(captured at 0 ms: all white, every digit `N`; 300 ms: two digits `N`; 700 ms: one digit at 88 %;
1200 ms: still 16 % brighter; 2000 and 3000 ms: same as permanently lit). Other cameras or lights may
need a different value.

**Flash wear (setup step):** with `SetOption0 1` (Tasmota default: save the power state) Tasmota copies
the power state into its settings at the next save tick (every `SaveData` seconds, default 1 s) and
writes the settings to flash whenever they changed. The light is on for about 2.5 s per picture, so
every reading costs 2 settings writes (measured: `SaveCount` in `Status 1` +2 per test read, +0 while
idle); with a read every minute that is about 2,900 writes a day. Every Tasmota path that switches the
light (`Power`, `light.set`, `Dimmer`, `Color`) changes the saved settings, so the app cannot avoid it.
Run `SetOption0 0` once: the power state is then not saved, nothing is written per reading, and with
`PowerOnState 3` the light also starts off after a power cut. The app sends a power command only when
the state really changes, and logs a hint at start while `SetOption0` is on.

## Accepted reading (plausibility check)

The digit reader is sometimes wrong: glare, a drum between two digits, a carry over several drums. The
app therefore keeps an **accepted reading** per register (row) and moves it only when the new reads are
plausible. Anything that passes values on (MQTT consumers, a later LoRaWAN uplink) should use the
accepted values, not `rows`. The check is on by default (`plaus`); off, the app behaves as before.

### How a read is judged

Only the raw digits count. The `rows` output, which fills an uncertain digit with its last good value,
is never used for it: during a carry that substitution can produce a value that never existed (e.g.
`069999` between `059999` and `060000`). For each register, every automatic or `FerrarisRead` read
(not test reads) gives one of:

| result | when |
|---|---|
| **held** | the read failed; the device clock is not set; a digit other than the last one is uncertain (or any digit while there is no accepted value yet); the last drum is uncertain and the digits before it equal those of the accepted value ("last drum turning"); one step below the accepted value (the last drum moving back and forth) |
| **rejected** | lower than the accepted value (direction "up"); or further from it than the maximum power allows (below) |
| **pending** | a candidate: it waits for confirmation |
| **ok** | the read equals the accepted value (confirmed at once), or a value was accepted with this read |

- **Last drum uncertain, digits before it advanced**: the read counts as the lower bound `prefix x 10`
  (e.g. accepted `059509`, read `05951?` -> candidate `059510`).
- **Maximum change**: `|new - accepted| <= ceil(rate x hours) + 1` counts, with
  `rate = max_kw x 1000 / unit_wh` counts per hour and the time since the accepted value was last
  confirmed. Default 30 kW and 0.1 kWh per step: 300 counts per hour, 6 per minute.
- **Confirmation**: a value is accepted after `confirm` (3) candidate reads in a row that agree with
  each other (each not lower than the one before and within the rate bound of it). The **oldest** of
  them is accepted, so every accepted value is backed by the reads after it; on a running meter the
  accepted value lags 2 reads behind. A read equal to the accepted value confirms it at once.
- `confirm_new` (5) reads are needed for the first value (no stored state), after the digit boxes were
  changed, and when the accepted value was not confirmed for more than 24 h.
- Reads that hold or are rejected do not break a run of candidates.

### Recovery from a wrong accepted value

- **By hand**: *Accept current reading* in the page, `FerrarisAccept<n> <digits>`, or `POST /fer_acc`.
  Read the meter and enter what it shows; the value replaces the accepted one at once.
- **Automatically** (`rebase`, on by default): if for at least `rebase_h` (12) hours **and** at least
  `rebase_n` (30) reads the full, confident reads are rejected but agree with each other, the latest of
  them becomes the accepted value, flagged `corrected`. This undoes a wrong first value or a wrong manual
  entry, too high or too low. A plausible read in between starts the count again. The count is kept in
  RAM only (a restart starts it again).
- **Reset**: `FerrarisReset<n>` or the page: the register starts again like a first value (5 reads).

### Settings (`ferraris.json`)

| key | default | meaning |
|---|---|---|
| `plaus` | `true` | the check on or off |
| `unit_wh` | `100` | Wh per step of the last drum (1000 = 1 kWh, 100 = 0.1 kWh, 10, 1, or any value 0.001-100000) |
| `max_kw` | `[30, ...]` | maximum power per register in kW (0.01-10000) |
| `dir` | `["up", ...]` | per register: `up` (only counts up) or `both` (may also decrease) |
| `confirm` | `3` | reads to confirm a new value (1-50) |
| `confirm_new` | `5` | reads for the first value, after a box change, after more than 24 h (1-50, not below `confirm`) |
| `rebase` | `true` | automatic correction on/off |
| `rebase_h`, `rebase_n` | `12`, `30` | automatic correction after this many hours and reads (1-8760 h, 2-10000 reads) |

A missing key takes its default, and a short list is filled up with the default, so older configs keep
working. The page, `/fer_save` and `FerrarisSet` refuse invalid values with a message. Changing the
number of rows or of digits in a row resets the accepted values; moving the boxes makes the next
acceptance need `confirm_new` reads.

### Stored state and flash writes

The accepted value and its times are kept in `/ferraris_state.json` (about 200 bytes, not in
`ferraris.json`). It is written when an accepted value changes, but at most once per 15 minutes (a
pending change is written by a timer); at once for the first value, a manual entry, an automatic
correction, a reset and a box change; and before a restart (`Restart 1`, Tasmota's restart path). An
unchanged value that keeps being confirmed is written again only when the stored confirmation time is
6 h old. Nothing is written per read. After a power cut the last 15 minutes of changes can be lost; the
next reads catch up. The file is created with the first accepted value and removed when no value is left.

### Output

`accepted` in the MQTT result and in `FerrarisLast`, `FerrarisState`, `acc` in `/fer_st`, one entry per row:

```json
{"name":"I","value":59506,"kwh":"5950.6","time":1765990000,"since":1765989000,"age":40,"how":"normal",
 "state":"pending","k":1,"n":3,"reason":null,"raw":"059507","cand":59507,"corrected":false,
 "rejects":2,"contrary":0}
```

`value` is the accepted count (the digits as a number), `kwh` = `value x unit_wh / 1000` as text with the
decimals of the unit (text, because the device's single-precision floats would print `2003.599976`); `time` is when it
was last confirmed and `since` when it got this value (UTC seconds), `age` = now - `time`; `how` =
`bootstrap`, `normal`, `floor`, `manual` or `rebase`; `state` = `ok`, `pending` (`k` of `n`), `held`,
`rejected` or `none` (no read yet), `reason` = `read_error`, `no_time`, `uncertain`, `last_drum_moving`,
`jitter`, `decrease`, `rate` (or `first`, `manual`, `rebase`); `raw` = the last read (`?` = uncertain digit),
`cand` = the value it was judged as; `rejects` = rejected reads since start, `contrary` = the current run
toward an automatic correction; `fresh: true` while a box change waits for `confirm_new` reads.

For other Berry code (for example a LoRaWAN uplink, which must only ever send accepted values):

```berry
ferraris.accepted()     # [{"name":"I","value":59506,"kwh":"5950.6","time":..,"since":..,"corrected":false}, ...]
                        # value nil = nothing accepted yet; nil = check off
ferraris.plaus.add_listener(def (row, reg) print(row, reg["a"], reg["t"]) end)   # on every change of an accepted value
ferraris.plaus.seq      # increments on every change (poll this instead of a listener)
```

### Host tests

`ferraris_plaus.be` makes no Tasmota calls (time and settings are passed in), so it is tested on a
computer with a native Berry interpreter built from Tasmota's `lib/libesp32/berry`:

```sh
make -C <Tasmota>/lib/libesp32/berry          # needs berry_mapping, berry_int64, berry_custom, re1.5 next to it
BERRY=<Tasmota>/lib/libesp32/berry/berry apps/ferraris/test/run_berry_test.sh
```

`test/berry/test_plaus.be` covers the decision rules (17 worked sequences, settings, persistence
throttling, manual accept, reset), `test/berry/test_glue.be` the app around it (`ferraris.be`,
`ferraris_ui.be`) with mocks of `tasmota`, `webserver`, `cam`, `TFL`, `light` and `path`.

Test hook (off by default, for testing on a device only): after `Br ferraris.test_hook=true`,
`FerrarisInject {"raw":["059506","02003?"]}` feeds a made-up read into the check as if it came from the
camera (not published, the last reading is not changed). It is off again after a restart.

## LoRaWAN uplink

Optional, off by default. The reader sends its **accepted** readings (never single reads) as LoRaWAN
uplinks on FPort 20, for example to a [Tasmota LoRaWAN bridge](#on-a-tasmota-lorawan-bridge). It needs the
plausibility check: with the check off there are no accepted values, LoRaWAN sends nothing, and the page
says so.

The radio, the keys, the session, joins and the duty cycle belong to the **LoRaWAN app** `lorawan.tapp`
(tasmota-extras `apps/lorawan`, see its README for the firmware and radio prerequisites, the key form and the
API). This app only decides *when* to send and *what*, and hands the frame to `global.lorawan.send()`. It
looks the LoRaWAN app up each time (Tasmota loads the `.tapp` files in directory order, so it may load after
this app), needs its API 1, and says "LoRaWAN app not installed" or "too old" on the page and in `FerrarisLw`
otherwise; reads and the plausibility check are not affected by any of that.

### Turning it on

1. Install `lorawan.tapp` next to `ferraris.tapp` and `Restart 1`.
2. On the **LoRaWAN node** page (main menu): enter the keys, **Switch on**. Details: the LoRaWAN app's README.
3. Here: Settings, *Advanced*, **Send the accepted reading by LoRaWAN**, then **Save**. About 20 s later the
   reader sends; if the LoRaWAN app has no session yet, that first send makes it join and the start uplink
   follows the join. The card **LoRaWAN** shows the status and links to the LoRaWAN node page.

Turning it off here stops this app's uplinks; the LoRaWAN app's own switch stops every transmission.

**Upgrade from 1.6.0** (which carried the node itself): upload `lorawan.tapp` and this `ferraris.tapp`, `Restart 1`,
then once **Switch on** on the LoRaWAN node page (or `LwEnable 1`). The key file and the session in
`/lorawan_state.json` are reused (no join, the frame counter continues); `lw`, `lw_space`, `lw_hb` in
`ferraris.json` keep their meaning.

### When it sends

| uplink | when |
|---|---|
| start | once after the app started or the LoRaWAN app (re)joined, at once |
| event | an accepted value (or its corrected flag) changed, but not sooner than `lw_space` (15) minutes after the previous uplink |
| heartbeat | no uplink for `lw_hb` (60) minutes |

An uplink is decided when no read and no picture is running, about 0.5 s after a read has finished. While a
read or picture runs, this app **holds** the LoRaWAN app (`hold("ferraris")`, released when it ends, timing out
by itself after 60 s), so no frame of any app goes out during a capture. The LoRaWAN app keeps a 10 %
duty-cycle gap after every frame and times the joins (1, 2, 5, 10, 30 minutes, then hourly). A 27-byte uplink
(2 registers) is 226 ms on air at SF9/125 kHz, so the defaults use at most 0.025 % of the time (event every
15 min) and the shortest allowed spacing (1 min) 0.38 %. A refused send ("not joined", "off", ...) is tried
again 30 s later.

Settings (`ferraris.json`, page: Settings, *Advanced*, also `FerrarisSet`):

| key | default | meaning |
|---|---|---|
| `lw` | `false` | LoRaWAN uplink on/off |
| `lw_space` | `15` | minimum minutes between uplinks for a changed value (1-1440) |
| `lw_hb` | `60` | heartbeat: minutes without an uplink before the values are sent again (5-1440, not below `lw_space`) |

### Payload (FPort 20)

`2 + 6 x n` bytes, big endian, n = number of registers (rows):

| byte | content |
|---|---|
| 0 | `version << 4 \| n` (version 1, n 1-15) |
| 1 | bits 0-2 `e`: Wh per count = 10^e (0-6; 7 = the unit is not a power of ten, counts only); bit 3 event (an accepted value changed since the last uplink); bit 4 start (first uplink since the app started or the node joined) |
| per register | 3 bytes accepted count (the digits as a number), 2 bytes minutes since the value was last confirmed (saturates at 65534; 65535 = unknown or no value), 1 status byte: bit 0 accepted value present, bit 1 corrected (automatic re-base), bit 2 new (differs from the last uplink; in a start uplink every present value), bit 3 count above 16777215 (sent modulo 2^24) |

Worked example, `unit_wh` 100 (0.1 kWh per count, e = 2), register I without an accepted value, register II
accepted `020036` and last confirmed 7.5 minutes ago, heartbeat:

```
12 02  000000 FFFF 00  004E44 0007 01
 |  |  \--- I: none --/  \--- II -----/
 |  e = 2, no event/start flag
 version 1, 2 registers
```

Register II: count 0x004E44 = 20036, x 10^2 Wh = 2003.6 kWh, age 7 min, status accepted. 14 bytes payload,
27 bytes on air.

### On a Tasmota LoRaWAN bridge

The bridge must run on the same channel (EU433: `LoRaConfig {"Region":3,"Frequency":433.175,"Bandwidth":125,"SpreadingFactor":9,...}`)
with `LoRaWanBridge 1`. For node slot `<n>`:

1. Upload `bridge/LwDecoFerraris.be` and Tasmota's `LwDecode.be` (`tasmota/berry/lorawan/decoders/`) to the
   bridge's file system; `autoexec.be` contains `load("LwDecode.be")`.
2. `LoRaWanAppKey<n> <AppKey>`, `LoRaWanName<n> ferraris`, `LoRaWanDecoder<n> LwDecoFerraris.be`.
   The bridge answers `LoRaWanAppKey<n>` with the key and logs that answer at level 2. Tasmota's log buffer
   keeps a line when *any* log setting is that high (`WebLog`, `MqttLog`, `SysLog`, `FileLog`, and the stored
   `SerialLog` level even while serial logging is inactive), so `WebLog 1` alone does not keep it out: send it
   over HTTP only, then push it out of the buffer (e.g. a few dozen `Status 1`) and check the web log.
   The bridge identifies the node by the AppKey (Join Request MIC); DevEUI/JoinEUI need no setting there.
3. Each uplink appears as `{"LwDecoded":{"ferraris":{"Device":"Ferraris reader","Version":1,"Event":false,
   "Start":false,"WhPerCount":100,"Registers":[{"Register":1,"Accepted":false,"New":false},
   {"Register":2,"Accepted":true,"Count":20036,"Wh":2003600,"kWh":"2003.6","AgeMin":7,"Corrected":false,"New":false}],
   "Node":<n>,"RSSI":-50}}}` (MQTT `tele/<topic>/SENSOR`, and in the bridge's log), and the bridge's main page
   shows the last values. `kWh` is text with the decimals of the unit (exact), `Wh` an integer.
   The decoder turns off the bridge's duplicate-payload filter (`hashCheck`) so that a heartbeat with the same
   bytes as the previous uplink is not dropped.

For other network servers: the format above; the TTN decoder would be a few lines of JavaScript (not included).

### The LoRaWAN app

Up to 1.6.0 this app carried the node (`lorawan_node.be`) itself. It now lives in `lorawan.tapp` with the
radio settings, the band/power refusal, the key form, the session file and the `Lw*` commands; see that app's
README. The key and state files are the same, so a session made by 1.6.0 is reused.

### Host tests

`test/berry/test_lw.be`: golden payload bytes (n = 1 and 2, start/event flags, nothing accepted, age and count
saturation, units), the bridge decoder on the same bytes, the policy (spacing, heartbeat, deferral while a read
runs and for 0.5 s after it, while a frame waits in the LoRaWAN app, 3 h simulations). `test/berry/test_glue.be`
(end): without the LoRaWAN app (status "not installed", nothing sent, reads unaffected), with an object without
`api` ("too old"), and with the real LoRaWAN app (`apps/lorawan`, radio and AES mocked; set `LORAWAN_APP=<dir>`
if it is not next to this app): loaded after this app and before it, join on the first send, start uplink bytes,
event/heartbeat timing, the hold during a read (another consumer's frame waits), refusal outside the band, the
session kept across restarts in both load orders, the LoRaWAN app switched off, and a search of every route,
command, page, config and log line for the AppKey.

## Auto-configuration with an LLM

Drawing the boxes by hand is the slow part of setting up a new meter or a moved camera. The
section **Find the digits automatically** of the page does it with a vision model:

1. Choose the provider, check the model name, and enter an API key for that provider.
2. Optionally enter the digits per row (top to bottom, decimal places included, e.g. `6,6`). If the
   field is empty the model counts the drums itself.
3. **Start autoconfig**. The page takes a fresh picture at the selected frame size, sends it with the
   instructions to the provider, checks the answer, and draws the proposed boxes dashed on the picture,
   each with the digit the model read there.
4. Compare the boxes with the picture, then **Apply**. The page puts the boxes in the editor and
   checks them on the device before anything is saved, see [the check](#the-check-after-apply).
   If the device reads the digits the model read, the boxes are saved to `/ferraris.json` (the same
   request as **Save**, so other unsaved settings on the page are saved too). **Discard** drops a
   proposal without changing anything.
5. **Undo** brings back the configuration that was active before Apply.

Nothing is changed on the device before the check has passed (or you press **Save anyway**). An
answer that fails a check is shown with the reason and cannot be applied.

### The check after Apply

The model returns a digit for every box, and the device has its own digit classifier. Apply runs a
normal test read (`/fer_test`, about 1 s per digit, nothing is saved for it) with the proposed boxes
and compares the two readings digit by digit. The model's reading is the reference.

| result | rule |
|---|---|
| same (green, `=`) | the device read the same digit with a confidence at or above the threshold |
| uncertain (orange, `~`) | the same digit, but below the threshold; or, **on a drum that can be turning**, a digit one step up or down from the model's, or a result below the threshold / "not a digit" |
| different (red, `≠`) | everything else |
| not compared (grey, `–`) | the model gave `?` for this drum |

A drum can be turning if it is the last one of its row, or if every drum to its right shows 9, 0 or
`?` in the model's reading (a carry). This covers the meter moving on between the picture and the
test read, and a drum that sits between two digits.

- No digit differs: the boxes are **saved**. Uncertain digits are listed; look at them in a later
  test read.
- At least one digit differs: **nothing is saved**. The proposed boxes stay in the editor as unsaved
  changes with the result per digit. **Undo** drops them, **Verify again** repeats the read,
  **Save anyway** saves them as they are; you can also correct the boxes and use **Test read** and **Save**.
- The same happens if the model gave no readable digit, or if the test read did not finish. The page
  waits at most 90 s for it (also while the device is busy with another read) and then says so.

The check costs no second request to the provider and does not change the proposal.

### Privacy and the API key

- **The picture of your meter is sent to the provider you choose.** It can show the meter number, the
  readings and whatever else the camera sees. Check the provider's data retention terms first.
- The request goes from **your browser** straight to the provider. The device is not involved: it
  needs no internet access, and the API key is never sent to it or stored on it.
- The key is kept in the page's memory only. With **Remember the key in this browser** (off by default) it is
  stored in this browser's local storage for the device's address; unticking the box removes it.
  The device page is plain HTTP, so use that option only on a network and computer you trust.
- A key typed into a web page can be read by that page. Use a key with a low spend limit, or delete it
  after the setup.

### Providers

| provider | default model | endpoint |
|---|---|---|
| Anthropic (Claude) | `claude-opus-5-5` | `POST https://api.anthropic.com/v1/messages` |

The request asks for JSON output with a schema (`output_config.format`) and carries the header
`anthropic-dangerous-direct-browser-access: true`, which the API requires for a request made from a
browser. Organizations with zero data retention or HIPAA settings cannot make browser requests at
all; the API then answers 401 with a message that starts with `CORS requests are not allowed`, and
the page shows that message.

Other providers are added in one place, the `PROV` table in `ferraris_ui.html`: `url`, default
`model`, `headers(key)`, `build(model, prompt, jpegBase64, schema)` for the request body,
`errmsg(json)` and `parse(json)` (returns the answer text and the token usage, and throws when the
model refused or the answer was cut off). The provider must accept requests from a browser (CORS).

### What the model is asked for

The instructions are in the `<script type="text/plain" id=flPrompt>` block of `ferraris_ui.html`.
The model gets the picture and its exact pixel size and returns:

```json
{"found": true,
 "registers": [{"name": "I", "digits": [{"x": 222, "y": 192, "w": 17, "h": 27, "value": "0"}, ...]}, ...],
 "confidence": "high",
 "problems": []}
```

- `registers` are the counter rows from top to bottom, `digits` the drums from left to right;
- each digit is a **tight box around the glyph** in pixels of the picture;
- `value` is what the model read (`?` for a turning or unreadable drum); it is shown in the preview and
  compared with the device's test read after Apply;
- `problems` lists the model's doubts and is shown as notes;
- `found: false` means it saw no counter.

The page turns the glyph boxes into crop windows: per row one window size, 1.4 x the median glyph
height and 20:32 wide, centred on each glyph.

Checks before Apply is offered:
- the answer has the expected fields;
- 1-4 registers, 1-12 digits each, at most 24 in total;
- every box lies inside the picture and has a plausible size;
- the digits of a row are on one line and do not overlap;
- registers do not overlap;
- the digit count matches "Digits per row" if that was given.

Shown as warnings only: uneven spacing, a glyph height that differs from its row, a window that had
to be moved inside the picture, wrong listing order (it is sorted), low confidence.

Errors are reported as they are, with the provider's message: rejected key (401), unknown model (404),
rate or spend limit (429), provider overloaded (5xx), no connection or a blocked request, a declined
request, a truncated or malformed answer.

## Config format (`ferraris.json`)

```json
{"mode":10, "frames":1, "bgr":false, "thr":0.6, "auto":0,
 "rows":[6,6], "names":["I","II"],
 "rois":[[155,172,24,38], ...],
 "model":"dig-class11_2000_s2_q.tflite"}
```

| key | meaning |
|---|---|
| `mode` | esp32-camera frame size: 6 = 320x240, 8 = 400x296, 10 = 640x480, 11 = 800x600. ROIs are in pixels of this frame |
| `rois` | `[x,y,w,h]` per digit, top-left corner and size. Keep `w:h` near 20:32 with a little margin around the glyph; the window is resized to 20x32 (nearest neighbour) |
| `rows` | number of ROIs per counter row, in ROI order; must add up to the number of ROIs |
| `names` | display names of the rows |
| `thr` | confidence threshold 0..1 (default 0.6) |
| `frames` | frames to average per read (1-5) |
| `bgr` | swap the channel order fed to the model (the `img` decoder delivers R,G,B) |
| `auto` | periodic read interval in s, first read 60 s after boot (0 = off) |
| `light` | `read` (default), `on` or `none`, see [Light](#light) |
| `light_ms` | wait after the light goes on before the picture, ms (0-10000, default 2500) |
| `model` | optional model file name |
| `plaus`, `unit_wh`, `max_kw`, `dir`, `confirm`, `confirm_new`, `rebase`, `rebase_h`, `rebase_n` | the [plausibility check](#settings-ferrarisjson) |
| `lw`, `lw_space`, `lw_hb` | the [LoRaWAN uplink](#lorawan-uplink): on/off (default off), minimum spacing and heartbeat in minutes |

Any key that is missing takes its built-in default.

## Model

`dig-class11_2000_s2_q.tflite` (97,192 bytes, sha256
`ea20b97730ed9c3c99e807e3efac995edd3735b7ff3bd4508a2187ee12797ab4`) is byte-identical to the file
in [jomjol/neural-network-digital-counter-readout](https://github.com/jomjol/neural-network-digital-counter-readout)
(the digit model of the AI-on-the-edge-device project):

    https://raw.githubusercontent.com/jomjol/neural-network-digital-counter-readout/master/dig-class11_2000_s2_q.tflite

That repository has **no licence file**, so the model is **not** included in this repo or in the
`.tapp`. Download it yourself and upload it to the device. The app looks for it on the FS root first,
then inside the archive, so a private build can bundle it by placing it in this folder before running
`pack.sh`.

Model facts:
- input `[1,32,20,3]` float32 (NHWC): raw 0-255 RGB values, because the first layer is a BatchNorm;
- output `[1,11]` float32 softmax (classes 0-9 and 10 = not a digit);
- int8 weights (dynamic-range quantized).

The app uses a TFL arena of 200000 bytes. Do not shrink it: with 64000 the first inference crashed.

## Required firmware fix: ESP-NN softmax (first-inference crash)

Without this fix the device crashes intermittently at the **first** inference after boot, with
Exception 28 / LoadProhibited in `MicroContext::GetScratchBuffer` <- esp_nn `softmax.cc` <-
`TFL_task_loop`.

Cause: in `lib/libesp32_ml/tf_lite_esp32/.../kernels/esp_nn/softmax.cc`, Prepare never sets
`buffer_idx` when the scratch size is 0 (the ANSI ESP-NN build always has 0). Eval then calls
`GetScratchBuffer()` with whatever was left in the uninitialised PSRAM arena.

Fix: fork `ameeuw/Tasmota` branch `vision-cam`, commit `53989ec`; upstream PR branch
`fix/tflite-esp-nn-softmax-init`. Build with that commit, or with a Tasmota release that contains it.
The tested image (`vision-cam` @ `95098d0`, 15.5.0.2) completed 18 reads in a row without a crash.

`ferraris.be` also takes some defensive measures:
- the model is loaded once, 8 s after boot, before the camera is used (`TFL_BOOT_MS`);
- the first `TFL.input` waits at least 2 s after `TFL.load` (`TFL_SETTLE_MS`);
- `TFL.begin` is never called twice in one Berry VM;
- the result reports the TFL task's stack high-water mark as `tfl_stack`.

## Packing

```sh
cd apps && ./pack.sh ferraris      # -> apps/dist/ferraris.tapp
```

`pack.sh` writes a stored (uncompressed) ZIP with flat entry names, no extra fields, and reproducible
timestamps. That is what Tasmota's read-only ZIP file system requires. `README.md` and `tools/` are
left out of the archive.
