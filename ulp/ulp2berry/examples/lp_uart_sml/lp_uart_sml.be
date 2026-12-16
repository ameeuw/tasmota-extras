var lp_uart_sml = module('lp_uart_sml')

import ulp2berry

# LP UART SML reader
#
# The LP core reads SML telegrams from the LP UART (RX = GPIO4 on ESP32-C6,
# 9600 8N1, RX optionally inverted) and stores the values of the configured OBIS codes in LP RAM as
# raw integers (int64) plus the meter's scaler, so nothing is lost to float
# rounding (0.01 Wh on a 500 kWh counter). This driver presents them scaled.
# Berry reads/writes the OBIS table and the values through ULP.get_mem/set_mem.
#
# The LP core is meant to run the same binary the whole time. LP RAM survives
# an HP restart, so on (re)load this driver first checks whether the LP core
# already runs this binary and then only attaches to it (no ULP.load/run): the
# OBIS table, the values and the counters are kept. The binary is loaded only
# when it isn't there (power-on, new binary) or on an explicit reload.
#
# History: the LP core keeps one record per interval (default 15 min) in a
# ring in LP RAM, so the HP core may sleep for about a day: counters as
# 32-bit deltas against a base, W/V/A/Hz as mean/min/max, stamped with the
# meter's secIndex or the LP timer. See main.c for the layout. Berry starts
# the ring, keeps the LP timer calibrated against NTP and drains it.
#
# The OBIS table plus the names (names only live in Berry) are saved as JSON
# in CONFIG_FILE. After a fresh load the table is restored from that file;
# if the file is missing or invalid, the binary's defaults stay.
#
# Demo/loopback: `send_test()` (command `sml_test_send`) opens an HP serial
# port with TX on GPIO7 and sends a recorded eHZ telegram or an AS2020-like
# one (secIndex, counter and power move on every send). Bridge GPIO7 -> GPIO4
# to feed it into the LP UART. The HP port is only opened on first use.
class lp_uart_sml_class : ulp2berry.ulp2berry_class
    var ser
    var lp_running            # LP core loaded or attached
    var lp_state              # "attached", "loaded" or nil
    var config_source         # where the table came from (text for the UI)
    var names                 # map obis hex (lowercase) -> name
    var last_fc               # last seen sml_frame_count
    var last_frame_ms         # millis() of the last good telegram (nil: none since load)
    var attach_ms             # millis() when the driver loaded/attached
    var entry_ms              # per table slot: millis() of the last good telegram that had it
    var last_hb               # last LP heartbeat and its rate per second
    var hb_rate
    var start_note            # why the binary was (re)loaded, for the UI
    var as_state              # AS2020 test telegram state (next_as2020)
    var hist_interval         # history interval in s (config)
    var hist_wake             # wake the HP at this fill level in % (0: never)
    var lt_rate               # LP time units per s measured in this session (real) or nil
    var lt_ref                # [millis, LP time] at driver start, for lt_rate
    var hist_note             # why the ring was (re)started last, for the UI
    var hist_pending          # [why, cmd, interval, millis] until the LP core takes the command
    var hist_deferred         # why, while hist_start() waits for the LP core to run
    var hist_aligns           # times the interval end was moved back onto the UTC grid
    var drained_w             # write_seq at the last automatic drain
    var last_drain            # summary of the last drain, for the UI
    var uart_invert           # invert the RX signal (config; nil: not in the file, keep LP RAM's)

    # LP UART settings (fixed pins on the C6/C5, see init_lp_uart)
    static UART_RX = 4
    static UART_TX = 5
    static UART_BAUD = 9600

    static CONFIG_FILE = "/lp_uart_sml.json"
    static STALE_S = 60       # no good telegram for this long -> stale

    # LP RAM layout (word indexes), rendered by ulp2berry
    static OBIS_CONFIGS_ADDR = {{symbols.ulp_obis_configs.address}}
    static OBIS_CONFIGS_WORDS = {{symbols.ulp_obis_configs.length}}
    static OBIS_RAW_ADDR = {{symbols.ulp_obis_raw.address}}     # int64 per entry (2 words)
    static SEC_INDEX_ADDR = {{symbols.ulp_sml_sec_index.address}}
    static SEC_FLAGS_ADDR = {{symbols.ulp_sml_sec_flags.address}}
    static FRAME_COUNT_ADDR = {{symbols.ulp_sml_frame_count.address}}
    static UNEXPECTED_COUNT_ADDR = {{symbols.ulp_sml_unexpected_count.address}}
    static UNEXPECTED_TOTAL_ADDR = {{symbols.ulp_sml_unexpected_total.address}}
    static CRC_ERROR_ADDR = {{symbols.ulp_sml_crc_error_count.address}}
    static SEEN_MASK_ADDR = {{symbols.ulp_obis_seen_mask.address}}
    static SCALERS_ADDR = {{symbols.ulp_obis_scalers.address}}
    static LEARN_ADDR = {{symbols.ulp_learn.address}}
    static LEARN_WORDS = {{symbols.ulp_learn.length}}
    static LEARN_VALID_ADDR = {{symbols.ulp_learn_valid.address}}
    static HEARTBEAT_ADDR = {{symbols.ulp_lp_heartbeat.address}}
    static LOAD_STAMP_ADDR = {{symbols.ulp_lp_load_stamp.address}}
    static VERSION_ADDR = {{symbols.ulp_lp_sml_version.address}}
    static STACK_TOP_ADDR = {{symbols.ulp___stack_top.address}}
    static STACK_FLOOR_ADDR = {{symbols.ulp_lp_stack_floor.address}}
    static SEC_LT_ADDR = {{symbols.ulp_sml_sec_lt.address}}
    static HIST_MODE_ADDR = {{symbols.ulp_obis_hist_mode.address}}  # uint8 per entry
    static HIST_ADDR = {{symbols.ulp_hist.address}}          # struct Hist (main.c)
    static INVERT_ADDR = {{symbols.ulp_lp_uart_invert.address}}       # Berry: bit 0 = invert RX
    static INV_STATE_ADDR = {{symbols.ulp_lp_uart_inv_state.address}} # LP: rxd_inv bit read back | 0x100
    static HINT_BAD = 1000              # bad bytes without a telegram before the diag suggests the invert option
    static LP_VERSION = 0x534D4C04      # lp_sml_version in main.c ("SML" + 4)

    # History ring header (word offsets in struct Hist, main.c)
    static HIST_MAGIC = 0x48495331      # "HIS1", layout 1
    static H_MAGIC = 0  static H_WRITE = 1  static H_DROP = 2  static H_OVF = 3
    static H_EPOCH = 4  static H_GEOM = 5  static H_NOW = 6  static H_NEXT = 7
    static H_FLAGS = 8  static H_WAKES = 9  static H_READ = 10  static H_CMD = 11
    static H_IV_LT = 12  static H_FIRST = 13  static H_WAKE_AT = 14  static H_CAL_UTC = 15
    static H_CAL_LT = 16  static H_IV_S = 17  static H_COLS = 18  static H_DATA = 42
    static HIST_COLS = 6  static HIST_COL_WORDS = 4  static HIST_REC_HDR = 6
    static HIST_MODES = ["auto", "off", "counter", "profile"]   # obis_hist_mode values
    static LT_NOMINAL = 531.25          # LP time units/s: 136 kHz RC_SLOW / 256 (C6)
    static HF_SEC = 0x01  static HF_NODATA = 0x02  static HF_SAT = 0x04  static HF_SCALER = 0x08  static HF_FIRST = 0x10
    static NO_I32 = 0x80000000          # counter: no value
    static NO_I16 = -32768              # profile: no data
    static MQTT_CHUNK = 900             # max JSON bytes per MQTT message (MQTT_MAX_PACKET_SIZE 1200)
    static LOG_CHUNK = 500              # ... per console line (Tasmota cuts log lines at ~700 chars)
    static DEFAULT_INTERVAL = 900
    static DEFAULT_WAKE = 80
    static LEARN_ENTRY_WORDS = 4        # sizeof(LearnEntry) = 16 bytes
    static OBIS_CONFIG_WORDS = 2       # sizeof(MeterConfig) = 8 bytes
    # .vector/.text/.rodata end where the first .data variable (obis_configs)
    # starts; this read-only part identifies the binary in LP RAM
    static CODE_WORDS = {{symbols.ulp_obis_configs.address}}

    # DLMS/COSEM unit codes (IEC 62056-62, as used by SML): code -> [symbol, meaning]
    static UNITS = {
      30: ["Wh", "active energy"], 27: ["W", "active power"],
      32: ["varh", "reactive energy"], 29: ["var", "reactive power"],
      31: ["VAh", "apparent energy"], 28: ["VA", "apparent power"],
      35: ["V", "voltage"], 33: ["A", "current"], 44: ["Hz", "frequency"],
      8: ["°", "phase angle"], 9: ["°C", "temperature"], 13: ["m³", "volume"],
      19: ["l", "volume (litre)"], 25: ["J", "energy (joule)"], 26: ["J/h", "thermal power"],
      56: ["%", "percentage"], 57: ["Ah", "ampere-hours"], 255: ["", "count"], 254: ["", "other unit"]
    }

    # OBIS presets: [obis hex, name, unit, scaler, label]
    static PRESETS = [
      ["0100010800ff", "Import", 30, -1, "1.8.0 import total"],
      ["0100020800ff", "Export", 30, -1, "2.8.0 export total"],
      ["0100010801ff", "Import_T1", 30, -1, "1.8.1 import tariff 1"],
      ["0100010802ff", "Import_T2", 30, -1, "1.8.2 import tariff 2"],
      ["0100020801ff", "Export_T1", 30, -1, "2.8.1 export tariff 1"],
      ["0100020802ff", "Export_T2", 30, -1, "2.8.2 export tariff 2"],
      ["0100100700ff", "Power", 27, 0, "16.7.0 power (signed sum)"],
      ["01000f0700ff", "Power_abs", 27, -1, "15.7.0 power (absolute)"],
      ["0100240700ff", "Power_L1", 27, 0, "36.7.0 power L1"],
      ["0100380700ff", "Power_L2", 27, 0, "56.7.0 power L2"],
      ["01004c0700ff", "Power_L3", 27, 0, "76.7.0 power L3"],
      ["0100200700ff", "Voltage_L1", 35, -1, "32.7.0 voltage L1"],
      ["0100340700ff", "Voltage_L2", 35, -1, "52.7.0 voltage L2"],
      ["0100480700ff", "Voltage_L3", 35, -1, "72.7.0 voltage L3"],
      ["01001f0700ff", "Current_L1", 33, -2, "31.7.0 current L1"],
      ["0100330700ff", "Current_L2", 33, -2, "51.7.0 current L2"],
      ["0100470700ff", "Current_L3", 33, -2, "71.7.0 current L3"],
      ["01000e0700ff", "Frequency", 44, -1, "14.7.0 frequency"]
    ]

    def init()
      self.lp_running = false
      self.names = {}
      self.entry_ms = []
      self.attach_ms = tasmota.millis()
      self.hist_interval = self.DEFAULT_INTERVAL
      self.hist_wake = self.DEFAULT_WAKE
      var present = self.lp_binary_present()
      if present && self.lp_core_alive()
        # same binary already running: keep it, keep its RAM
        self.lp_running = true
        self.lp_state = "attached"
        self.config_source = "LP RAM (kept, names from " + self.CONFIG_FILE + ")"
        self.load_names()
      else
        self.start_note = present ? "binary in LP RAM but the LP core was stopped" : "binary not in LP RAM (power-on or new binary)"
        self.start_lp()
      end
      self.apply_invert()
      self.last_fc = self.get_frame_count()
      self.last_hb = self.lp_running ? self.get_int(self.HEARTBEAT_ADDR) : 0
      self.hb_rate = nil
      if self.lp_running
        self.lt_ref = [tasmota.millis(), self.lt_now()]
        if self.hist_restart_needed()
          self.hist_start(self.lp_state == "attached" ? "layout or settings differ from the JSON file" : "fresh load")
        else
          self.hist_note = "kept (attached)"
          self.set_wake_at()
        end
      end
    end

    # The LP main loop increments lp_heartbeat on every pass
    def lp_core_alive()
      var hb = self.get_int(self.HEARTBEAT_ADDR)
      tasmota.delay(20)
      return self.get_int(self.HEARTBEAT_ADDR) != hb
    end

    # Load and start the LP binary, then restore the table from the JSON file
    def start_lp()
      self.lp_running = false
      self.lp_state = nil
      if !self.init_lp_uart(self.UART_RX, self.UART_TX, self.UART_BAUD, serial.SERIAL_8N1)
        print("LPSML: LP UART init refused, LP core not started")
        return false
      end
      self.init_ulp()
      # when this binary was loaded (UTC), for "running since" after an attach
      var utc = tasmota.rtc()["utc"]
      self.set_int(utc > 1600000000 ? utc : 0, self.LOAD_STAMP_ADDR)
      self.lp_running = true
      self.lp_state = "loaded"
      self.last_frame_ms = nil
      self.entry_ms = []
      self.restore_config()
      return true
    end

    # RX inversion: write the configured flag to LP RAM; the LP core sets the
    # LP UART's rxd_inv bit on its next loop pass (also after a re-init of
    # the UART). Without a setting in the JSON file, LP RAM's value is kept.
    def apply_invert()
      if !self.lp_running return end
      if self.uart_invert == nil
        self.uart_invert = (self.get_int(self.INVERT_ADDR) & 1) != 0
      end
      self.set_int(self.uart_invert ? 1 : 0, self.INVERT_ADDR)
    end

    # Change the RX inversion at runtime and save it. The table, the values
    # and the history ring stay; the parser resyncs on the next telegram.
    def set_invert(v)
      if type(v) == 'string'
        import string
        var l = string.tolower(v)
        if l == "1" || l == "on" || l == "true" v = true
        elif l == "0" || l == "off" || l == "false" v = false
        else return f"invert: expected 0/1/on/off/true/false, got '{v}'"
        end
      elif type(v) == 'int'
        v = v != 0
      elif type(v) != 'bool'
        return "invert: expected a boolean"
      end
      if !self.lp_running return "LP core is not running" end
      self.uart_invert = v
      self.set_int(v ? 1 : 0, self.INVERT_ADDR)
      return self.save_config(nil)
    end

    # rxd_inv as the LP core last read it from the LP UART (nil: not yet)
    def invert_hw()
      if !self.lp_running return nil end
      var s = self.get_int(self.INV_STATE_ADDR)
      return (s & 0x100) ? (s & 1) != 0 : nil
    end

    # Explicit reload (UI/command): restarts the LP program and resets its RAM
    def reload_lp()
      self.start_note = "reload requested"
      var ok = self.start_lp()
      self.apply_invert()
      self.attach_ms = tasmota.millis()
      self.last_fc = self.get_frame_count()
      if ok
        self.lt_ref = [tasmota.millis(), self.lt_now()]
        self.lt_rate = nil
        self.hist_start("reload")
      end
      return ok
    end

    # True if LP RAM holds exactly this binary's code (= it was loaded before
    # and the LP domain kept its RAM, e.g. across an HP software restart)
    def lp_binary_present()
      import ULP
      if ULP.get_mem(self.VERSION_ADDR) != self.LP_VERSION return false end
      var code = self.get_code()
      if code.size() < self.CODE_WORDS * 4 return false end
      for i:0..self.CODE_WORDS-1
        if ULP.get_mem(i) != code.geti(i * 4, 4) return false end
      end
      return true
    end

    def num_configs()
      return self.OBIS_CONFIGS_WORDS / self.OBIS_CONFIG_WORDS
    end

    # Highest index that may be written. The LP scan is bounded (8fe2891),
    # so all entries can be used.
    def max_writable_index()
      return self.num_configs() - 1
    end

    def check_index(index, max_index)
      if type(index) != 'int' || index < 0 || index > max_index
        raise "value_error", f"index {index} out of range 0..{max_index}"
      end
    end

    #####################################################################
    # OBIS helpers
    #####################################################################

    # Parse an OBIS code: 12 hex chars ("0100010800ff"), "1-0:1.8.0*255",
    # "1-0:1.8.0" or "1.8.0" (A=1, B=0, F=255 assumed).
    # Returns lowercase hex or nil.
    static def parse_obis(s)
      import string
      if type(s) != 'string' return nil end
      s = string.tolower(string.tr(s, " ", ""))
      if size(s) == 12
        var ok = true
        for i:0..11
          if string.find("0123456789abcdef", s[i]) < 0 ok = false end
        end
        if ok return s end
      end
      var a = "1", b = "0", f = "255"
      var rest = s
      var p = string.find(rest, ":")
      if p >= 0
        if p == 0 return nil end
        var ab = string.split(rest[0..p-1], "-")
        if size(ab) != 2 return nil end
        a = ab[0]
        b = ab[1]
        rest = rest[p+1..]
      end
      p = string.find(rest, "*")
      if p < 0 p = string.find(rest, "&") end
      if p >= 0
        if p == 0 return nil end
        f = rest[p+1..]
        rest = rest[0..p-1]
      end
      var cde = string.split(rest, ".")
      if size(cde) != 3 return nil end
      var out = ""
      for xs:[a, b, cde[0], cde[1], cde[2], f]
        if size(xs) == 0 || size(xs) > 3 return nil end
        for i:0..size(xs)-1
          if string.find("0123456789", xs[i]) < 0 return nil end
        end
        var n = int(xs)
        if n > 255 return nil end
        out += format("%02x", n)
      end
      return out
    end

    # "0100010800ff" -> "1-0:1.8.0*255"
    static def obis_text(hex)
      var b = bytes(hex)
      return f"{b[0]}-{b[1]}:{b[2]}.{b[3]}.{b[4]}*{b[5]}"
    end

    # "0100010800ff" -> "1.8.0" for A=1,B=0,F=255, else the full form
    static def obis_short(hex)
      var b = bytes(hex)
      if b[0] == 1 && b[1] == 0 && b[5] == 255
        return f"{b[2]}.{b[3]}.{b[4]}"
      end
      return lp_uart_sml_class.obis_text(hex)
    end

    static def preset_for(hex)
      for p:lp_uart_sml_class.PRESETS
        if p[0] == hex return p end
      end
      return nil
    end

    # Default name: the preset's, else e.g. "OBIS_1_8_0"
    static def default_name(hex)
      import string
      var p = lp_uart_sml_class.preset_for(hex)
      if p != nil return p[1] end
      return "OBIS_" + string.tr(lp_uart_sml_class.obis_short(hex), ".-:*", "____")
    end

    static def unit_symbol(unit)
      var u = lp_uart_sml_class.UNITS.find(unit)
      if u != nil return u[0] end
      return ""
    end

    #####################################################################
    # LP table access
    #####################################################################

    def get_obis_configs()
      var obis_configs_list = []
      for i:0..(self.num_configs()-1)
        obis_configs_list.push(self.get_obis_config(i))
      end
      return obis_configs_list
    end

    def get_obis_config(index)
      self.check_index(index, self.num_configs() - 1)
      var addr = self.OBIS_CONFIGS_ADDR + index * self.OBIS_CONFIG_WORDS
      var obis_config_bytes = bytes(-8)
      obis_config_bytes.seti(0, self.get_int(addr), 4)
      obis_config_bytes.seti(4, self.get_int(addr + 1), 4)
      var obis_config = {}
      obis_config["index"] = index
      obis_config["obis"] = obis_config_bytes[0..5].tohex()
      obis_config["unit"] = obis_config_bytes.get(6, 1)
      obis_config["scaler"] = obis_config_bytes.geti(7, 1)    # signed
      return obis_config
    end

    def clear_obis_config(index)
      self.check_index(index, self.num_configs() - 1)
      var addr = self.OBIS_CONFIGS_ADDR + index * self.OBIS_CONFIG_WORDS
      # unit lives in the second word: clear it first so the LP core stops
      # matching this entry before the OBIS bytes change
      self.set_int(0, addr + 1)
      self.set_int(0, addr)
    end

    # Set one OBIS table entry (low level: LP RAM only, not saved).
    # obis: 12 hex chars ("0100010800ff") or "1-0:1.8.0*255",
    # unit: DLMS unit code 1..255 (0 disables the entry and every entry after
    # it), scaler: -128..127
    def set_obis_config(index, obis, unit, scaler)
      self.check_index(index, self.max_writable_index())
      var hex = self.parse_obis(obis)
      if hex == nil
        raise "value_error", "obis must be 12 hex characters or A-B:C.D.E*F"
      end
      if type(unit) != 'int' || unit < 0 || unit > 255
        raise "value_error", "unit must be 0..255"
      end
      if type(scaler) != 'int' || scaler < -128 || scaler > 127
        raise "value_error", "scaler must be -128..127"
      end
      var obis_config = bytes(hex) + bytes("0000")
      obis_config.set(6, unit, 1)
      obis_config.seti(7, scaler, 1)
      var addr = self.OBIS_CONFIGS_ADDR + index * self.OBIS_CONFIG_WORDS
      # disable the entry while it is rewritten (avoids a half-old match)
      self.set_int(0, addr + 1)
      self.set_int(obis_config.geti(0, 4), addr)
      self.set_int(obis_config.geti(4, 4), addr + 1)
      return self.get_obis_config(index)
    end

    # Raw value of entry `index`: [lo, hi, meter scaler]; value = (hi:lo) x 10^scaler
    def get_obis_raw(index)
      self.check_index(index, self.num_configs() - 1)
      var a = self.OBIS_RAW_ADDR + index * 2
      return [self.get_int(a), self.get_int(a + 1), self.meter_scaler(index)]
    end

    # Scaled value as a real (Berry reals are 32-bit floats: for display only,
    # use value_str() for the exact value)
    def get_obis_value(index)
      var r = self.get_obis_raw(index)
      return real(self.dec64(r[0], r[1], r[2]))
    end

    # Exact scaled value as a decimal string, e.g. "523767.69"
    def value_str(index)
      var r = self.get_obis_raw(index)
      return self.dec64(r[0], r[1], r[2])
    end

    # Exact decimal of the int64 (hi:lo) x 10^scaler, with Berry's 32-bit ints:
    # 16-bit limbs, divided by 10 digit by digit
    static def dec64(lo, hi, scaler)
      var l = [lo & 0xffff, (lo >> 16) & 0xffff, hi & 0xffff, (hi >> 16) & 0xffff]
      var neg = hi < 0
      if neg
        var c = 1
        for i:0..3
          var v = (~l[i] & 0xffff) + c
          l[i] = v & 0xffff
          c = v >> 16
        end
      end
      var d = ""
      while true
        var r = 0
        var nz = false
        var i = 3
        while i >= 0
          var cur = (r << 16) | l[i]
          l[i] = cur / 10
          r = cur % 10
          if l[i] != 0 nz = true end
          i -= 1
        end
        d = str(r) + d
        if !nz break end
      end
      if scaler == nil scaler = 0 end
      if scaler > 0 && d != "0"
        for i:1..scaler d += "0" end
      elif scaler < 0
        var n = -scaler
        while size(d) <= n d = "0" + d end
        d = d[0..size(d)-n-1] + "." + d[size(d)-n..]
      end
      return neg ? "-" + d : d
    end

    # Write raw value + meter scaler of entry `index` (moving values in write_table)
    def set_obis_raw(index, r)
      var a = self.OBIS_RAW_ADDR + index * 2
      self.set_int(r[0], a)
      self.set_int(r[1], a + 1)
      var w = self.get_int(self.SCALERS_ADDR + index / 4)
      var b = bytes(-4)
      b.seti(0, w, 4)
      b.seti(index % 4, r[2], 1)
      self.set_int(b.geti(0, 4), self.SCALERS_ADDR + index / 4)
    end

    def get_obis_values()
      var obis_values_list = []
      for i:0..(self.num_configs()-1)
        var obis_config = self.get_obis_config(i)
        var r = self.get_obis_raw(i)
        obis_config["value"] = self.dec64(r[0], r[1], r[2])
        obis_config["raw"] = self.dec64(r[0], r[1], 0)
        obis_config["meter_scaler"] = r[2]
        obis_values_list.push(obis_config)
      end
      return obis_values_list
    end

    def get_unexpected_count()
      return self.get_int(self.UNEXPECTED_COUNT_ADDR)
    end

    def get_frame_count()
      if !self.lp_running return 0 end
      return self.get_int(self.FRAME_COUNT_ADDR)
    end

    #####################################################################
    # Table with names (what the UI and the JSON file use)
    #####################################################################

    # Active entries: the LP core scans up to the first entry with unit 0.
    # Each: {"index","obis","name","unit","scaler"}
    def get_table()
      import string
      var t = []
      if !self.lp_running return t end
      for i:0..self.num_configs()-1
        var c = self.get_obis_config(i)
        if c["unit"] == 0 break end
        var hex = string.tolower(c["obis"])
        var name = self.names.find(hex)
        if name == nil name = self.default_name(hex) end
        t.push({"index": i, "obis": hex, "name": name, "unit": c["unit"], "scaler": c["scaler"], "hist": self.hist_mode(i)})
      end
      return t
    end

    static def to_int(v)
      import string
      if type(v) == 'real' return int(v) end
      if type(v) == 'string'
        var s = string.tr(v, " ", "")
        if size(s) == 0 return nil end
        for i:0..size(s)-1
          if string.find("-0123456789", s[i]) < 0 return nil end
        end
        return int(s)
      end
      return v
    end

    # Check a table (list of maps). Returns [normalized entries, errors]
    def validate_table(entries)
      import string
      var errors = []
      var out = []
      if !isinstance(entries, list)
        return [out, ["table must be a list"]]
      end
      if size(entries) > self.num_configs()
        errors.push(f"table full: {size(entries)} entries, only {self.num_configs()} slots")
      end
      var seen_obis = {}
      var seen_names = {}
      var row = 0
      for e:entries
        row += 1
        if !isinstance(e, map)
          errors.push(f"row {row}: not an object")
          continue
        end
        var hex = self.parse_obis(e.find("obis"))
        if hex == nil
          errors.push(f"row {row}: OBIS '{e.find('obis')}' is not valid (use 1-0:1.8.0*255, 1.8.0 or 0100010800ff)")
          continue
        end
        if seen_obis.contains(hex)
          errors.push(f"row {row}: OBIS {self.obis_text(hex)} is already in row {seen_obis[hex]}")
        end
        seen_obis[hex] = row
        var unit = self.to_int(e.find("unit"))
        if type(unit) != 'int' || unit < 1 || unit > 255
          errors.push(f"row {row}: unit must be a DLMS unit code 1..255")
        end
        var scaler = self.to_int(e.find("scaler", 0))
        if type(scaler) != 'int' || scaler < -9 || scaler > 9
          errors.push(f"row {row}: scaler must be -9..9")
        end
        var hm = e.find("hist", "auto")
        if hm == nil || hm == "" hm = "auto" end
        if self.HIST_MODES.find(hm) == nil
          errors.push(f"row {row}: history mode '{hm}' must be one of auto, off, counter, profile")
          hm = "auto"
        end
        var name = e.find("name")
        if name == nil || name == "" name = self.default_name(hex) end
        name = str(name)
        var name_ok = size(name) >= 1 && size(name) <= 24
        for i:0..size(name)-1
          if string.find("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_", name[i]) < 0
            name_ok = false
          end
        end
        if !name_ok
          errors.push(f"row {row}: name '{name}' must be 1..24 letters, digits or _")
        elif seen_names.contains(name)
          errors.push(f"row {row}: name '{name}' is already used in row {seen_names[name]}")
        end
        seen_names[name] = row
        out.push({"obis": hex, "name": name, "unit": unit, "scaler": scaler, "hist": hm})
      end
      return [out, errors]
    end

    # Write a validated table to LP RAM. Values of codes that stay in the
    # table move with them, so the UI shows no 0 until the next telegram.
    def write_table(entries)
      var old = {}
      var old_ms = {}
      for c:self.get_table()
        old[c["obis"]] = self.get_obis_raw(c["index"])
        old_ms[c["obis"]] = self.entry_ms_at(c["index"])
      end
      var n = self.num_configs()
      # slot 0 unit = 0 stops the LP scan, so the table is never seen half-written
      self.set_int(0, self.OBIS_CONFIGS_ADDR + 1)
      var i = n - 1
      while i >= 0
        if i < size(entries)
          var e = entries[i]
          if i > 0
            self.set_obis_config(i, e["obis"], e["unit"], e["scaler"])
          end
          var v = old.find(e["obis"])
          self.set_obis_raw(i, v != nil ? v : [0, 0, 0])
        else
          self.clear_obis_config(i)
          self.set_obis_raw(i, [0, 0, 0])
        end
        i -= 1
      end
      if size(entries) > 0
        var e = entries[0]
        self.set_obis_config(0, e["obis"], e["unit"], e["scaler"])   # enables the table again
      end
      # history modes, one byte per entry (used at the next ring start)
      var m = bytes(-12)
      for k:0..size(entries)-1
        m[k] = self.HIST_MODES.find(entries[k].find("hist", "auto"))
      end
      for k:0..2 self.set_int(m.geti(k * 4, 4), self.HIST_MODE_ADDR + k) end
      self.names = {}
      self.entry_ms = []
      for e:entries
        self.names[e["obis"]] = e["name"]
        self.entry_ms.push(old_ms.find(e["obis"]))
      end
    end

    # History mode name of table entry i (from LP RAM)
    def hist_mode(i)
      var w = self.get_int(self.HIST_MODE_ADDR + i / 4)
      var b = bytes(-4)
      b.seti(0, w, 4)
      var m = b[i % 4]
      return m < size(self.HIST_MODES) ? self.HIST_MODES[m] : "off"
    end

    # "counter", "profile" or "off" for a mode and a DLMS unit (same rule as mode_of() in main.c)
    static def effective_mode(mode, unit)
      if mode != "auto" return mode end
      if [30, 32, 31].find(unit) != nil return "counter" end
      if [27, 29, 28, 35, 33, 44].find(unit) != nil return "profile" end
      return "off"
    end

    # Validate, write to LP RAM (live) and save the JSON file.
    # Returns the errors (empty list = ok)
    def set_table(entries, persist)
      if !self.lp_running return ["LP core is not running"] end
      var r = self.validate_table(entries)
      if size(r[1]) > 0 return r[1] end
      self.write_table(r[0])
      if persist == nil || persist
        var err = self.save_config(r[0])
        if err != nil return [err] end
        self.config_source = self.CONFIG_FILE + " (saved)"
      end
      if self.hist_restart_needed() self.hist_start("table or history modes changed") end
      return []
    end

    def save_config(entries)
      import json
      var t = []
      if entries == nil entries = self.get_table() end
      for e:entries
        t.push({"obis": e["obis"], "name": e["name"], "unit": e["unit"], "scaler": e["scaler"], "hist": e.find("hist", "auto")})
      end
      try
        var f = open(self.CONFIG_FILE, "w")
        f.write(json.dump({"version": 2, "table": t, "hist": {"interval": self.hist_interval, "wake": self.hist_wake},
                           "uart": {"invert": self.uart_invert ? true : false}}))
        f.close()
      except .. as e, m
        return f"saving {self.CONFIG_FILE} failed: {m}"
      end
      return nil
    end

    # Read and check the JSON file. Returns [entries or nil, error text]
    def read_config()
      import json
      import path
      if !path.exists(self.CONFIG_FILE) return [nil, "no file"] end
      var s
      try
        var f = open(self.CONFIG_FILE, "r")
        s = f.read()
        f.close()
      except .. as e, m
        return [nil, f"read error: {m}"]
      end
      var j = json.load(s)
      if !isinstance(j, map) || !isinstance(j.find("table"), list)
        return [nil, "invalid JSON"]
      end
      # optional: LP UART settings (files without it keep LP RAM's invert flag)
      var u = j.find("uart")
      if isinstance(u, map) && u.contains("invert")
        self.uart_invert = u["invert"] ? true : false
      end
      var r = self.validate_table(j["table"])
      if size(r[1]) > 0 return [nil, r[1][0]] end
      # version 2: history settings (version 1 files keep the defaults)
      var h = j.find("hist")
      if isinstance(h, map)
        var e = self.check_hist_cfg(h.find("interval", self.DEFAULT_INTERVAL), h.find("wake", self.DEFAULT_WAKE))
        if e == nil
          self.hist_interval = int(h.find("interval", self.DEFAULT_INTERVAL))
          self.hist_wake = int(h.find("wake", self.DEFAULT_WAKE))
        end
      end
      return [r[0], nil]
    end

    # After a fresh load: table from the file, else the binary's defaults
    def restore_config()
      var r = self.read_config()
      if r[0] != nil
        self.write_table(r[0])
        self.config_source = self.CONFIG_FILE + " (restored after load)"
      else
        self.names = {}
        self.config_source = f"binary defaults ({self.CONFIG_FILE}: {r[1]})"
      end
    end

    # After attaching: the table is in LP RAM, only the names come from the file
    def load_names()
      var r = self.read_config()
      self.names = {}
      if r[0] != nil
        for e:r[0] self.names[e["obis"]] = e["name"] end
      end
    end

    #####################################################################
    # Live state
    #####################################################################

    def every_second()
      if !self.lp_running return end
      var now = tasmota.millis()
      var fc = self.get_frame_count()
      if fc != self.last_fc
        self.last_fc = fc
        self.last_frame_ms = now
        # entries that were in this telegram
        var mask = self.get_int(self.SEEN_MASK_ADDR)
        while size(self.entry_ms) < self.num_configs() self.entry_ms.push(nil) end
        for i:0..self.num_configs()-1
          if mask & (1 << i) self.entry_ms[i] = now end
        end
      end
      var hb = self.get_int(self.HEARTBEAT_ADDR)
      self.hb_rate = hb - self.last_hb
      self.last_hb = hb
      if self.hist_deferred != nil self.hist_start(self.hist_deferred) end
      self.hist_start_done()
      self.hist_calibrate()
      self.hist_auto_drain()
    end

    #####################################################################
    # History ring: start, LP timer calibration, status
    #####################################################################

    def hget(w) return self.get_int(self.HIST_ADDR + w) end
    def hset(v, w) self.set_int(v, self.HIST_ADDR + w) end
    def lt_now() return self.hget(self.H_NOW) end

    # Columns the ring should have for the current table: [[obis hex, "counter"|"profile"], ...]
    def hist_layout()
      var l = []
      for e:self.get_table()
        var m = self.effective_mode(e["hist"], e["unit"])
        if m != "off" && size(l) < self.HIST_COLS l.push([e["obis"], m]) end
      end
      return l
    end

    # Columns the running ring has (set by the LP core at START)
    def hist_cols()
      import string
      var g = self.hget(self.H_GEOM)
      var nc = (g >> 24) & 0xff
      var cols = []
      for c:0..nc-1
        var a = self.H_COLS + c * self.HIST_COL_WORDS
        var b = bytes(-8)
        b.seti(0, self.hget(a), 4)
        b.seti(4, self.hget(a + 1), 4)
        cols.push({"obis": string.tolower(b[0..5].tohex()), "mode": b[6] == 2 ? "counter" : "profile", "scaler": b.geti(7, 1),
                   "base": [self.hget(a + 2), self.hget(a + 3)]})
      end
      return cols
    end

    def hist_running()
      return self.lp_running && self.hget(self.H_MAGIC) == self.HIST_MAGIC && (self.hget(self.H_FLAGS) & 1)
    end

    # True if the ring isn't running or doesn't match the table, the modes or the interval
    def hist_restart_needed()
      import string
      if !self.lp_running return false end
      var want = self.hist_layout()
      if size(want) == 0 return self.hist_running() end      # nothing to record: stop it
      if !self.hist_running() return true end
      if self.hget(self.H_IV_S) != self.hist_interval return true end
      var have = self.hist_cols()
      if size(have) != size(want) return true end
      for i:0..size(want)-1
        if string.tolower(have[i]["obis"]) != want[i][0] || have[i]["mode"] != want[i][1] return true end
      end
      return false
    end

    # LP time units per second. Best: NTP over the span since the calibration
    # point kept in LP RAM (survives HP restarts and sleep); else measured in
    # this session; else nominal.
    def lt_per_s()
      var utc = tasmota.rtc()["utc"]
      var cu = self.hget(self.H_CAL_UTC)
      if utc > 1600000000 && cu > 1600000000 && utc - cu >= 600
        var r = real(self.lt_now() - self.hget(self.H_CAL_LT)) / (utc - cu)
        if r > self.LT_NOMINAL / 2 && r < self.LT_NOMINAL * 2 return r end
      end
      if self.lt_rate != nil return self.lt_rate end
      return self.LT_NOMINAL
    end

    # Called every second: in-session rate, the NTP calibration point, interval_lt
    def hist_calibrate()
      # the reference for the in-session rate needs the LP core running (its LP
      # time is 0 until its first wake-up after a load)
      if self.lt_ref == nil || self.lt_ref[1] == 0
        if !self.lp_running || self.lt_now() == 0 return end
        self.lt_ref = [tasmota.millis(), self.lt_now()]
        return
      end
      var ms = tasmota.millis()
      var dms = ms - self.lt_ref[0]
      if dms >= 30000
        var r = real(self.lt_now() - self.lt_ref[1]) * 1000.0 / dms
        if r > self.LT_NOMINAL / 2 && r < self.LT_NOMINAL * 2 self.lt_rate = r end
      end
      var utc = tasmota.rtc()["utc"]
      if utc < 1600000000 return end
      var cu = self.hget(self.H_CAL_UTC)
      var bad = cu < 1600000000 || cu > utc || self.hget(self.H_CAL_LT) == 0
      if !bad && utc - cu >= 600
        var r = real(self.lt_now() - self.hget(self.H_CAL_LT)) / (utc - cu)
        bad = r <= self.LT_NOMINAL / 2 || r >= self.LT_NOMINAL * 2
      end
      if bad
        self.hset(utc, self.H_CAL_UTC)
        self.hset(self.lt_now(), self.H_CAL_LT)
      end
      # keep the interval at hist_interval seconds as the rate estimate improves,
      # and its end on the UTC grid (multiples of the interval)
      if self.hist_running() && (utc % 60) == 0
        var rate = self.lt_per_s()
        var want = int(self.hist_interval * rate + 0.5)
        var cur = self.hget(self.H_IV_LT)
        if want > 0 && (want - cur > cur / 500 || cur - want > cur / 500)
          self.hset(want, self.H_IV_LT)
        end
        var iv = self.hget(self.H_IV_S)
        var now = self.lt_now()
        if iv > 0 && self.hget(self.H_FIRST) == 0
          var nx = utc + int((self.hget(self.H_NEXT) - now) / rate + 0.5)    # next end, UTC
          var target = ((nx + iv / 2) / iv) * iv
          if target - utc > iv target = ((utc + 3 + iv - 1) / iv) * iv end   # too far out: the next grid point
          var err = nx - target
          if (err >= 2 || err <= -2) && target - utc >= 3
            self.hset(now + int((target - utc) * rate + 0.5), self.H_FIRST)
            self.hist_aligns = self.hist_aligns == nil ? 1 : self.hist_aligns + 1
          end
        end
      end
    end

    # (Re)start the ring with the current table and modes. Unread records are lost.
    def hist_start(why)
      if !self.lp_running return false end
      # right after ULP.run the LP core only starts with its first wake-up
      # (ULP.wake_period, 5 s) and its LP time isn't known yet: start the ring
      # from every_second() once it runs
      var hb = self.get_int(self.HEARTBEAT_ADDR)
      tasmota.delay(1)
      if self.get_int(self.HEARTBEAT_ADDR) == hb
        self.hist_deferred = why
        self.hist_note = "waiting for the LP core"
        return true
      end
      self.hist_deferred = nil
      var rate = self.lt_per_s()
      var iv = self.hist_interval
      self.hset(int(iv * rate + 0.5), self.H_IV_LT)
      self.hset(iv, self.H_IV_S)
      self.hset(0, self.H_WAKE_AT)
      self.hset(0, self.H_FIRST)
      var cmd = size(self.hist_layout()) > 0 ? 1 : 2
      self.hset(cmd, self.H_CMD)
      self.hist_pending = [why, cmd, iv, tasmota.millis()]
      var n = 0
      while self.hget(self.H_CMD) != 0 && n < 50
        tasmota.delay(2)
        n += 1
      end
      self.hist_note = "waiting for the LP core"
      self.hist_start_done()
      return true
    end

    # The LP core took the start/stop command: finish hist_start()
    def hist_start_done()
      var p = self.hist_pending
      if p == nil || self.hget(self.H_CMD) != 0
        if p != nil && tasmota.millis() - p[3] > 15000
          self.hist_note = "the LP core did not take the start command"
          self.hist_pending = nil
        end
        return
      end
      self.hist_pending = nil
      # first interval ends on a multiple of the interval in UTC (e.g. :00, :15, ...);
      # written after the START, which would override it
      var utc = tasmota.rtc()["utc"]
      if p[1] == 1 && utc > 1600000000
        var iv = p[2]
        var left = iv - utc % iv
        if left < 10 left += iv end
        var first = (self.lt_now() + int(left * self.lt_per_s())) & 0xffffffff
        self.hset(first == 0 ? 1 : first, self.H_FIRST)
      end
      self.set_wake_at()
      self.hist_note = p[0]
      var what = p[1] == 1 ? "started" : "stopped"
      print(f"LPSML: history {what} ({p[0]}), interval {p[2]} s")
    end

    def hist_geom()
      var g = self.hget(self.H_GEOM)
      return {"slots": g & 0xffff, "rec_bytes": (g >> 16) & 0xff, "cols": (g >> 24) & 0xff}
    end

    def set_wake_at()
      var cap = self.hist_geom()["slots"] - 1
      var at = self.hist_wake > 0 ? (cap * self.hist_wake + 99) / 100 : 0
      if at > cap at = cap end
      self.hset(at, self.H_WAKE_AT)
    end

    static def check_hist_cfg(interval, wake)
      if type(interval) != 'int' || interval < 10 || interval > 86400 return "interval must be 10..86400 s" end
      if type(wake) != 'int' || wake < 0 || wake > 100 return "wake must be 0 (off) .. 100 %" end
      return nil
    end

    # Change interval/wake level, save them; a new interval restarts the ring
    def set_hist_cfg(interval, wake)
      if interval == nil interval = self.hist_interval end
      if wake == nil wake = self.hist_wake end
      var e = self.check_hist_cfg(interval, wake)
      if e != nil return e end
      self.hist_interval = interval
      self.hist_wake = wake
      e = self.save_config(nil)
      if e != nil return e end
      if self.hist_restart_needed()
        self.hist_start("interval changed")
      else
        self.set_wake_at()
      end
      return nil
    end

    # Unread records: [oldest seq, count]
    def hist_unread()
      var w = self.hget(self.H_WRITE)
      var oldest = self.hget(self.H_READ)
      var drop = self.hget(self.H_DROP)
      if drop - oldest > 0 oldest = drop end
      return [oldest, w - oldest]
    end

    def hist_status()
      if !self.lp_running || self.hget(self.H_MAGIC) != self.HIST_MAGIC return {"running": false} end
      var g = self.hist_geom()
      var u = self.hist_unread()
      var cap = g["slots"] - 1
      var cols = []
      for c:self.hist_cols()
        var n = self.names.find(c["obis"])
        cols.push({"name": n != nil ? n : self.default_name(c["obis"]), "obis": c["obis"], "mode": c["mode"], "scaler": c["scaler"]})
      end
      var rate = self.lt_per_s()
      var next = self.hget(self.H_NEXT) - self.lt_now()
      # oldest/newest unread record: only their 6-byte headers are read
      var span = [nil, nil]
      if u[1] > 0 && g["slots"] > 1
        var c = self.ts_ctx()
        var k = 0
        for seq:[u[0], u[0] + u[1] - 1]
          var off = (seq % g["slots"]) * g["rec_bytes"]
          var b = self.read_words(self.HIST_ADDR + self.H_DATA + off / 4, 3)
          var o = off % 4
          span[k] = self.rec_ts(c, seq, b[o + 1], b.get(o + 2, 4))[0]
          k += 1
        end
      end
      return {"oldest": span[0], "newest": span[1], "last_drain": self.last_drain, "aligns": self.hist_aligns, "running": self.hist_running() ? true : false, "interval": self.hget(self.H_IV_S), "wake_pct": self.hist_wake,
              "wake_at": self.hget(self.H_WAKE_AT), "wakes": self.hget(self.H_WAKES),
              "records": u[1], "cap": cap, "fill": cap > 0 ? u[1] * 100 / cap : 0,
              "written": self.hget(self.H_WRITE), "overflows": self.hget(self.H_OVF), "epoch": self.hget(self.H_EPOCH),
              "rec_bytes": g["rec_bytes"], "cols": cols, "next_s": int(next / rate),
              "lt_rate": rate, "time": (self.get_int(self.SEC_FLAGS_ADDR) & 1) ? "secIndex" : "LP timer",
              "note": self.hist_note}
    end

    #####################################################################
    # History drain: decode records, timestamps, JSON, MQTT
    #####################################################################

    def read_words(w, n)
      var b = bytes(-4 * n)
      for i:0..n-1 b.seti(i * 4, self.get_int(w + i), 4) end
      return b
    end

    # Time context for the timestamps of this drain. "grid": the intervals end
    # on UTC multiples of the interval (the ring started with NTP): the next
    # interval end is within 5 % of one
    def ts_ctx()
      var utc = tasmota.rtc()["utc"]
      var c = {"utc": utc > 1600000000 ? utc : nil, "now": self.lt_now(), "rate": self.lt_per_s(),
              "sec_ok": (self.get_int(self.SEC_FLAGS_ADDR) & 2) != 0, "sec": self.get_int(self.SEC_INDEX_ADDR),
              "sec_lt": self.get_int(self.SEC_LT_ADDR), "next": self.hget(self.H_NEXT),
              "iv_lt": self.hget(self.H_IV_LT), "iv": self.hget(self.H_IV_S), "w": self.hget(self.H_WRITE), "grid": false}
      if c["utc"] != nil && c["iv"] > 0
        var nx = utc + int((c["next"] - c["now"]) / c["rate"] + 0.5)
        var m = nx % c["iv"]
        if m > c["iv"] / 2 m -= c["iv"] end
        c["grid"] = (m < 0 ? -m : m) * 20 <= c["iv"]
      end
      return c
    end

    # UTC of a record's interval end and how it was found: [ts, "sec"|"lp"|"est"],
    # ts nil without NTP. sec: the secIndex of the interval's last telegram,
    # mapped through the last secIndex and its LP time; lp: the LP time at the
    # interval end; est: from the schedule (secIndex implausible, e.g. another
    # meter's). On the UTC grid, sec rounds up (less iv/20) and lp/est to the nearest end.
    static def rec_ts(c, seq, fl, t)
      if c["utc"] == nil return [nil, (fl & 1) ? "sec" : "lp"] end
      var utc = c["utc"]
      var rate = c["rate"]
      var iv = c["iv"]
      var ts = nil
      var src = "lp"
      if fl & 1
        if c["sec_ok"]
          ts = utc - int((c["now"] - c["sec_lt"]) / rate + 0.5) - (c["sec"] - t)
          var oldest = utc - (c["w"] - seq + 2) * iv * 2 - 60
          if ts > utc + 5 || ts < oldest ts = nil end
          # the LP core closes an interval up to a few s after the grid point
          # (LP clock calibration), so the last telegram may be just past it:
          # round up, but with the grid tolerance (iv/20, see ts_ctx)
          if ts != nil && c["grid"] ts = ((ts - iv / 20 + iv - 1) / iv) * iv end
          src = "sec"
        end
        if ts == nil
          var end_lt = c["next"] - (c["w"] - seq) * c["iv_lt"]
          ts = utc - int((c["now"] - end_lt) / rate + 0.5)
          src = "est"
        else
          return [ts, src]
        end
      else
        ts = utc - int((c["now"] - t) / rate + 0.5)
      end
      if c["grid"] ts = ((ts + iv / 2) / iv) * iv end
      return [ts, src]
    end

    # Decode up to max_n unread records (oldest first) without advancing.
    # Each: {"seq","fl","t","ts","src","v":[per column: counter [abs str|nil, delta str|nil],
    # profile [mean, min, max] strs|nil], "x": raw per column (counter: int32 delta to the
    # base, profile: [mean, min, max])}; "ref": x of the record before the first (nil if gone)
    def hist_read(max_n)
      var out = {"recs": [], "cols": [], "left": 0, "next": nil}
      if !self.lp_running || self.hget(self.H_MAGIC) != self.HIST_MAGIC return out end
      var g = self.hist_geom()
      var slots = g["slots"]
      var rb = g["rec_bytes"]
      if slots < 2 return out end
      var cols = self.hist_cols()
      var units = {}
      for e:self.get_table() units[e["obis"]] = e["unit"] end
      for c:cols
        var n = self.names.find(c["obis"])
        c["name"] = n != nil ? n : self.default_name(c["obis"])
        c["unit"] = units.find(c["obis"], 0)
      end
      out["cols"] = cols
      var u = self.hist_unread()
      var oldest = u[0]
      var n = u[1]
      if max_n != nil && n > max_n n = max_n end
      out["left"] = u[1] - n
      out["next"] = oldest + n
      if n <= 0 return out end
      var c = self.ts_ctx()
      var data = self.read_words(self.HIST_ADDR + self.H_DATA, (slots * rb + 3) / 4)
      var w2 = self.hget(self.H_WRITE)                 # records <= w2 - slots may be torn
      var prev = nil                                     # counter deltas of the record before
      if oldest == 0
        prev = []
        for col:cols prev.push(0) end                   # interval 0 starts at the base
      elif oldest - 1 > w2 - slots
        var r = self.decode_rec(data, oldest - 1, slots, rb, cols)
        if r != nil prev = r[1] end
      end
      out["ref"] = prev
      for s:oldest..oldest+n-1
        var r = (s > w2 - slots) ? self.decode_rec(data, s, slots, rb, cols) : nil
        if r == nil
          prev = nil
          continue
        end
        var vals = []
        for k:0..size(cols)-1
          var col = cols[k]
          var x = r[1][k]
          if col["mode"] == "counter"
            if x == nil
              vals.push(nil)
            else
              # absolute = base + delta (int64), per-interval = delta - previous delta
              var abs = self.add64(col["base"][0], col["base"][1], x)
              var d = (prev != nil && prev[k] != nil) ? self.dec64(x - prev[k], (x - prev[k]) < 0 ? -1 : 0, col["scaler"]) : nil
              vals.push([self.dec64(abs[0], abs[1], col["scaler"]), d])
            end
          else
            vals.push(x == nil ? nil : [self.dec64(x[0], x[0] < 0 ? -1 : 0, col["scaler"]),
                                        self.dec64(x[1], x[1] < 0 ? -1 : 0, col["scaler"]),
                                        self.dec64(x[2], x[2] < 0 ? -1 : 0, col["scaler"])])
          end
        end
        var ts = self.rec_ts(c, s, r[0][0], r[0][1])
        out["recs"].push({"seq": s, "fl": r[0][0], "t": r[0][1], "ts": ts[0], "src": ts[1], "v": vals, "x": r[1]})
        prev = r[1]
      end
      return out
    end

    # One record: [[flags, t], [per column: counter int|nil, profile [mean,min,max]|nil]],
    # nil if the slot holds another seq (overwritten)
    def decode_rec(data, seq, slots, rb, cols)
      var off = (seq % slots) * rb
      if data[off] != (seq & 0xff) return nil end
      var fl = data[off + 1]
      var t = data.get(off + 2, 4)
      var p = off + self.HIST_REC_HDR
      var v = []
      for col:cols
        if col["mode"] == "counter"
          var x = data.geti(p, 4)
          v.push(x == self.NO_I32 ? nil : x)
          p += 4
        else
          var m = data.geti(p, 2)
          v.push(m == self.NO_I16 ? nil : [m, data.geti(p + 2, 2), data.geti(p + 4, 2)])
          p += 6
        end
      end
      return [[fl, t], v]
    end

    # int64 (hi:lo) + int32 -> [lo, hi]
    static def add64(lo, hi, d)
      var l0 = (lo & 0xffff) + (d & 0xffff)
      var l1 = ((lo >> 16) & 0xffff) + ((d >> 16) & 0xffff) + (l0 >> 16)
      var nlo = (l0 & 0xffff) | ((l1 & 0xffff) << 16)
      return [nlo, hi + (l1 >> 16) + (d < 0 ? -1 : 0)]
    end

    # JSON of one record: {"seq":..,"ts":..,"src":..,"fl":..,"<name>":{"v":..,"d":..}|{"mean":..,"min":..,"max":..}}
    static def rec_json(r, cols)
      var ts = r["ts"] == nil ? "null" : str(r["ts"])
      var p = ['"seq":' + str(r["seq"]), '"ts":' + ts, '"src":"' + r["src"] + '"', '"fl":' + str(r["fl"])]
      if r["ts"] == nil p.push('"t":' + str(r["t"])) end
      for k:0..size(cols)-1
        var x = r["v"][k]
        var n = '"' + cols[k]["name"] + '":'
        if x == nil
          p.push(n + 'null')
        elif cols[k]["mode"] == "counter"
          p.push(n + '{"v":' + x[0] + ',"d":' + (x[1] == nil ? "null" : x[1]) + '}')
        else
          p.push(n + '{"mean":' + x[0] + ',"min":' + x[1] + ',"max":' + x[2] + '}')
        end
      end
      return "{" + p.concat(",") + "}"
    end

    # The records as JSON messages of at most `limit` bytes:
    # {"SML_HIST":{"iv":900,"from":seq,"to":seq,"left":n,"ov":k,"rec":[...]}}
    def hist_json(r, limit)
      var msgs = []
      var len = 0
      var iv = self.hget(self.H_IV_S)
      var ov = self.hget(self.H_OVF)
      var recs = []
      for x:r["recs"] recs.push(self.rec_json(x, r["cols"])) end
      var groups = []
      var g = []
      for i:0..size(recs)-1
        if size(g) > 0 && len + size(recs[i]) + 1 > limit
          groups.push(g)
          g = []
          len = 0
        end
        g.push(i)
        len += size(recs[i]) + 1
      end
      if size(g) > 0 groups.push(g) end
      var left = r["left"]
      for gi:0..size(groups)-1
        var idx = groups[gi]
        var after = left
        for gj:gi+1..size(groups)-1 after += size(groups[gj]) end
        var body = []
        for i:idx body.push(recs[i]) end
        msgs.push('{"SML_HIST":{"iv":' + str(iv) + ',"from":' + str(r["recs"][idx[0]]["seq"]) + ',"to":' + str(r["recs"][idx[-1]]["seq"]) +
                  ',"left":' + str(after) + ',"ov":' + str(ov) + ',"rec":[' + body.concat(",") + ']}}')
      end
      return msgs
    end

    static def mqtt_up()
      try
        import mqtt
        return mqtt.connected()
      except ..
        return false
      end
    end

    # Drain: read up to max_n unread records, publish them (MQTT) or print them
    # (console), advance the read index. Returns {"records","published","messages","json"}
    def hist_drain(max_n)
      var r = self.hist_read(max_n)
      var mq = self.mqtt_up()
      var msgs = self.hist_json(r, mq ? self.MQTT_CHUNK : self.LOG_CHUNK)
      for m:msgs
        if mq
          tasmota.publish_result(m, "SML_HIST")
        else
          print("LPSML: " + m)
        end
      end
      if r["next"] != nil self.hset(r["next"], self.H_READ) end
      # rotate the calibration point: the next drain (e.g. after a day of
      # HP sleep) measures the LP timer over the whole time in between
      var utc = tasmota.rtc()["utc"]
      if utc > 1600000000 && utc - self.hget(self.H_CAL_UTC) >= 3600
        self.hset(utc, self.H_CAL_UTC)
        self.hset(self.lt_now(), self.H_CAL_LT)
      end
      self.drained_w = self.hget(self.H_WRITE)
      self.last_drain = {"utc": utc, "records": size(r["recs"]), "published": mq, "messages": size(msgs)}
      return {"records": size(r["recs"]), "published": mq, "messages": size(msgs), "left": r["left"], "json": msgs}
    end

    # With MQTT up: publish every new record
    def hist_auto_drain()
      if !self.hist_running() || !self.mqtt_up() return end
      var w = self.hget(self.H_WRITE)
      if w == self.drained_w return end
      if self.hist_unread()[1] > 0 self.hist_drain(200) end
      self.drained_w = w
    end

    # seconds since entry `index` was last in a good telegram, or nil
    def entry_ms_at(index)
      return index < size(self.entry_ms) ? self.entry_ms[index] : nil
    end

    def entry_age(index)
      var ms = self.entry_ms_at(index)
      if ms == nil return nil end
      return (tasmota.millis() - ms) / 1000
    end

    # scaler the meter sent for entry `index` in its last telegram
    def meter_scaler(index)
      var w = self.get_int(self.SCALERS_ADDR + index / 4)
      var b = bytes(-4)
      b.seti(0, w, 4)
      return b.geti(index % 4, 1)
    end

    # Learn mode: numeric entries the LP core saw that aren't in the table
    # (or are, with another unit). Each: {"obis","unit","scaler","raw","value"}
    def get_learned()
      import string
      var out = []
      if !self.lp_running return out end
      var valid = self.get_int(self.LEARN_VALID_ADDR)
      var n = self.LEARN_WORDS / self.LEARN_ENTRY_WORDS
      var table = {}
      for c:self.get_table() table[c["obis"]] = c["unit"] end
      for k:0..n-1
        if !(valid & (1 << k)) continue end
        var a = self.LEARN_ADDR + k * self.LEARN_ENTRY_WORDS
        var b = bytes(-8)
        b.seti(0, self.get_int(a), 4)
        b.seti(4, self.get_int(a + 1), 4)
        var unit = b.get(6, 1)
        if unit == 0 continue end
        var hex = string.tolower(b[0..5].tohex())
        var cfg_unit = table.find(hex)
        if cfg_unit == unit continue end          # configured since: not news
        var lo = self.get_int(a + 2)
        var hi = self.get_int(a + 3)
        var scaler = b.geti(7, 1)
        var e = {"obis": hex, "unit": unit, "scaler": scaler, "raw": self.dec64(lo, hi, 0),
                 "value": self.dec64(lo, hi, scaler)}
        if cfg_unit != nil e["table_unit"] = cfg_unit end
        out.push(e)
      end
      return out
    end

    static def pow10(n)
      var r = 1.0
      if n < 0
        for i:1..-n r /= 10 end
      else
        for i:1..n r *= 10 end
      end
      return r
    end

    # LP stack: the region between the end of the static data (lp_stack_floor)
    # and __stack_top, and its high-water mark: main() paints the region with
    # "STAK" at load, so the lowest word that isn't the paint any more marks
    # the deepest use since load.
    def stack_info()
      var floor = self.get_int(self.STACK_FLOOR_ADDR)
      var top = self.STACK_TOP_ADDR
      if floor == 0 || !self.lp_running return {"region": 0, "peak": 0} end
      var w = (floor - 0x50000000) / 4
      var region = (top - w) * 4
      while w < top && self.get_int(w) == 0x5354414B w += 1 end
      return {"region": region, "peak": (top - w) * 4}
    end

    # seconds since the last good telegram seen since load/attach, or nil
    def frame_age()
      if self.last_frame_ms == nil return nil end
      return (tasmota.millis() - self.last_frame_ms) / 1000
    end

    # Many bad bytes and no good telegram for a while: the line carries data
    # the parser can't sync to, most often a read head with inverted output
    def rx_hint(age)
      if !self.lp_running || (age != nil && age <= self.STALE_S) return nil end
      if self.get_unexpected_count() < self.HINT_BAD return nil end
      return self.uart_invert ? "many bad bytes, no telegrams: try invert off, check the baud rate"
                              : "many bad bytes, no telegrams: try invert (inverted read head?)"
    end

    def diagnostics()
      var age = self.frame_age()
      var run = self.lp_running
      var st = self.stack_info()
      return {
        "running": run,
        "state": self.lp_state,
        "note": self.start_note,
        "uart_error": self.uart_error,
        "rx": self.UART_RX, "tx": self.UART_TX, "baud": self.UART_BAUD,
        "invert": self.uart_invert ? true : false,
        "invert_hw": self.invert_hw(),
        "hint": self.rx_hint(age),
        "frames": self.get_frame_count(),
        "bad_bytes": run ? self.get_unexpected_count() : 0,
        "bad_total": run ? self.get_int(self.UNEXPECTED_TOTAL_ADDR) : 0,
        "crc": run ? self.get_int(self.CRC_ERROR_ADDR) : 0,
        "hb_rate": self.hb_rate,
        "loaded_utc": run ? self.get_int(self.LOAD_STAMP_ADDR) : 0,
        "sec_index": run && (self.get_int(self.SEC_FLAGS_ADDR) & 2) ? self.get_int(self.SEC_INDEX_ADDR) : nil,
        "sec_last": run ? (self.get_int(self.SEC_FLAGS_ADDR) & 1) != 0 : false,
        "stack_region": st["region"],
        "stack_peak": st["peak"],
        "age": age,
        "stale": age == nil || age > self.STALE_S,
        "since_s": (tasmota.millis() - self.attach_ms) / 1000,
        "source": self.config_source
      }
    end


    #####################################################################
    # Test telegrams (loopback GPIO7 -> GPIO4)
    #####################################################################

    def send_uart_message(message)
      if self.ser == nil
        self.ser = serial(6, 7, 9600, serial.SERIAL_8N1)
      end
      self.ser.write(message)
    end

    static def ehz_bin()
      return bytes("1b1b1b1b010101017607000c0408872d620062007263010176010107000c069e2d0f0b06454d4801001d4615ca0101632b8e007607000c0408872e620062007263070177010b06454d4801001d4615ca0172620165069efa837777078181c78203ff0101010104454d480177070100000009ff010101010b06454d4801001d4615ca0177070100010800ff63018201621e52ff5600000074ea0177070100010801ff0101621e52ff59000000000012d6870177070100010802ff0101621e52ff56000000000001770701000f0700ff0101621b52ff5500002f650177078181c78205ff010101018302ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff01010163b93f007607000c0408873162006200726302017101636a5300001b1b1b1b1a01b69d")
    end

    # AS2020-like telegram (Honeywell/Elster): recorded, meter ID, client ID and
    # transaction ID replaced by dummies (test/make_as2020_dummy.py). 1.8.0 and
    # 2.8.0 with scaler -2 (0.01 Wh), 16.7.0 int16 with scaler -1, secIndex in
    # refTime and actSensorTime.
    static def as2020_bin()
      return bytes("1b1b1b1b0101010176080000000000001662016200726301017601070000000000070930303030303030320b0a01454c53000000000572620165026a2e12620163c3d200760b31303030303030303031620162007263070177010b0a01454c530000000005070100620affff72620165026a2e127577070100603201010101010104454c530177070100600100ff010101010b0a01454c5300000000050177070100010800ff6410010401621e52fe65031f34c10177070100020800ff0101621e52fe649173cc0177070100100700ff0101621b52ff5300e0010101638f900076080000000000001862016200726302017101633d9e00001b1b1b1b1a0148db")
    end

    # CRC-16/X-25 (SML transport and message CRC)
    static def crc_x25(b, from, to)
      var crc = 0xFFFF
      for i:from..to
        crc ^= b[i]
        for k:0..7
          crc = (crc & 1) ? ((crc >> 1) ^ 0x8408) : (crc >> 1)
        end
      end
      return crc ^ 0xFFFF
    end

    # The AS2020 telegram with secIndex, 1.8.0 and 16.7.0 patched in (fixed
    # widths: uint32, uint32, int16), message and transport CRCs recomputed
    static def as2020_telegram(sec, import_raw, power_raw)
      var b = lp_uart_sml_class.as2020_bin()
      b.set(58, sec, -4)                       # refTime (big endian)
      b.set(112, sec, -4)                      # actSensorTime
      b.set(176, import_raw, -4)               # 1.8.0, 0.01 Wh
      b.set(215, power_raw & 0xffff, -2)       # 16.7.0, 0.1 W, signed
      var c = lp_uart_sml_class.crc_x25(b, 8, 63)
      b.set(65, c, 2)                          # message CRCs: LSB first
      c = lp_uart_sml_class.crc_x25(b, 68, 219)
      b.set(221, c, 2)
      c = lp_uart_sml_class.crc_x25(b, 0, 253)
      b.set(254, c, 2)                         # transport CRC: LSB first
      return b
    end

    # Next AS2020 test telegram: the secIndex follows the HP clock, the power
    # cycles 20..56 W and the import counter integrates it (0.01 Wh steps)
    def next_as2020()
      var now_s = tasmota.millis() / 1000
      # [secIndex - uptime, import raw, 0.1 W*s remainder, uptime of the last send, last secIndex]
      if self.as_state == nil self.as_state = [40513042 - now_s, 52376769, 0, now_s, 0] end
      var st = self.as_state
      var dt = now_s - st[3]
      var sec = st[0] + now_s
      if sec <= st[4] sec = st[4] + 1 end              # strictly increasing
      var power = 200 + (sec % 37) * 10                 # 0.1 W
      var ws = st[2] + power * dt                       # 0.1 W*s since the last send
      st[1] += ws / 360                                 # 360 x 0.1 W*s = 0.01 Wh
      st[2] = ws % 360
      st[3] = now_s
      st[4] = sec
      return self.as2020_telegram(sec, st[1], power)
    end

    # kind: nil/""/"ehz" = the eHZ telegram, "as2020" = the AS2020-like one,
    # "crc" = eHZ with the 1.8.1 value changed but the CRC left as is,
    # "junk" = 32 bytes of garbage
    def send_test(kind)
      import string
      var b
      if kind == "as2020"
        b = self.next_as2020()
      elif kind == "junk"
        b = bytes("55aa00ff13374242deadbeef0102030405060708090a0b0c0d0e0f1011121314")
      elif kind == "crc"
        b = self.ehz_bin()
        var i = string.find(b.tohex(), "12D687") / 2 + 2
        b[i] = 0x88
      else
        b = self.ehz_bin()
      end
      self.send_uart_message(b)
      return b.size()
    end

    def send_ehz_bin()
      self.send_test(nil)
    end

    #####################################################################
    # Tasmota: sensor rows and teleperiod JSON with names
    #####################################################################

    # main page rows: name (OBIS code as tooltip), value and unit
    def web_sensor()
      if !self.lp_running return end
      import webserver
      var msg = ""
      for c:self.get_table()
        var v = self.value_str(c["index"])
        var tip = self.obis_text(c["obis"])
        msg += f"<tr><th title='OBIS {tip}'>{webserver.html_escape(c['name'])}</th><td style='text-align:left'>{v} {self.unit_symbol(c['unit'])}</td></tr>"
      end
      tasmota.web_send_decimal(msg)
    end

    # teleperiod / Status 10: ,"SML":{"Import":2993.0,"Power":1213.3}
    def json_append()
      if !self.lp_running return end
      var t = self.get_table()
      if size(t) == 0 return end
      var parts = []
      for c:t
        parts.push(f"\"{c['name']}\":{self.value_str(c['index'])}")
      end
      tasmota.response_append(',"SML":{' + parts.concat(",") + '}')
    end
end

lp_uart_sml.lp_uart_sml_class = lp_uart_sml_class
lp_uart_sml.lp_uart_sml = lp_uart_sml_class()


if tasmota
  tasmota.add_driver(lp_uart_sml.lp_uart_sml)

  def lp_uart_sml_cmd_wrap(fn)
    return def (cmd, idx, payload, payload_json)
      try
        var result = fn(payload, payload_json)
        tasmota.resp_cmnd(result)
      except .. as e, m
        import json
        tasmota.resp_cmnd(format('{"%s":%s}', cmd, json.dump(f"error: {e} {m}")))
      end
    end
  end

  tasmota.add_cmd('get_obis_value', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    var i = int(payload)
    return json.dump({"index": i, "value": lp_uart_sml.lp_uart_sml.get_obis_value(i)})
  end))

  tasmota.add_cmd('get_obis_values', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    return json.dump(lp_uart_sml.lp_uart_sml.get_obis_values())
  end))

  tasmota.add_cmd('get_obis_configs', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    return json.dump(lp_uart_sml.lp_uart_sml.get_obis_configs())
  end))

  tasmota.add_cmd('get_obis_config', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    return json.dump(lp_uart_sml.lp_uart_sml.get_obis_config(int(payload)))
  end))

  # set_obis_config <index>,<obis>,<unit>,<scaler>   (LP RAM only, not saved)
  # or set_obis_config {"index":2,"obis":"01000f0700ff","unit":27,"scaler":-1}
  tasmota.add_cmd('set_obis_config', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    import string
    var a
    if type(payload_json) == 'instance'
      a = [payload_json.find("index"), payload_json.find("obis"), payload_json.find("unit"), payload_json.find("scaler")]
    else
      a = string.split(payload, ",")
    end
    if size(a) != 4 raise "value_error", "expected index,obis,unit,scaler" end
    return json.dump(lp_uart_sml.lp_uart_sml.set_obis_config(int(a[0]), str(a[1]), int(a[2]), int(a[3])))
  end))

  # sml_table            -> the table with names
  # sml_table [{"obis":"1-0:1.8.0*255","name":"Import","unit":30,"scaler":-1},...]
  #                      -> validate, write to LP RAM and save the JSON file
  tasmota.add_cmd('sml_table', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    var sml = lp_uart_sml.lp_uart_sml
    if size(payload) > 0
      var errors = sml.set_table(json.load(payload))
      if size(errors) > 0 return json.dump({"sml_table": "error", "errors": errors}) end
    end
    return json.dump({"sml_table": sml.get_table()})
  end))

  # sml_diag -> LP state, counters, telegram age
  tasmota.add_cmd('sml_diag', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    return json.dump({"sml_diag": lp_uart_sml.lp_uart_sml.diagnostics()})
  end))

  # sml_hist -> history ring status
  # sml_hist {"interval":900,"wake":80} -> set interval (s) / wake level (%, 0 = off) and save
  tasmota.add_cmd('sml_hist', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    var sml = lp_uart_sml.lp_uart_sml
    if size(payload) > 0
      if type(payload_json) != 'instance' raise "value_error", 'expected {"interval":<s>,"wake":<%>}' end
      var e = sml.set_hist_cfg(payload_json.find("interval"), payload_json.find("wake"))
      if e != nil raise "value_error", e end
    end
    return json.dump({"sml_hist": sml.hist_status()})
  end))

  # sml_hist_read [n] -> up to n (default 10) unread records as JSON, the read index stays
  tasmota.add_cmd('sml_hist_read', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    var sml = lp_uart_sml.lp_uart_sml
    var n = size(payload) ? int(payload) : 10
    var r = sml.hist_read(n)
    var m = sml.hist_json(r, 1000000)
    return size(m) ? m[0] : '{"SML_HIST":{"rec":[],"left":' + str(r["left"]) + '}}'
  end))

  # sml_hist_drain [n] -> publish up to n (default all) unread records on
  # tele/<topic>/SML_HIST (MQTT) or print them (no MQTT), advance the read index
  tasmota.add_cmd('sml_hist_drain', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    var sml = lp_uart_sml.lp_uart_sml
    var r = sml.hist_drain(size(payload) ? int(payload) : 1000)
    # the batches went to MQTT or the console: a command response can't hold them
    return '{"sml_hist_drain":{"records":' + str(r["records"]) + ',"published":' + (r["published"] ? "true" : "false") +
           ',"messages":' + str(r["messages"]) + ',"left":' + str(r["left"]) + '}}'
  end))

  # sml_lora [hour|day] [max bytes] -> LoRaWAN payloads (hex) for the unread
  # records, not drained (lp_uart_sml_lora.be, compiled on demand)
  tasmota.add_cmd('sml_lora', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import string
    var sml = lp_uart_sml.lp_uart_sml
    var a = string.split(string.tolower(string.tr(payload, ",", " ")), " ")
    var opts = {"period": 3600, "max": 51}
    for x:a
      if x == "day" opts["period"] = 86400
      elif x == "hour" opts["period"] = 3600
      elif size(x) && int(x) > 0 opts["max"] = int(x)
      end
    end
    var L = compile((size(tasmota.wd) ? tasmota.wd : "/") + "lp_uart_sml_lora.be", "file")()
    var e = L.encode(sml.hist_read(nil), opts)
    var hx = []
    for p:e["payloads"] hx.push('"' + p.tohex() + '"') end
    return '{"sml_lora":{"period":' + str(opts["period"]) + ',"max":' + str(opts["max"]) + ',"periods":' + str(e["periods"]) +
           ',"err":' + (e["err"] == nil ? "null" : '"' + e["err"] + '"') + ',"payloads":[' + hx.concat(",") + ']}}'
  end))

  # sml_learn -> codes seen in telegrams that aren't in the table
  # sml_invert [0|1|on|off]: show or set the LP UART RX inversion (saved)
  tasmota.add_cmd('sml_invert', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    var sml = lp_uart_sml.lp_uart_sml
    if size(payload) > 0
      var e = sml.set_invert(payload)
      if e != nil raise "value_error", e end
    end
    return json.dump({"sml_invert": {"invert": sml.uart_invert ? true : false, "invert_hw": sml.invert_hw()}})
  end))

  tasmota.add_cmd('sml_learn', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    return json.dump({"sml_learn": lp_uart_sml.lp_uart_sml.get_learned()})
  end))

  # sml_reload -> load the LP binary again (resets LP RAM), restore the JSON file
  tasmota.add_cmd('sml_reload', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    var ok = lp_uart_sml.lp_uart_sml.reload_lp()
    return json.dump({"sml_reload": ok ? "loaded" : "failed"})
  end))

  # demo only: send a test telegram on GPIO7 (bridge GPIO7 -> GPIO4)
  # sml_test_send [ehz|as2020|crc|junk]: eHZ (default), AS2020-like (moving
  # secIndex/counter/power), eHZ with a bad CRC, 32 garbage bytes
  tasmota.add_cmd('sml_test_send', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    var n = lp_uart_sml.lp_uart_sml.send_test(payload)
    return json.dump({"sml_test_send": "sent", "kind": size(payload) ? payload : "ehz", "bytes": n})
  end))
end

return lp_uart_sml
