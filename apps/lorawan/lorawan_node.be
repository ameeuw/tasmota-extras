# LoRaWAN 1.0.x OTAA end device (class A, unconfirmed uplinks) on Tasmota's LoRa driver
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
#                        and the app's "on" switch

import strict
import global
import json
import crypto
import string

class lorawan_node
  static KEYS = "/lorawan_keys.json"
  static STATE = "/lorawan_state.json"
  static RADIO = {"Region": 3, "Frequency": 433.175, "Bandwidth": 125, "SpreadingFactor": 9, "CodingRate4": 5,
                  "SyncWord": 52, "OutputPower": 2, "PreambleLength": 8, "CrcBytes": 2, "ImplicitHeader": 0}
  static JOIN_WAIT = 9000                    # ms: the bridge answers 5 s after the Join Request
  static BAND = [433.05, 434.79]             # MHz (EU 433 MHz SRD band), max 10 dBm
  static MAX_DBM = 10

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

  def init()
    self.stats = {"tx": 0, "tx_bytes": 0, "airtime_ms": 0, "joins": 0, "join_req": 0, "rx": 0, "rx_ignored": 0, "mic_fail": 0, "down": 0}
    self.join_tries = 0
    self.next_tx = 0
    self.ack = false
    self.st = {}
    self.load_state()
    self.err = self.load_keys()
  end

  def deinit() self.stop() end

  # receive (rule) and set the radio; the radio's LoRaConfig sends one empty frame. Returns false if refused.
  def start()
    if self.err != nil return false end
    tasmota.add_rule("LoRaReceived", def (value, trigger, msg) self.on_rx(value, msg) end, "lorawan_node")
    return self.apply_radio() != nil
  end

  def stop()
    tasmota.remove_rule("LoRaReceived", "lorawan_node")
    tasmota.remove_timer("lw_join")
    self.joining = nil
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

  # ---- radio

  def radio()
    var r = {}
    for k:self.RADIO.keys() r[k] = self.RADIO[k] end
    var o = self.st.find("radio", {})
    for k:o.keys() r[k] = o[k] end
    return r
  end

  # nil if the radio settings r are inside the band and power limit, else the reason
  def radio_err(r)
    var f = r.find("Frequency")
    var p = r.find("OutputPower")
    if (type(f) != 'real' && type(f) != 'int') || f < self.BAND[0] || f > self.BAND[1] return "frequency outside 433.05-434.79 MHz" end
    if type(p) != 'int' || p > self.MAX_DBM return "output power above 10 dBm" end
    return nil
  end

  # receive with inverted IQ, raw (hex) LoRaReceived, then the radio settings.
  # LoRaConfig sends one empty frame to restart the receiver (with the new settings).
  def apply_radio()
    var e = self.radio_err(self.radio())
    if e != nil
      self.err = "radio refused: " + e
      log("LWN: " + self.err, 1)
      return nil
    end
    tasmota.cmd("LoRaOption6 1", true)
    tasmota.cmd("LoRaSend4", true)
    var r = tasmota.cmd("LoRaConfig " + json.dump(self.radio()), true)
    return r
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

  # send a PHY payload, keeping 10 % duty cycle; false if too early
  def tx(phy)
    if self.radio_err(self.radio()) != nil return false end
    var now = tasmota.millis()
    if self.next_tx != 0 && now < self.next_tx return false end
    var t = self.airtime(size(phy))
    tasmota.cmd("LoRaSend5 " + phy.tohex(), true)
    self.next_tx = now + t * 10
    self.stats["tx"] += 1
    self.stats["tx_bytes"] += size(phy)
    self.stats["airtime_ms"] += t
    return true
  end

  def tx_wait() var w = self.next_tx - tasmota.millis() return w > 0 ? w : 0 end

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
    self.save()                                         # a DevNonce is never used twice
    var m = bytes("00") .. self.joineui .. self.deveui
    m.add(dn, 2)
    m = m .. self.mic4(self.appkey, m)
    self.joining = [dn, tasmota.millis()]
    self.stats["join_req"] += 1
    self.tx(m)
    log(f"LWN: Join Request DevNonce {dn}", 2)
    tasmota.set_timer(self.JOIN_WAIT, def () self.join_timeout(dn) end, "lw_join")
  end

  def join_timeout(dn)
    if self.joining == nil || self.joining[0] != dn return end
    self.joining = nil
    self.join_tries += 1
    log("LWN: no Join Accept", 2)
    if self.on_join_fail != nil self.on_join_fail() end
  end

  def forget()
    self.ack = false
    for k:["devaddr", "nwkskey", "appskey", "fcnt", "fcnt_down", "joinnonce", "netid", "joined"]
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
    self.save()
    if (b[0] >> 5) == 5 self.ack = true end
    self.stats["down"] += 1
    var i = 8 + fol
    if i >= n - 4 return end                             # no FPort: MAC commands only (ignored)
    var fport = b[i]
    var pl = b[i + 1 .. n - 5]
    if fport == 0 return end                             # MAC commands in FRMPayload (ignored)
    pl = self.crypt(bytes(self.st["appskey"]), da, fc, 1, pl)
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
    if self.st.contains("fcnt_down") self.st.remove("fcnt_down") end
    self.ack = false
    self.st["joined"] = tasmota.rtc()["utc"]
    self.save()
    self.joining = nil
    self.join_tries = 0
    self.stats["joins"] += 1
    tasmota.remove_timer("lw_join")
    log(f"LWN: joined, DevAddr {self.st['devaddr']:08X}, JoinNonce {self.st['joinnonce']}, NwkSKey #{self.hash8(nwk)}, AppSKey #{self.hash8(app)}", 2)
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
    var m = bytes("40")
    m.add(da, 4) m.add(self.ack ? 0x20 : 0, 1) m.add(fc & 0xFFFF, 2) m.add(fport, 1)
    self.ack = false
    m = m .. self.crypt(key, da, fc, 0, payload)
    m = m .. self.frame_mic(bytes(self.st["nwkskey"]), da, fc, 0, m)
    self.st["fcnt"] = fc + 1
    self.save()                                         # never reuse an FCnt, even after a restart
    self.tx(m)
    log(f"LWN: uplink FCnt {fc}, port {fport}, {size(payload)} B, {self.airtime(size(m))} ms", 2)
    return nil
  end

  def status()
    var s = {"joined": self.joined(), "deveui": self.deveui != nil ? self.rev(self.deveui).tohex() : nil, "devnonce": self.st.find("devnonce", 0),
             "joining": self.joining != nil, "stats": self.stats, "radio": self.radio(), "next_tx_ms": self.tx_wait()}
    if self.err != nil s["error"] = self.err end
    if self.joined()
      s["devaddr"] = f"{self.st['devaddr']:08X}"
      s["fcnt"] = self.st["fcnt"]
      s["joinnonce"] = self.st["joinnonce"]
      s["nwkskey_sha"] = self.hash8(bytes(self.st["nwkskey"]))
      s["appskey_sha"] = self.hash8(bytes(self.st["appskey"]))
      s["joined_utc"] = self.st["joined"]
    end
    return s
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
