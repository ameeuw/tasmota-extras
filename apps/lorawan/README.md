# LoRaWAN node (`lorawan.tapp`)

One LoRaWAN 1.0.x end device (OTAA, class A, unconfirmed uplinks) on Tasmota's raw LoRa driver, shared by
the other apps on the same Tasmota. The app owns the radio, the keys, the session and frame counter, joins
with back-off, queues the uplinks of its consumers, keeps the duty cycle, and refuses to transmit outside
its region's band and power: **EU433** (default: 433.05-434.79 MHz, 10 dBm, 10 %, one channel, for a Tasmota
LoRaWAN bridge) or **EU868** (867.0-868.6 MHz, 14 dBm, 1 %, for The Things Network; see [Regions](#regions)). Other apps (for example the Ferraris reader, FPort 20) send through
`global.lorawan` ([API](#api)).

Nothing transmits because the app is installed: it is **off** until you switch it on, and it needs keys.
When on, it sets the radio once per start (one empty frame, see [Radio](#radio)) and joins only when a
consumer wants to send or you press **Join now**. A stored session is reused without a join.

The node comes from `ameeuw/ulp2berry` (`examples/lp_uart_sml/lora/lorawan_node.be` @347b868), by way of
the Ferraris app (`apps/ferraris/lorawan_node.be` on branch `feat/ferraris-lorawan`); see the header of
`lorawan_node.be` for what changed.

## Files

| file | in .tapp | purpose |
|---|---|---|
| `autoexec.be` | yes | entry point: loads `lorawan.be`, then the page |
| `lorawan.be` | yes | the app (`global.lorawan`): on/off, queue, holds, join back-off, events, keys, commands |
| `lorawan_node.be` | yes | the node: crypto (AES-CMAC, MIC, FRMPayload), join, uplink, downlink, radio settings |
| `lorawan_ui.be`, `lorawan_ui.html` | yes | web page `/lorawan` and its routes |
| `manifest.json` | yes | name/version for Tasmota's Extension Manager |
| `test/` | no | host tests (native Berry), see [Host tests](#host-tests) |

Files on the device (FS root, never in a repository):

| file | content | written |
|---|---|---|
| `/lorawan_keys.json` | `{"DevEUI":"<16 hex>","JoinEUI":"<16 hex>","AppKey":"<32 hex>"}` (EUIs MSB first) | by the key form (`POST /lw_keys`) |
| `/lorawan_state.json` | DevNonce, session (DevAddr, session keys, JoinNonce, NetID), FCntUp, FCntDown, radio overrides, `"on"` | before every Join Request, after a join, after every uplink and accepted downlink, on/off, `LwRadio` |

Both formats are the ones of the Ferraris app 1.6.0 and of the ulp2berry example (the state file only gained
the keys `"on"` and `"fcnt_down"`), so a session made by either is reused.

## Firmware and radio prerequisites

- A build with the LoRa driver (`USE_SPI_LORA` and a radio driver, e.g. `USE_LORA_SX127X`) and the LoRa pins set.
- **`LoRaOption6`** (receive with inverted IQ; fork branch `feat/lora-rx-invert-iq`). The node stays in continuous
  receive with inverted IQ, so it needs no receive-window timing: the Join Accept and downlinks arrive as
  `LoRaReceived` events (raw hex, `LoRaSend4`).
- **Berry `crypto.AES_CBC`** (`USE_BERRY_CRYPTO_AES_CBC`). Check with `LwSelfTest` (AES-CMAC RFC 4493 and
  LoRaWAN MIC/encryption vectors, `"ok":true`).

### Radio

EU433 (default): the node sets 433.175 MHz, SF9, 125 kHz, CR 4/5, sync word 0x34, preamble 8, **2 dBm** (`LoRaConfig`),
`LoRaOption6 1` and `LoRaSend4`. `LwRadio` changes these within 433.05-434.79 MHz and 10 dBm (saved in the state
file); everything else is refused. Before every frame the app also reads `LoRaConfig` back and refuses to send when
the driver is outside the band or above 10 dBm (for example after a `LoRaConfig` typed by hand).

- **One empty frame per start:** `LoRaConfig` with arguments makes the driver send one empty frame (about 100 ms
  at SF9) to restart its receiver. The app does that once each time it starts (boot while on, switching on) and on
  `LwRadio` with a change.
- **Third decimal:** Tasmota keeps the frequency with one decimal only (433.175 is shown and stored as 433.2). That is
  why the app sends `LoRaConfig` again at every start instead of trusting the stored value, and why its own
  check of the driver allows 433.1-434.7 as displayed.
- **Duty cycle:** after every frame the node waits 9 x its airtime (10 % duty cycle, the EU 433 MHz SRD limit).
  `status()` reports the airtime of the last hour. A 27-byte uplink is 226 ms at SF9/125 kHz.

## Regions

`LwRegion EU868` switches to EU868 (`LwRegion EU433` back); the session and the radio overrides are forgotten,
the DevNonce is kept. EU868 as used by The Things Network (frequency plan "Europe 863-870 MHz (SF9 for RX2)"),
LoRaWAN 1.0.3 (register the device as MAC 1.0.3, PHY 1.0.3 rev A; the DevNonce is a counter, so 1.0.4 works as well):

| | EU433 | EU868 |
|---|---|---|
| default radio | 433.175 MHz, SF9, 2 dBm, sync word 0x34 | 868.1 MHz, **SF12** (DR0), 14 dBm, sync word 0x34 |
| allowed to transmit | 433.05-434.79 MHz, 10 dBm | 867.0-868.6 MHz (125 kHz channels inside), 14 dBm |
| duty cycle | 10 % | 1 % (or the network's `DutyCycleReq`, if stricter) |
| Join Request back-off | 60, 120, 300, 600, 1800, 3600 s | 180, 300, 600, 1800, 3600 s; stops after 8 unanswered (until `LwJoin`, new keys or a restart) |
| receive windows | continuous receive on the uplink channel (= RX1) | the same; with `LwRetune 1` also RX2 (869.525 MHz; Join Accept at DR0 = SF12, data at the Join Accept's RX2 DR, TTN: SF9) and channel hopping |

**Duty cycle:** every frame counts, the Join Requests (1.5 s at SF12) and the empty frame that `LoRaConfig` sends
on stock firmware (0.66 s at SF12): the next frame waits 99 x the airtime (1 %).

**Join Accept:** DevAddr, session keys, DLSettings (RX1DROffset, RX2 data rate), RxDelay and the CFList (TTN: 867.1-867.9
MHz) are stored with the session.

**MAC commands** (FOpts or FPort 0) are answered in the FOpts of the next uplink (at most 15 bytes; RXParamSetupAns,
RXTimingSetupAns and DlChannelAns repeat until a downlink comes): `LinkADRReq` (channel mask and TX power applied;
the data rate stays the radio's, ADR is off: another data rate is refused), `DutyCycleReq`, `RXParamSetupReq`
(stored, used for RX2), `DevStatusReq` (battery 0 = external power, margin = SNR), `NewChannelReq` (inside 867.0-868.6
MHz), `RXTimingSetupReq`; `DlChannelReq` is refused, `TxParamSetupReq` ignored (not used in EU868), `LinkCheckAns`
and `DeviceTimeAns` are logged. The first unknown command ends the parsing (its length is unknown).

**Receive windows.** Tasmota's driver receives continuously on its configured channel and spreading factor (with
`LoRaOption6 1`: inverted IQ). After an uplink that is the uplink's channel and data rate, which is RX1 (TTN: RX1
offset 0, RxDelay 5 s), so RX1 needs no timing. RX2 (869.525 MHz; TTN sends a Join Accept there at SF12 and data
downlinks at SF9) needs a `LoRaConfig` just before RxDelay + 1 s. On stock firmware every `LoRaConfig` with arguments transmits an empty frame (it restarts the receiver
that way); the app then never retunes: one channel (the radio's frequency), RX1 only. On a firmware whose
`LoRaConfig` does not transmit (see below), `LwRetune 1` lets the app hop over the enabled channels (Join
Requests over 868.1/868.3/868.5) and listen in RX2: `LwRx 1` (RX1 only), `LwRx 2` (RX2 only) or `LwRx 0` (auto: Join
Requests alternate between RX1 and RX2, starting with RX1; data downlinks use the window the Join Accept came in).
The radio can listen in one window only: listening in RX2 gives up RX1 for that frame.

**Firmware for `LwRetune 1`:** `LoRaConfig` must restart reception itself instead of sending a frame (`Config(true)` of
the SX127x/SX126x drivers ends with `receive()`/`startReceive()`, `CmndLoraConfig` no longer calls `LoraSend(data, 0)`).
Not in upstream Tasmota (yet). With `LwRetune 1` on stock firmware each retune would transmit: don't.

## Install

1. Upload `lorawan.tapp` to the FS root (`/lorawan.tapp`) or to `/.extensions/`, then `Restart 1`. The main menu
   has a **LoRaWAN node** button; the app is off.
2. On the network server, register the device: DevEUI, JoinEUI and AppKey (OTAA, LoRaWAN 1.0.x). For a Tasmota
   LoRaWAN bridge: `LoRaWanAppKey<n> <AppKey>` on the bridge, same channel (EU433, 433.175 MHz, SF9, 125 kHz).
3. Page **LoRaWAN node**, *Device keys*, *Enter keys*: the three keys, **Save keys**. They are written to
   `/lorawan_keys.json`; no route, command, page or log line returns them, the page shows "Keys set: yes" and the
   DevEUI. There is deliberately no console command for keys (console commands are logged). **Note:** like every
   file on the device, the key file can still be downloaded with Tasmota's own file manager (Consoles, *Manage File
   system*); set a `WebPassword`.
4. **Switch on** (page) or `LwEnable 1`. The radio is set (one empty frame). The node joins when the first consumer
   sends, or press **Join now**.
5. Install the apps that use it (e.g. `ferraris.tapp`) and switch their LoRaWAN option on.

Load order does not matter: Tasmota runs the `.tapp` files of `/.extensions/` and `/` in directory order, and
consumers look `global.lorawan` up when they send.

### Upgrade from the Ferraris app 1.6.0 (node bundled in `ferraris.tapp`)

1. Upload `lorawan.tapp` and `ferraris.tapp` 1.7.0 or later, `Restart 1`.
2. Once: **Switch on** on the LoRaWAN page, or `LwEnable 1`. The keys file and the session in
   `/lorawan_state.json` are reused: no join, the frame counter continues.

The Ferraris app 1.6.0 kept its on/off in `ferraris.json` (`lw`); that switch stays and now decides whether the
Ferraris reader *sends*; the LoRaWAN app's own switch decides whether *anything* is sent.

## Web page (`/lorawan`)

Status (on/off, joined, DevAddr, frame counter, last uplink, next allowed frame, holds, waiting frames, airtime,
radio settings and whether they are inside the limits, last error), **Switch on/off**, **Join now** (forgets the
session and joins at once), **Forget session** (press twice; nothing is sent until a consumer sends or you join),
and the write-only key form. Light and dark follow the browser.

| route | |
|---|---|
| `GET /lw_st` | `status()` as JSON |
| `POST /lw_keys j=<json>` | `{"deveui","joineui","appkey"}` hex (spaces and colons allowed). **Write-only**: answers `{"st":<status>}` or `{"err"}`. The same keys again keep the session; other keys forget it |
| `POST /lw_do j=<json>` | `{"act":"on"\|"off"\|"join"\|"forget"}` -> `{"st"}` or `{"err","st"}` |

## Commands

| command | effect |
|---|---|
| `LwNode` | status (no keys; session keys only as sha256 prefixes) |
| `LwEnable [0\|1]` | app off/on (saved); without argument the state |
| `LwJoin` | forget the session and join now (needs on + keys) |
| `LwForget` | forget the session, send nothing |
| `LwRadio [{"OutputPower":5}]` | show/set radio overrides (inside the region's band and power), applied when on |
| `LwSelfTest` | AES-CMAC and LoRaWAN MIC/encryption test vectors |
| `LwRegion [EU433\|EU868]` | show/set the region (a change forgets the session and the radio overrides) |
| `LwRetune [0\|1]` | 1: this firmware's `LoRaConfig` does not transmit: channel hopping and RX2 allowed (EU868) |
| `LwRx [0\|1\|2]` | receive window with `LwRetune 1`: 0 auto, 1 RX1 only, 2 RX2 only |

## API

`global.lorawan`, interface version `api` = 1. Look it up when you use it, and check `api`:

```berry
import global
import introspect
def lw()                                    # the app, or nil if it is not installed / too old
  var a = global.contains("lorawan") ? global.lorawan : nil
  if a == nil || introspect.get(a, "api") == nil || a.api < 1 return nil end
  return a
end
var e = lw() != nil ? lw().send(99, bytes("0102")) : "LoRaWAN app not installed"
if e != nil log("my app: " + e) end
```

| member | meaning |
|---|---|
| `api` | interface version (int), now 1. A consumer that needs 1 refuses an object without `api` (the node of Ferraris 1.6.0 had none) |
| `ready()` | `true`: on, keys set, radio inside the limits, joined |
| `status()` | map: `on`, `keys`, `deveui`, `joined`, `joining`, `ready`, `devaddr`, `fcnt` (next), `last_up` `{utc,fport,fcnt,size,airtime_ms}`, `next_tx_ms`, `holds`, `queue` (waiting FPorts), `err`, `radio`, `radio_ok`, `frames`, `airtime_ms`, `airtime_1h_ms`, `rssi`/`snr` of the last received frame. Never keys |
| `send(fport, payload, opts)` | `nil` = queued; else the reason: `"off"`, `"no keys"`, `"radio outside limits"`, `"not joined"` (and a join starts, with back-off), `"busy"` (a join is running), `"bad port"` (1-223), `"payload must be bytes"`, `"too long"` (51/115/222 bytes at SF10-12/SF9/SF7-8). `opts`: `{"now":true}` refuses instead of waiting (`"duty cycle"`, `"held"`, `"busy"` = another port waits); `{"ttl":s}` drops the frame if it could not go out within s seconds |
| `next_tx_ms()` | ms until the duty cycle allows the next frame (0 = now; holds not included) |
| `on_event(cb)` | `cb(event, info)`: `"joined"` `{devaddr}`, `"join failed"` `{reason, retry_s}`, `"sent"` `{fport, fcnt, size, airtime_ms}`, `"send failed"` `{fport, reason}` (`"off"`, `"not joined"`, `"radio outside limits"`, `"expired"`, or the node's reason) |
| `on_downlink(fport, cb)` | `cb(fport, payload, info)` for data downlinks on `fport` (`nil` = every port); `info` `{fcnt, confirmed, rssi, snr}`. A confirmed downlink is acknowledged in the next uplink |
| `remove_handler(cb)` | removes `cb` from the event and downlink lists |
| `hold(name, ms)` / `release(name)` | while any hold is active no frame and no Join Request goes out (frames wait). A hold ends by itself after `ms` (default 60000, at most 600000), so a consumer that crashes cannot block the radio |

Queue rules: one waiting frame per FPort; a newer `send()` on the same FPort replaces the waiting one (no event for
the replaced frame). When several ports wait, the port served longest ago goes first. Every frame waits for the duty
cycle, for all holds to end, and for the radio check. Handlers run inside the app; an error in one is logged and does
not stop the others. If the app is loaded again (a second `load`), the new instance replaces `global.lorawan`:
consumers that keep a reference must compare it with `global.lorawan` and register their handlers again.

**Join policy:** joins happen only on demand: a `send()` while not joined (from then on the app retries after 1, 2,
5, 10, 30 minutes, then hourly, until it is joined, switched off or the session is forgotten), or `LwJoin` / **Join
now** (at once). Without a consumer and without the user, an app that is on but not joined sends nothing.

## Host tests

`test/berry/test_eu868.be` (EU868, with a real AES-128 in Berry, `test/berry/mock/aes_real.be`): region limits,
1 % duty cycle including the `LoRaConfig` frame, Join Request spacing and the stop after 8, a TTN-style Join Accept with
CFList and the derived session keys, MAC commands in FOpts and FPort 0 with the answers in the next uplink, sticky
answers, channel hopping and the RX2 timing with `LwRetune 1`, restart. The vectors are independent of the app: they
come from `test/gen_vectors.py` (Python `cryptography`).

`test/run_berry_test.sh` (needs `BERRY=/path/to/berry`, Tasmota's `lib/libesp32/berry`), `test/berry/test_lorawan.be`
with mocks of tasmota (time injected), webserver and crypto (not AES: the real vectors are checked on the device with
`LwSelfTest`): nothing sent while installed/off/without keys; write-only key route; on: one radio setup; no join
without demand; join on demand with back-off (60/120 s, held by a hold); `send` queued, `"sent"` event, payload bytes;
duty cycle and `now`; replaced by newer; fairness between ports; holds and their timeout; `ttl`; refusal outside the
band/above 10 dBm (driver and state file) and `LwRadio` limits; downlinks (decryption, MIC, replay, ACK, handler
removal); session and on/off over a restart; a Ferraris 1.6.0 state file (off until `LwEnable 1`, then no join, FCnt
continues); same keys keep the session, new keys forget it; `LwJoin`/`LwForget`/page actions; off drops waiting
frames; a search of every route, command, page, state file and log line for the AppKey.
