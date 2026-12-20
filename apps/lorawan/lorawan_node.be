# LoRaWAN 1.0.x OTAA end device (class A, unconfirmed uplinks) on Tasmota's LoRa driver
# Regions: EU433 (single channel, e.g. a Tasmota LoRaWAN bridge) and EU868 (e.g. The Things Network).
#
# Origin: ameeuw/ulp2berry, examples/lp_uart_sml/lora/lorawan_node.be @347b868 (same author), then the
# ferraris app (tasmota-extras apps/ferraris, branch feat/ferraris-lorawan), now the lorawan app
# (tasmota-extras apps/lorawan), which owns the only instance and shares it through global.lorawan.
# Changes since ulp2berry:
#   - apply_radio(), tx() and uplink() refuse to work outside 433.05-434.79 MHz or above 10 dBm (before:
#     only the LwRadio command checked this; a state file edited by hand could bypass it)
#   - no join retries, no commands, no global: the app (lorawan.be) times joins, queues uplinks and
#     registers the Lw* commands
#   - the radio is touched only by start() (never by loading the file), the state file is read even
#     without keys (it also holds the app's on/off switch)
#   - unconfirmed and confirmed data downlinks are checked (DevAddr, MIC) and decrypted (on_down);
#     a confirmed downlink sets ACK in the next uplink
#   - regions (st "region"): EU433 as before; EU868 with its band (867.0-868.6 MHz for uplinks), 14 dBm,
#     1 % duty cycle, Join Accept settings (DLSettings, RxDelay, CFList), MAC commands (answers in FOpts),
#     and with "retune" (firmware whose LoRaConfig does not transmit) channel hopping and an RX2 window
#     (the radio otherwise listens on the uplink channel and data rate only, which is RX1)
#
# Needs a Tasmota build with the LoRa driver (USE_SPI_LORA + a radio driver),
# LoRaOption6 (receive with inverted IQ) and crypto.AES_CBC
# (USE_BERRY_CRYPTO_AES_CBC). The radio stays in continuous receive with
# inverted IQ, so the node needs no receive-window timing: the bridge's Join
# Accept and downlinks arrive as LoRaReceived events (raw hex, see LoRaSend4).
#
# Files on the device (keep them out of any repository):
#   /lorawan_keys.json   {"DevEUI":"<16 hex>","JoinEUI":"<16 hex>","AppKey":"<32 hex>"}, EUIs MSB first
#   /lorawan_state.json  written by the node: DevNonce, session, FCntUp/FCntDown, radio overrides,
#                        region, MAC settings of the session, and the app's "on" switch

import strict
import global
import json
import crypto
import string
import math

class lorawan_node
  static KEYS = "/lorawan_keys.json"
  static STATE = "/lorawan_state.json"
  # band: uplink channels (125 kHz) must lie inside (MHz); shown: the same as LoRaConfig shows it (1 decimal);
  # dbm: max output power; dc: the next frame may start dc x airtime after the start of this one
  # (EU433 10 %, EU868 1 %); join: default (join) channels; rx2: RX2 [MHz, DR] until the Join Accept's DLSettings
  # (the Join Accept itself comes in RX2 with the regional default DR0, also on TTN; TTN's DLSettings then say DR3)
  static REGIONS = {
    "EU433": {"band": [433.05, 434.79], "shown": [433.1, 434.7], "dbm": 10, "dc": 10, "single": true,
              "radio": {"Region": 3, "Frequency": 433.175, "Bandwidth": 125, "SpreadingFactor": 9, "CodingRate4": 5,
                        "SyncWord": 52, "OutputPower": 2, "PreambleLength": 8, "CrcBytes": 2, "ImplicitHeader": 0}},
    "EU868": {"band": [867.0, 868.6], "shown": [867.0, 868.6], "dbm": 14, "dc": 100, "single": false, "eirp": 16,
              "join": [868.1, 868.3, 868.5], "rx2": [869.525, 0],
              "radio": {"Region": 0, "Frequency": 868.1, "Bandwidth": 125, "SpreadingFactor": 12, "CodingRate4": 5,
                        "SyncWord": 52, "OutputPower": 14, "PreambleLength": 8, "CrcBytes": 2, "ImplicitHeader": 0}}
  }
  static JOIN_WAIT = 9000                    # ms after the Join Request went out (Join Accept: 5 s, RX2 6 s)
  static RX2_EARLY = 120                     # ms: tune to RX2 this much before the window (timers run every 50 ms)
  # MAC commands from the network (CID -> payload length), LoRaWAN 1.0.3
  static MAC_LEN = {0x02: 2, 0x03: 4, 0x04: 1, 0x05: 4, 0x06: 0, 0x07: 5, 0x08: 1, 0x09: 1, 0x0A: 4, 0x0D: 5}

  var deveui, joineui, appkey                # bytes; EUIs in LoRaWAN byte order (LSB first)
  var st                                     # persistent state
  var joining                                # [DevNonce, millis] while waiting for a Join Accept
  var join_tries
  var next_tx                                # millis: duty cycle (10 %) allows the next TX
  var stats
  var on_join                                # function called after a join, or nil
  var on_join_fail                           # function called when no Join Accept came, or nil
  var on_down                                # function (fport, payload, info) for a data downlink, or nil
  var ack                                    # a confirmed downlink waits for its ACK (next uplink)
  var err                                    # nil, or why the node cannot work (keys)
  var cur                                    # [MHz, SF, dBm] the radio was last set to by this node, or nil
  var txf                                    # MHz chosen for the next frame (prepare), or nil
  var tx_end                                 # millis when the last frame was on air
  var last_air                               # ms on air of the last frame
  var rxw                                    # receive window the radio is in (1 or 2), nil = idle listening

  def init()
    self.stats = {"tx": 0, "tx_bytes": 0, "airtime_ms": 0, "joins": 0, "join_req": 0, "rx": 0, "rx_ignored": 0, "mic_fail": 0, "down": 0,
                  "cfg_frames": 0, "retunes": 0, "mac": 0, "mac_unknown": 0, "mac_ans": 0}
    self.join_tries = 0
    self.next_tx = 0
    self.ack = false
    self.st = {}
    self.load_state()
    self.err = self.load_keys()
    self.restore_dc()
  end

  # the duty cycle of the last frame before a restart: with a valid clock the rest of its off-time,
  # without one (no NTP) the whole off-time from now
  def restore_dc()
    var l = self.st.find("last_tx")
    if type(l) != 'instance' || size(l) != 2 return end
    var off = l[1] * self.dc()
    var now = tasmota.rtc()["utc"]
    if now > 1700000000 && l[0] > 1700000000
      off -= (now - l[0]) * 1000
    end
    if off > 0 self.next_tx = tasmota.millis() + off end
  end

  def note_tx(n) self.st["last_tx"] = [int(tasmota.rtc()["utc"]), self.airtime(n)] end

  # no deinit(): a node collected after a reload must not remove the rule of the new one (same rule id);
  # the app calls stop() itself

  # receive (rule) and set the radio; the radio's LoRaConfig sends one empty frame. Returns false if refused.
  def start()
    if self.err != nil return false end
    tasmota.add_rule("LoRaReceived", def (value, trigger, msg) self.on_rx(value, msg) end, "lorawan_node")
    return self.apply_radio() != nil
  end

  def stop()
    tasmota.remove_rule("LoRaReceived", "lorawan_node")
    tasmota.remove_timer("lw_join")
    tasmota.remove_timer("lw_rx2")
    self.joining = nil
    self.cur = nil
  end

  # ---- files

  static def rev(b)
    var r = bytes()
    var i = size(b) - 1
    while i >= 0 r.add(b[i], 1) i -= 1 end
    return r
  end

  def load_keys()
    self.deveui = nil
    self.joineui = nil
    self.appkey = nil
    try
      var f = open(self.KEYS, "r")
      var k = json.load(f.read())
      f.close()
      var d = bytes(k["DevEUI"])
      var j = bytes(k["JoinEUI"])
      var a = bytes(k["AppKey"])
      if size(d) != 8 || size(j) != 8 || size(a) != 16 return "bad key sizes in " + self.KEYS end
      self.deveui = self.rev(d)
      self.joineui = self.rev(j)
      self.appkey = a
    except .. as e, m
      return f"can't read {self.KEYS}: {e}"
    end
    return nil
  end

  def load_state()
    try
      var f = open(self.STATE, "r")
      var s = json.load(f.read())
      f.close()
      if type(s) == 'instance' self.st = s end
    except ..
    end
  end

  def save()
    var f = open(self.STATE, "w")
    f.write(json.dump(self.st))
    f.close()
  end

  # ---- crypto: AES-128 block, AES-CMAC (RFC 4493), LoRaWAN 1.0 MIC and payload encryption

  static def aes(key, block)
    var b = block.copy()
    crypto.AES_CBC.encrypt1(key, bytes("00000000000000000000000000000000"), b)
    return b
  end

  static def dbl(b)
    var r = bytes()
    for i:0..15 r.add(((b[i] << 1) & 0xFE) | (i < 15 ? b[i + 1] >> 7 : 0), 1) end
    if b[0] & 0x80 r[15] = r[15] ^ 0x87 end
    return r
  end

  static def cmac(key, msg)
    var k1 = lorawan_node.dbl(lorawan_node.aes(key, bytes("00000000000000000000000000000000")))
    var k2 = lorawan_node.dbl(k1)
    var n = size(msg)
    var full = n > 0 && n % 16 == 0
    var m = msg.copy()
    if !full
      m.add(0x80, 1)
      while size(m) % 16 != 0 m.add(0, 1) end
    end
    var o = size(m) - 16
    var k = full ? k1 : k2
    for i:0..15 m[o + i] = m[o + i] ^ k[i] end
    crypto.AES_CBC.encrypt1(key, bytes("00000000000000000000000000000000"), m)   # CBC-MAC: last block is the tag
    return m[o .. o + 15]
  end

  static def mic4(key, msg) return lorawan_node.cmac(key, msg)[0 .. 3] end

  # FRMPayload encryption (dir 0 = up, 1 = down); also decrypts
  static def crypt(key, devaddr, fcnt, dir, data)
    var out = bytes()
    var i = 0
    while i < size(data)
      var a = bytes("01000000")
      a.add(0, 1) a.add(dir, 1) a.add(devaddr, 4) a.add(fcnt, 4) a.add(0, 1) a.add(i / 16 + 1, 1)
      var s = lorawan_node.aes(key, a)
      var j = 0
      while j < 16 && i < size(data) out.add(data[i] ^ s[j], 1) i += 1 j += 1 end
    end
    return out
  end

  static def frame_mic(key, devaddr, fcnt, dir, msg)
    var b0 = bytes("4900000000")
    b0.add(dir, 1) b0.add(devaddr, 4) b0.add(fcnt, 4) b0.add(0, 1) b0.add(size(msg), 1)
    return lorawan_node.mic4(key, b0 .. msg)
  end

  static def hash8(b)
    var h = crypto.SHA256()
    h.update(b)
    return h.out()[0 .. 3].tohex()
  end

  # ---- region and radio

  def region() var n = self.st.find("region", "EU433") return self.REGIONS.contains(n) ? n : "EU433" end
  def reg() return self.REGIONS[self.region()] end

  # region defaults (a copy)
  def defaults()
    var r = {}
    var d = self.reg()["radio"]
    for k:d.keys() r[k] = d[k] end
    return r
  end

  def radio()
    var r = self.defaults()
    var o = self.st.find("radio", {})
    for k:o.keys() r[k] = o[k] end
    return r
  end

  # the firmware's LoRaConfig does not transmit (st "retune"): the node may change the channel and listen in RX2
  def retune() return self.st.find("retune") == true && !self.reg()["single"] end

  # "433.05-434.79 MHz, 10 dBm"
  def limits() var g = self.reg() return format("%.2f-%.2f MHz, %i dBm", g["band"][0], g["band"][1], g["dbm"]) end

  # a 125 kHz channel (or the radio's bandwidth) at f MHz lies inside the region's uplink band
  def in_band(f, bw)
    if type(f) != 'real' && type(f) != 'int' return false end
    var h = ((type(bw) == 'real' || type(bw) == 'int') ? bw : 125) / 2000.0
    var b = self.reg()["band"]
    return f - h >= b[0] - 0.0001 && f + h <= b[1] + 0.0001
  end

  # nil if the radio settings r are inside the band and power limit, else the reason
  def radio_err(r)
    var f = r.find("Frequency")
    var p = r.find("OutputPower")
    var g = self.reg()
    if !self.in_band(f, r.find("Bandwidth")) return format("frequency outside %.2f-%.2f MHz", g["band"][0], g["band"][1]) end
    if type(p) != 'int' || p > g["dbm"] return format("output power above %i dBm", g["dbm"]) end
    return nil
  end

  # receive with inverted IQ, raw (hex) LoRaReceived, then the radio settings.
  # LoRaConfig sends one empty frame to restart the receiver (with the new settings), unless the
  # firmware is fixed (retune): the frame is counted like any other (duty cycle).
  def apply_radio()
    var r0 = self.radio()
    var e = self.radio_err(r0)
    if e != nil
      self.err = "radio refused: " + e
      log("LWN: " + self.err, 1)
      return nil
    end
    tasmota.cmd("LoRaOption6 1", true)
    tasmota.cmd("LoRaSend4", true)
    var r = tasmota.cmd("LoRaConfig " + json.dump(r0), true)
    self.cur = [r0["Frequency"], r0["SpreadingFactor"], r0["OutputPower"]]
    self.rxw = nil
    if !self.st.find("retune") self.cfg_frame() end
    return r
  end

  # an empty frame sent by LoRaConfig (stock firmware): count it and keep the duty cycle
  def cfg_frame()
    var t = self.airtime(0)
    var now = tasmota.millis()
    self.stats["cfg_frames"] += 1
    self.stats["airtime_ms"] += t
    var nt = now + t * self.dc()
    if self.next_tx == 0 || nt > self.next_tx self.next_tx = nt end
  end

  # duty cycle factor: region, or the network's DutyCycleReq if stricter
  def dc()
    var f = self.reg()["dc"]
    var m = self.st.find("maxdc", 0)
    if m > 0 && (1 << m) > f f = 1 << m end
    return f
  end

  # retune: set frequency / SF / power with LoRaConfig (only what changed). Only with retune().
  def tune(f, sf, p)
    var c = self.cur
    var o = {}
    if c == nil || c[0] != f o["Frequency"] = f end
    if c == nil || c[1] != sf o["SpreadingFactor"] = sf end
    if p != nil && (c == nil || c[2] != p) o["OutputPower"] = p end
    if size(o) == 0 return end
    tasmota.cmd("LoRaConfig " + json.dump(o), true)
    self.cur = [f, sf, p != nil ? p : (c != nil ? c[2] : nil)]
    self.stats["retunes"] += 1
  end

  # output power: the radio setting, lowered by the network (LinkADRReq TXPower), never above the region's limit
  def power()
    var p = self.radio()["OutputPower"]
    var g = self.reg()
    var i = self.st.find("pwr")
    if i != nil && g.contains("eirp") && g["eirp"] - 2 * i < p p = g["eirp"] - 2 * i end
    return p < g["dbm"] ? p : g["dbm"]
  end

  # the channel list (MHz, 0 = none) and the uplink channels enabled now
  def chans() var c = self.st.find("ch") return c != nil ? c : (self.reg().contains("join") ? self.reg()["join"] : [self.radio()["Frequency"]]) end
  def up_chans()
    var c = self.chans()
    var m = self.st.find("chm", 0xFFFF)
    var l = []
    for i:0..size(c) - 1 if c[i] > 0 && ((m >> i) & 1) && self.in_band(c[i]) l.push(c[i]) end end
    return l
  end

  # choose (and with retune: set) the frequency of the next frame; join: the default channels only
  def prepare(join)
    if !self.retune()
      self.txf = self.radio()["Frequency"]
      return self.txf
    end
    tasmota.remove_timer("lw_rx2")
    var l = join ? self.reg()["join"] : self.up_chans()
    if size(l) == 0 l = self.reg()["join"] end
    self.txf = l[math.rand() % size(l)]
    self.tune(self.txf, self.radio()["SpreadingFactor"], self.power())
    self.rxw = nil
    return self.txf
  end

  # after a frame (retune only): RX1 = uplink channel, data rate minus RX1DROffset; RX2 if chosen
  def rx_windows(join)
    if !self.retune() return end
    var sf = self.radio()["SpreadingFactor"]
    var dr = 12 - sf - (join ? 0 : self.st.find("rx1_dro", 0))
    self.tune(self.txf, 12 - (dr < 0 ? 0 : dr), nil)
    self.rxw = 1
    if !self.use_rx2(join) return end
    var d = join ? 5 : self.st.find("rx1_delay", 1)
    var g = self.reg()
    var f2 = join ? g["rx2"][0] : self.st.find("rx2_f", g["rx2"][0])
    var dr2 = join ? g["rx2"][1] : self.st.find("rx2_dr", g["rx2"][1])
    var w = (d + 1) * 1000 - self.RX2_EARLY - (tasmota.millis() - self.tx_end)
    tasmota.set_timer(w > 0 ? w : 0, def () self.tune(f2, 12 - dr2, nil) self.rxw = 2 end, "lw_rx2")
  end

  # listen in RX2 instead of RX1 (the radio can only be in one): st "rx" 1/2 fixed, 0 = auto
  # (joins alternate, starting with RX1; data: the window the Join Accept came in)
  def use_rx2(join)
    var o = self.st.find("rx", 0)
    if o == 1 return false end
    if o == 2 return true end
    if join return self.join_tries % 2 == 1 end
    return self.st.find("rxw", 1) == 2
  end

  # time on air in ms, explicit header, CRC on, LDRO for SF11/12 at 125 kHz
  def airtime(n)
    var r = self.radio()
    var sf = r["SpreadingFactor"]
    var bw = r["Bandwidth"]
    var cr = r["CodingRate4"] - 4
    var de = (sf >= 11 && bw <= 125) ? 1 : 0
    var tsym = real(1 << sf) / bw                       # ms
    var num = 8 * n - 4 * sf + 28 + 16
    var den = 4 * (sf - 2 * de)
    var k = num > 0 ? (num + den - 1) / den : 0
    var nsym = 8 + k * (cr + 4)
    return int((r["PreambleLength"] + 4.25 + nsym) * tsym + 0.5)
  end

  # send a PHY payload, keeping the region's duty cycle; false if too early
  def tx(phy)
    if self.radio_err(self.radio()) != nil return false end
    var now = tasmota.millis()
    if self.next_tx != 0 && now < self.next_tx return false end
    var t = self.airtime(size(phy))
    tasmota.cmd("LoRaSend5 " + phy.tohex(), true)
    self.tx_end = tasmota.millis()
    self.next_tx = now + t * self.dc()
    self.last_air = t
    self.stats["tx"] += 1
    self.stats["tx_bytes"] += size(phy)
    self.stats["airtime_ms"] += t
    return true
  end

  def tx_wait() var w = self.next_tx - tasmota.millis() return w > 0 ? w : 0 end

  static def max_len(sf) return sf >= 10 ? 51 : (sf == 9 ? 115 : 222) end     # FRMPayload N without FOpts (EU433, EU868 DR0-5)

  # ---- join

  def joined() return self.st.find("devaddr") != nil end

  def join()
    if self.err != nil return end
    if self.joining != nil return end
    tasmota.remove_timer("lw_join")
    if self.tx_wait() > 0
      tasmota.set_timer(self.tx_wait() + 100, def () self.join() end, "lw_join")
      return
    end
    var dn = (self.st.find("devnonce", 0) + 1) & 0xFFFF
    self.st["devnonce"] = dn
    self.note_tx(23)
    self.save()                                         # a DevNonce is never used twice
    var m = bytes("00") .. self.joineui .. self.deveui
    m.add(dn, 2)
    m = m .. self.mic4(self.appkey, m)
    if self.txf == nil self.prepare(true) end
    self.joining = [dn, tasmota.millis()]
    self.stats["join_req"] += 1
    self.tx(m)
    self.rx_windows(true)
    log(f"LWN: Join Request DevNonce {dn}" + (self.retune() ? format(", %.1f MHz, RX%i", self.txf, self.use_rx2(true) ? 2 : 1) : ""), 2)
    self.txf = nil
    tasmota.set_timer(self.JOIN_WAIT, def () self.join_timeout(dn) end, "lw_join")
  end

  def join_timeout(dn)
    if self.joining == nil || self.joining[0] != dn return end
    self.joining = nil
    self.join_tries += 1
    log("LWN: no Join Accept", 2)
    if self.on_join_fail != nil self.on_join_fail() end
  end

  # session keys and the MAC settings that belong to a session
  static SESSION = ["devaddr", "nwkskey", "appskey", "fcnt", "fcnt_down", "joinnonce", "netid", "joined",
                    "rx1_dro", "rx2_dr", "rx2_f", "rx1_delay", "ch", "chm", "maxdc", "pwr", "mac_up", "mac_sticky", "rxw"]

  def forget()
    self.ack = false
    for k:self.SESSION
      if self.st.contains(k) self.st.remove(k) end
    end
    self.save()
  end

  def on_rx(value, msg)
    if type(value) != 'string' || size(value) < 2 return end
    var b
    try b = bytes(value) except .. return end
    self.stats["rx"] += 1
    self.stats["rssi"] = msg.find("RSSI")
    self.stats["snr"] = msg.find("SNR")
    self.stats["rx_window"] = self.rxw
    var mt = b[0] >> 5
    if mt == 1 && self.joining != nil && (size(b) == 17 || size(b) == 33)
      self.accept(b)
    elif (mt == 3 || mt == 5) && self.joined() && size(b) >= 12
      self.down(b, msg)
    else
      self.stats["rx_ignored"] += 1
    end
  end

  # data downlink: MHDR | DevAddr(4) FCtrl FCnt(2) FOpts | [FPort FRMPayload] | MIC(4)
  def down(b, msg)
    var n = size(b)
    var da = b.get(1, 4)
    if da != self.st["devaddr"] self.stats["rx_ignored"] += 1 return end
    var fol = b[5] & 0x0F
    var fc16 = b.get(6, 2)
    var last = self.st.find("fcnt_down", -1)
    var fc = ((last < 0 ? 0 : last) & 0xFFFF0000) | fc16         # 32-bit FCntDown from its 16 low bits
    if last >= 0 && fc <= last fc += 0x10000 end
    if last >= 0 && fc - last > 16384 self.stats["rx_ignored"] += 1 return end     # MAX_FCNT_GAP
    if self.frame_mic(bytes(self.st["nwkskey"]), da, fc, 1, b[0 .. n - 5]) != b[n - 4 .. n - 1]
      self.stats["mic_fail"] += 1
      log("LWN: downlink MIC mismatch", 3)
      return
    end
    self.st["fcnt_down"] = fc
    if (b[0] >> 5) == 5 self.ack = true end
    self.stats["down"] += 1
    self.st["mac_sticky"] = []                           # a downlink ends the repetition of sticky answers
    var i = 8 + fol
    var port = i < n - 4 ? b[i] : nil
    if fol > 0
      if port == 0 log("LWN: FOpts with FPort 0: MAC commands ignored", 2)
      else self.mac(b[8 .. 7 + fol], msg)                # FOpts: MAC commands (1.0.x: not encrypted)
      end
    end
    if port == 0 self.mac(self.crypt(bytes(self.st["nwkskey"]), da, fc, 1, b[i + 1 .. n - 5]), msg) end
    self.save()
    if port == nil || port == 0 return end
    var fport = port
    var pl = self.crypt(bytes(self.st["appskey"]), da, fc, 1, b[i + 1 .. n - 5])
    log(f"LWN: downlink FCnt {fc}, port {fport}, {size(pl)} B", 2)
    if self.on_down != nil self.on_down(fport, pl, {"fcnt": fc, "confirmed": (b[0] >> 5) == 5, "rssi": msg.find("RSSI"), "snr": msg.find("SNR")}) end
  end

  def accept(b)
    var pl = bytes()
    var i = 1
    while i < size(b) pl = pl .. self.aes(self.appkey, b[i .. i + 15]) i += 16 end   # AES encrypt = the bridge's decrypt
    var n = size(pl)
    var body = pl[0 .. n - 5]
    if self.mic4(self.appkey, b[0 .. 0] .. body) != pl[n - 4 .. n - 1]
      self.stats["mic_fail"] += 1
      log("LWN: Join Accept MIC mismatch", 2)
      return
    end
    var dn = self.joining[0]
    var blk = bytes("01") .. body[0 .. 5]                # JoinNonce | NetID
    blk.add(dn, 2)
    while size(blk) < 16 blk.add(0, 1) end
    var nwk = self.aes(self.appkey, blk)
    blk[0] = 2
    var app = self.aes(self.appkey, blk)
    self.st["joinnonce"] = body.get(0, 3)
    self.st["netid"] = body.get(3, 3)
    self.st["devaddr"] = body.get(6, 4)
    self.st["nwkskey"] = nwk.tohex()
    self.st["appskey"] = app.tohex()
    self.st["fcnt"] = 0
    for k:self.SESSION if ["devaddr", "nwkskey", "appskey", "fcnt", "joinnonce", "netid"].find(k) == nil && self.st.contains(k) self.st.remove(k) end end
    self.ack = false
    # DLSettings, RxDelay, CFList (type 0: five more channels, 100 Hz units)
    self.st["rx1_dro"] = (body[10] >> 4) & 0x07
    self.st["rx2_dr"] = body[10] & 0x0F
    self.st["rx1_delay"] = (body[11] & 0x0F) == 0 ? 1 : body[11] & 0x0F
    if self.reg().contains("join")
      var ch = self.reg()["join"].copy()
      if size(body) == 28 && body[27] == 0
        for k:0..4 var v = body.get(12 + 3 * k, 3) ch.push(v == 0 ? 0 : v / 10000.0) end
      end
      self.st["ch"] = ch
      self.st["chm"] = (1 << size(ch)) - 1
    end
    if self.rxw != nil && self.st.find("rx", 0) == 0 self.st["rxw"] = self.rxw end
    self.st["joined"] = tasmota.rtc()["utc"]
    self.save()
    self.joining = nil
    self.join_tries = 0
    self.stats["joins"] += 1
    tasmota.remove_timer("lw_join")
    log(f"LWN: joined, DevAddr {self.st['devaddr']:08X}, JoinNonce {self.st['joinnonce']}, NwkSKey #{self.hash8(nwk)}, AppSKey #{self.hash8(app)}, RxDelay {self.st['rx1_delay']}, RX2 DR{self.st['rx2_dr']}, RX window {self.rxw}", 2)
    if self.on_join != nil self.on_join() end
  end

  # ---- uplinks

  # -> nil if sent, else the reason
  def uplink(fport, payload)
    if !self.joined() return "not joined" end
    if fport < 1 || fport > 223 return "bad port" end
    if self.radio_err(self.radio()) != nil return "radio refused" end
    if self.tx_wait() > 0 return "duty cycle" end
    var da = self.st["devaddr"]
    var fc = self.st["fcnt"]
    var key = bytes(self.st["appskey"])
    var fo = self.fopts(self.max_len(self.radio()["SpreadingFactor"]) - size(payload))
    var m = bytes("40")
    m.add(da, 4) m.add((self.ack ? 0x20 : 0) | size(fo), 1) m.add(fc & 0xFFFF, 2)
    m = m .. fo
    m.add(fport, 1)
    self.ack = false
    m = m .. self.crypt(key, da, fc, 0, payload)
    m = m .. self.frame_mic(bytes(self.st["nwkskey"]), da, fc, 0, m)
    self.st["fcnt"] = fc + 1
    self.st["mac_up"] = []                              # once: the network asks again if it needs to
    self.note_tx(size(m))
    self.save()                                         # never reuse an FCnt, even after a restart
    if self.txf == nil self.prepare(false) end
    var f = self.txf
    self.tx(m)
    self.rx_windows(false)
    self.txf = nil
    if size(fo) > 0 self.stats["mac_ans"] += 1 end
    log(f"LWN: uplink FCnt {fc}, port {fport}, {size(payload)} B" + (size(fo) > 0 ? f", FOpts {fo.tohex()}" : "") + f", {self.airtime(size(m))} ms" + (self.retune() ? format(", %.1f MHz", f) : ""), 2)
    return nil
  end

  # ---- MAC commands (LoRaWAN 1.0.3, EU868 regional parameters)

  # FOpts for the next uplink: sticky answers (repeated until a downlink comes), then the others; at most 15
  # bytes and room bytes (FRMPayload limit); an answer that does not fit waits (sticky) or is dropped
  def fopts(room)
    var fo = bytes()
    var lim = room < 15 ? room : 15
    for k:["mac_sticky", "mac_up"]
      for a:self.st.find(k, [])
        var x = bytes(a)
        if size(fo) + size(x) <= lim fo = fo .. x end
      end
    end
    return fo
  end

  def answer(hex, sticky)
    var k = sticky ? "mac_sticky" : "mac_up"
    var l = self.st.find(k, [])
    l.push(hex)
    self.st[k] = l
  end

  # MAC commands c (bytes) of one downlink; stops at the first unknown command (its length is unknown)
  def mac(c, msg)
    var i = 0
    var n = size(c)
    var adr = []
    while i < n
      var cid = c[i]
      var len = self.MAC_LEN.find(cid)
      if len == nil || i + 1 + len > n
        self.stats["mac_unknown"] += 1
        log(format("LWN: MAC command 0x%02X unknown or short, %i byte(s) ignored", cid, n - i), 2)
        break
      end
      var p = len > 0 ? c[i + 1 .. i + len] : bytes()
      i += 1 + len
      self.stats["mac"] += 1
      if cid == 0x03
        adr.push(p)                                      # LinkADRReq: a block is handled together
        if i < n && c[i] == 0x03 continue end
        self.link_adr(adr)
        adr = []
        continue
      end
      try
        self.mac_one(cid, p, msg)
      except .. as e, m
        log(format("LWN: MAC command 0x%02X: %s %s", cid, str(e), str(m)), 2)
      end
    end
  end

  def mac_one(cid, p, msg)
    var g = self.reg()
    if cid == 0x02                                       # LinkCheckAns
      log(format("LWN: LinkCheckAns margin %i dB, %i gateway(s)", p[0], p[1]), 2)
    elif cid == 0x04                                     # DutyCycleReq
      self.st["maxdc"] = p[0] & 0x0F
      self.answer("04", false)
      log(format("LWN: DutyCycleReq MaxDCycle %i", p[0] & 0x0F), 2)
    elif cid == 0x05                                     # RXParamSetupReq: DLSettings, Frequency
      var dro = (p[0] >> 4) & 0x07
      var dr2 = p[0] & 0x0F
      var f = p.get(1, 3) / 10000.0
      var ok_f = f >= 863.0 && f <= 870.0
      var ok_dr = dr2 <= 5
      var ok_o = dro <= 5
      if ok_f && ok_dr && ok_o
        self.st["rx1_dro"] = dro
        self.st["rx2_dr"] = dr2
        self.st["rx2_f"] = f
      end
      self.answer(format("05%02X", (ok_o ? 4 : 0) | (ok_dr ? 2 : 0) | (ok_f ? 1 : 0)), true)
      log(format("LWN: RXParamSetupReq RX1DROffset %i, RX2 DR%i %.3f MHz", dro, dr2, f), 2)
    elif cid == 0x06                                     # DevStatusReq: external power (0), SNR margin
      var snr = msg != nil ? msg.find("SNR") : nil
      var mg = snr != nil ? int(snr) : 0
      if mg < -32 mg = -32 elif mg > 31 mg = 31 end
      self.answer(format("0600%02X", mg & 0x3F), false)
    elif cid == 0x07                                     # NewChannelReq: ChIndex, Freq, DrRange
      var ix = p[0]
      var v = p.get(1, 3)
      var f = v / 10000.0
      var lo = p[4] & 0x0F
      var hi = p[4] >> 4
      var ok_dr = lo <= hi && lo <= 5
      var ok_f = ix >= 3 && ix <= 15 && (v == 0 || self.in_band(f))
      if ok_dr && ok_f
        var ch = self.chans().copy()
        while size(ch) <= ix ch.push(0) end
        ch[ix] = v == 0 ? 0 : f
        self.st["ch"] = ch
        var m = self.st.find("chm", (1 << size(ch)) - 1)
        self.st["chm"] = v == 0 ? m & ~(1 << ix) : m | (1 << ix)
      end
      self.answer(format("07%02X", (ok_f ? 2 : 0) | (ok_dr ? 1 : 0)), false)
      log(format("LWN: NewChannelReq %i %.1f MHz DR%i-%i: %s", ix, f, lo, hi, ok_f && ok_dr ? "ok" : "refused"), 2)
    elif cid == 0x08                                     # RXTimingSetupReq
      var d = p[0] & 0x0F
      self.st["rx1_delay"] = d == 0 ? 1 : d
      self.answer("08", true)
      log(format("LWN: RXTimingSetupReq RX1 delay %i s", d == 0 ? 1 : d), 2)
    elif cid == 0x0A                                     # DlChannelReq: no separate downlink frequency here
      var ix = p[0]
      var ok_ch = ix < size(self.chans()) && self.chans()[ix] > 0
      self.answer(format("0A%02X", ok_ch ? 2 : 0), true)
      log(format("LWN: DlChannelReq %i refused", ix), 2)
    elif cid == 0x0D                                     # DeviceTimeAns
      log(format("LWN: DeviceTimeAns GPS %i s", p.get(0, 4)), 2)
    else                                                 # TxParamSetupReq (0x09): not used in EU868, ignored
      log(format("LWN: MAC command 0x%02X ignored", cid), 3)
    end
  end

  # LinkADRReq block (1.0.3): channel mask from all of them, DR/TXPower/NbTrans from the last one; one answer
  # each, same status. The data rate is the radio's (ADR off): only the current one (or 15 = keep) is accepted.
  def link_adr(l)
    var ch = self.chans()
    var all = 0
    for i:0..size(ch) - 1 if ch[i] > 0 all |= 1 << i end end
    var m = self.st.find("chm", all)
    var ok_m = true
    for p:l
      var cntl = (p[3] >> 4) & 0x07
      if cntl == 0 m = p.get(1, 2)
      elif cntl == 6 m = all
      else ok_m = false
      end
    end
    if (m & ~all) != 0 || (m & all) == 0 ok_m = false end
    var last = l[-1]
    var dr = last[0] >> 4
    var pw = last[0] & 0x0F
    var ok_dr = dr == 15 || dr == 12 - self.radio()["SpreadingFactor"]
    var ok_p = pw == 15 || pw <= 7
    if ok_m && ok_dr && ok_p
      self.st["chm"] = m
      if pw != 15 self.st["pwr"] = pw end
    end
    var a = format("03%02X", (ok_p ? 4 : 0) | (ok_dr ? 2 : 0) | (ok_m ? 1 : 0))
    for p:l self.answer(a, false) end
    log(format("LWN: LinkADRReq x%i DR%i TXPower %i ChMask %04X: %s", size(l), dr, pw, m, a), 2)
  end

  def status()
    var s = {"joined": self.joined(), "deveui": self.deveui != nil ? self.rev(self.deveui).tohex() : nil, "devnonce": self.st.find("devnonce", 0),
             "joining": self.joining != nil, "stats": self.stats, "radio": self.radio(), "next_tx_ms": self.tx_wait()}
    if self.err != nil s["error"] = self.err end
    s["region"] = self.region()
    s["retune"] = self.retune()
    if self.joined()
      s["devaddr"] = f"{self.st['devaddr']:08X}"
      s["fcnt"] = self.st["fcnt"]
      s["joinnonce"] = self.st["joinnonce"]
      s["nwkskey_sha"] = self.hash8(bytes(self.st["nwkskey"]))
      s["appskey_sha"] = self.hash8(bytes(self.st["appskey"]))
      s["joined_utc"] = self.st["joined"]
      s["mac"] = self.mac_status()
    end
    return s
  end

  # session MAC settings (no keys)
  def mac_status()
    var r = {}
    for k:["rx1_delay", "rx1_dro", "rx2_dr", "rx2_f", "ch", "chm", "maxdc", "pwr", "rxw", "mac_up", "mac_sticky"]
      if self.st.contains(k) r[k] = self.st[k] end
    end
    return r
  end

  static def selftest()
    var r = {}
    var k = bytes("2B7E151628AED2A6ABF7158809CF4F3C")
    r["cmac_0"] = lorawan_node.cmac(k, bytes()) == bytes("BB1D6929E95937287FA37D129B756746")
    r["cmac_16"] = lorawan_node.cmac(k, bytes("6BC1BEE22E409F96E93D7E117393172A")) == bytes("070A16B46B4D4144F79BDD9DD04A287C")
    r["cmac_40"] = lorawan_node.cmac(k, bytes("6BC1BEE22E409F96E93D7E117393172AAE2D8A571E03AC9C9EB76FAC45AF8E5130C81C46A35CE411")) == bytes("DFA66747DE9AE63030CA32611497C827")
    var k1 = bytes("01010101010101010101010101010101")
    var up = bytes("40040302010001000101020304")
    r["uplink_mic"] = lorawan_node.frame_mic(k1, 0x01020304, 1, 0, up) == bytes("3B073182")
    r["downlink_mic"] = lorawan_node.frame_mic(k1, 0x01020304, 1, 1, up) == bytes("A5609FA9")
    r["uplink_crypt"] = lorawan_node.crypt(k1, 0x01020304, 1, 0, bytes("CFF30B4E")) == bytes("01020304")
    r["downlink_crypt"] = lorawan_node.crypt(k1, 0x01020304, 1, 1, bytes("01020304")) == bytes("4E75F440")
    var ok = true
    for v:r ok = ok && v end
    r["ok"] = ok
    return r
  end
end

return lorawan_node
