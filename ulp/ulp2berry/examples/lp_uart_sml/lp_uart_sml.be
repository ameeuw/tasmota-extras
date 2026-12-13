var lp_uart_sml = module('lp_uart_sml')

import ulp2berry

# LP UART SML reader
#
# The LP core reads SML telegrams from the LP UART (RX = GPIO4 on ESP32-C6,
# 9600 8N1) and stores the values of the configured OBIS codes in LP RAM as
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
    var as_state              # AS2020 test telegram: [secIndex, import raw, 0.1 W*s remainder]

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
    static LP_VERSION = 0x534D4C03      # lp_sml_version in main.c ("SML" + 3)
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
      self.last_fc = self.get_frame_count()
      self.last_hb = self.lp_running ? self.get_int(self.HEARTBEAT_ADDR) : 0
      self.hb_rate = nil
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

    # Explicit reload (UI/command): restarts the LP program and resets its RAM
    def reload_lp()
      self.start_note = "reload requested"
      var ok = self.start_lp()
      self.attach_ms = tasmota.millis()
      self.last_fc = self.get_frame_count()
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
        t.push({"index": i, "obis": hex, "name": name, "unit": c["unit"], "scaler": c["scaler"]})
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
        out.push({"obis": hex, "name": name, "unit": unit, "scaler": scaler})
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
      self.names = {}
      self.entry_ms = []
      for e:entries
        self.names[e["obis"]] = e["name"]
        self.entry_ms.push(old_ms.find(e["obis"]))
      end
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
      return []
    end

    def save_config(entries)
      import json
      var t = []
      for e:entries
        t.push({"obis": e["obis"], "name": e["name"], "unit": e["unit"], "scaler": e["scaler"]})
      end
      try
        var f = open(self.CONFIG_FILE, "w")
        f.write(json.dump({"version": 1, "table": t}))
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
      var r = self.validate_table(j["table"])
      if size(r[1]) > 0 return [nil, r[1][0]] end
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

    # LP stack: free region below __stack_top and its high-water mark. The
    # stack starts zero-filled after ULP.load, so the lowest non-zero word
    # above the static data marks the deepest use since load. The static
    # data ends a few words after the last exported variable (not exported
    # itself), so that end is approximate.
    def stack_info()
      var last = 0
      for a:[self.OBIS_CONFIGS_ADDR + self.OBIS_CONFIGS_WORDS, self.OBIS_RAW_ADDR + 2 * self.num_configs(),
             self.SEC_INDEX_ADDR + 1, self.SEC_FLAGS_ADDR + 1,
             self.FRAME_COUNT_ADDR + 1, self.UNEXPECTED_COUNT_ADDR + 1, self.UNEXPECTED_TOTAL_ADDR + 1,
             self.CRC_ERROR_ADDR + 1, self.SEEN_MASK_ADDR + 1, self.SCALERS_ADDR + 3,
             self.LEARN_ADDR + self.LEARN_WORDS, self.LEARN_VALID_ADDR + 1, self.HEARTBEAT_ADDR + 1,
             self.LOAD_STAMP_ADDR + 1]
        if a > last last = a end
      end
      var bottom = last + 8                 # skip the few unexported statics
      var top = self.STACK_TOP_ADDR
      var used = 0
      if self.lp_running
        var w = bottom
        while w < top && self.get_int(w) == 0 w += 1 end
        used = (top - w) * 4
      end
      return {"region": (top - last) * 4, "peak": used}
    end

    # seconds since the last good telegram seen since load/attach, or nil
    def frame_age()
      if self.last_frame_ms == nil return nil end
      return (tasmota.millis() - self.last_frame_ms) / 1000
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

  # sml_learn -> codes seen in telegrams that aren't in the table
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
