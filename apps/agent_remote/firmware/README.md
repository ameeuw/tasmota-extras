# Firmware for the agent remote display

The `agent_remote` app needs a Tasmota build with LVGL, a touch driver and Berry. For the ESP32-S3 there is
no stock Tasmota image with LVGL and a 16 MB / OPI-PSRAM layout, so this folder holds a small custom
PlatformIO environment for it. Nothing here is packed into the `.tapp` (`apps/pack.sh` packs only the
top level of the app folder).

| file | |
|---|---|
| `platformio_tasmota_cenv.ini` | the environment `tasmota32s3-qio_opi-lvgl` (copied verbatim from the tested build) |
| `esp32_partition_app2880k_fs12608k.csv` | its partition table: safeboot, one 2880 KB app slot, 12.3 MB file system |

Tested with Tasmota `development` at commit `5ef8a41ea9d4a02466615f2afb216be266ae38f5` (version 16.1.0.1),
platform `tasmota/platform-espressif32` 2026.12.50 (Arduino core 3.3.12, ESP-IDF 5.5.5), the version the
Tasmota tree pulled in at that commit.

## Supported display

ESP32-S3-4848S040 ("Guition" 4", 480x480): ST7701 RGB panel, GT911 capacitive touch, ESP32-S3 with 16 MB
QIO flash and 8 MB OPI PSRAM, backlight on GPIO38.

## Why a custom environment

The official LVGL feature set (`FIRMWARE_LVGL`, the "lvgl-haspmota" images) is built for ESP32 boards
without OPI PSRAM and with 4 MB flash layouts. The S3-4848S040 needs the `esp32s3-qio_opi` board definition
(OPI PSRAM; the app's screens, inbox and fonts live in PSRAM) and a 16 MB layout. The environment is exactly
the official `FIRMWARE_LVGL` feature set (LVGL, HASPmota, universal display and touch drivers, Berry with
webserver and webclient) on that board, with a partition table that matches the factory layout of these
boards (safeboot at 0x10000, app at 0xE0000, file system at 0x3B0000), so an existing Tasmota installation
keeps its file system when it is updated over the air. No extra features are enabled; `OTA_URL` is empty.

## Build

```
git clone https://github.com/arendst/Tasmota.git
cd Tasmota
git checkout 5ef8a41ea9d4a02466615f2afb216be266ae38f5      # tested; newer development commits probably work
cp <this repo>/apps/agent_remote/firmware/platformio_tasmota_cenv.ini .
cp <this repo>/apps/agent_remote/firmware/esp32_partition_app2880k_fs12608k.csv partitions/
pio run -e tasmota32s3-qio_opi-lvgl
```

`platformio_tasmota_cenv.ini` is git-ignored in the Tasmota tree, so it does not get in the way of updates.
Results in `build_output/firmware/`:

- `tasmota32s3-qio_opi-lvgl.bin`: the app image, for OTA updates (about 2.6 MB of the 2.8 MB slot);
- `tasmota32s3-qio_opi-lvgl.factory.bin`: bootloader + partition table + safeboot + app, for a first
  flash over USB (the build downloads the official `tasmota32s3-safeboot.bin` and embeds it).

## Install the firmware

### A. Update a display that already runs Tasmota with the safeboot layout (tested)

For a display that already runs an ESP32 Tasmota with a safeboot partition at 0x10000 and the app at 0xE0000
(the layout of the CSV above; Tools > Manage File System shows the file system size, the boot log the
partitions). Back up first: Configuration > Backup Configuration, and download the
files from Tools > Manage File System (they include `display.ini`).

1. Rename the image to `tasmota32s3-lvgl.bin` (see step 4 for why) and serve its folder on the LAN, e.g.
   `python3 -m http.server 8000`.
2. Tasmota console: `OtaUrl http://<computer>:8000/tasmota32s3-lvgl.bin`, then `Upgrade 1`. The display
   restarts into safeboot, which downloads the image into the app slot and restarts (about 70 s).
   Or, without a web server: Firmware Upgrade > "Upgrade by file upload" (the device first restarts into
   safeboot, whose page then takes the file).
3. Check: `Status 2` shows 16.1.0.1(lvgl-haspmota); display and touch work; Manage File System still lists
   your files. Settings are kept and migrated; going back to an older major version is not supported.
4. Optional, refresh the safeboot partition: put the official `tasmota32s3-safeboot.bin` (from
   ota.tasmota.com, same release) next to the image and run `Upgrade 2`. Tasmota replaces the part of the
   OtaUrl file name after the last `-` with `-safeboot.bin`, which is why the image is renamed in step 1.
   **Observed:** after `Upgrade 2` the display stays in safeboot (the web UI answers, "Command Unknown" for
   most commands, the screen stays dark): the update marks the partition it has just written as the boot
   partition. Open the safeboot web page and press **Restart**: that switches back to the app slot, which
   `Upgrade 2` does not touch. Clear `OtaUrl` afterwards if you like.

### B. First flash over USB (not tested with this exact image)

This erases the settings (NVS) but not the file system when the old layout was the same.

```
esptool.py --chip esp32s3 -p <port> -b 460800 write_flash 0x0 tasmota32s3-qio_opi-lvgl.factory.bin
```

Download mode: hold BOOT, tap RST. Then join the "tasmota-..." Wi-Fi access point and set up Wi-Fi.
To replace only the app (settings kept): `write_flash 0xE0000 tasmota32s3-qio_opi-lvgl.bin`.

## Configure the display

- Apply the upstream autoconf **S3-4848S040** (Configuration > Auto-configuration, from Tasmota's autoconf
  repository, `esp32s3/S3-4848S040.autoconf`): it brings the template, `display.ini` (ST7701 init, `:UTI
  GT911` touch) and `init.bat`. The board used here ran exactly that `display.ini`. This repository also has
  `autoconfs/ESP32S3-4848S040/` with the same display settings plus files for other apps.
- `DisplayDimmer`: the app dims the backlight itself after `dim_s` seconds (default 60) without touch and
  sets `DisplayDimmer <bright>` when something must be seen; no rule needed.
- `SetOption128` (allow the HTTP API without a Referer check): leave it off. The app's `/ar` endpoint does not
  use `/cm`; the installer reads `Status 2` through `/cm` with a matching Referer header. A `WebPassword` is
  recommended for the Tasmota web UI; the app's own requests are protected by its token.
- HASPmota does not need to run; the app draws on `lv.scr_act()`.

Then upload the app (`agent_remote.tapp`) and run the installer: see [../README.md](../README.md#install).

## Porting the app to another display

What the app expects from a build:

- LVGL (Tasmota's `lv` Berry module, fonts `montserrat` 20/28 and `robotocondensed`/`unscii` 16), a
  universal display driver and touch input (the app uses LVGL click events only, no gestures);
- Berry with `webserver` (route `/ar` on Tasmota's web server) and `webclient` (callbacks to the bridge);
- PSRAM: all screens are built once at start (about 100 KB) and an inbox of 10 cards of up to 4 KB;
- the layout assumes 480x480 pixels (fixed positions in `agent_remote_ui.be`); another resolution needs
  the coordinates in `build_*` and `place()` adapted;
- `DisplayDimmer` for the backlight (any Tasmota display with a dimmable backlight).

Without a display the app still runs (HTTP, commands), but cannot pair: set the token with `ArToken`.

## Tested

| | |
|---|---|
| tested on hardware | one ESP32-S3-4848S040; OTA update (path A, `Upgrade 1`) from Tasmota 14.0.0.1 with the safeboot layout to this build; the app running on it; `Upgrade 2` behaviour as described |
| not tested | factory flash of this exact image (path B); other board revisions or other displays; other Tasmota commits |
