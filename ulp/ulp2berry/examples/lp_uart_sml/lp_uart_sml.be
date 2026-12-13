var lp_uart_sml = module('lp_uart_sml')

import ulp2berry

# LP UART SML reader
#
# The LP core reads SML telegrams from the LP UART (RX = GPIO4 on ESP32-C6,
# 9600 8N1) and stores the values of the configured OBIS codes in LP RAM.
# Berry reads/writes the OBIS table and the values through ULP.get_mem/set_mem.
#
# Demo/loopback: `send_ehz_bin()` (command `sml_test_send`) opens an HP serial
# port with TX on GPIO7 and sends a recorded eHZ telegram. Bridge GPIO7 -> GPIO4
# to feed it into the LP UART. The HP port is only opened on first use.
class lp_uart_sml_class : ulp2berry.ulp2berry_class
    var ser
    var lp_running

    # LP RAM layout (word indexes), rendered by ulp2berry
    static OBIS_CONFIGS_ADDR = {{symbols.ulp_obis_configs.address}}
    static OBIS_CONFIGS_WORDS = {{symbols.ulp_obis_configs.length}}
    static OBIS_VALUES_ADDR = {{symbols.ulp_obis_values.address}}
    static UNEXPECTED_COUNT_ADDR = {{symbols.ulp_sml_unexpected_count.address}}
    static OBIS_CONFIG_WORDS = 2       # sizeof(MeterConfig) = 8 bytes

    def init()
      self.lp_running = false
      if !self.init_lp_uart(4, 5, 9600, serial.SERIAL_8N1)
        print("LPSML: LP UART init refused, LP core not started")
        return
      end
      self.init_ulp()
      # The LP program (up to 88b0489) only stops scanning the OBIS table at an
      # entry with unit 0 and has no bound on the index. Keep the last entry
      # cleared as terminator so the scan can never run past the table.
      self.clear_obis_config(self.num_configs() - 1)
      self.lp_running = true
    end

    def num_configs()
      return self.OBIS_CONFIGS_WORDS / self.OBIS_CONFIG_WORDS
    end

    # Highest index that may be written (the last entry is the terminator)
    def max_writable_index()
      return self.num_configs() - 2
    end

    def check_index(index, max_index)
      if type(index) != 'int' || index < 0 || index > max_index
        raise "value_error", format("index %s out of range 0..%i", index, max_index)
      end
    end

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

    # Set an OBIS table entry.
    # obis: 12 hex chars (6 bytes, e.g. "0100010800ff"), unit: SML unit code
    # 1..255 (0 disables the entry and every entry after it), scaler: -128..127
    def set_obis_config(index, obis, unit, scaler)
      import string
      self.check_index(index, self.max_writable_index())
      if type(obis) != 'string' || size(obis) != 12
        raise "value_error", "obis must be 12 hex characters"
      end
      var obis_bytes
      try
        obis_bytes = bytes(obis)
      except ..
        raise "value_error", "obis must be 12 hex characters"
      end
      if obis_bytes.size() != 6 || obis_bytes.tohex() != string.toupper(obis)
        raise "value_error", "obis must be 12 hex characters"
      end
      if type(unit) != 'int' || unit < 0 || unit > 255
        raise "value_error", "unit must be 0..255"
      end
      if type(scaler) != 'int' || scaler < -128 || scaler > 127
        raise "value_error", "scaler must be -128..127"
      end
      var obis_config = obis_bytes + bytes("0000")
      obis_config.set(6, unit, 1)
      obis_config.seti(7, scaler, 1)
      var addr = self.OBIS_CONFIGS_ADDR + index * self.OBIS_CONFIG_WORDS
      # disable the entry while it is rewritten (avoids a half-old match)
      self.set_int(0, addr + 1)
      self.set_int(obis_config.geti(0, 4), addr)
      self.set_int(obis_config.geti(4, 4), addr + 1)
      return self.get_obis_config(index)
    end

    def get_obis_value(index)
      self.check_index(index, self.num_configs() - 1)
      return self.get_float(self.OBIS_VALUES_ADDR, index)
    end

    def get_obis_values()
      var obis_values_list = []
      for i:0..(self.num_configs()-1)
        var obis_config = self.get_obis_config(i)
        obis_config["value"] = self.get_obis_value(i)
        obis_values_list.push(obis_config)
      end
      return obis_values_list
    end

    def get_unexpected_count()
      return self.get_int(self.UNEXPECTED_COUNT_ADDR)
    end

    def send_uart_message(message)
      if self.ser == nil
        self.ser = serial(6, 7, 9600, serial.SERIAL_8N1)
      end
      self.ser.write(message)
    end

    def send_ehz_bin()
      var ehz_bin =bytes("1b1b1b1b010101017607000c0408872d620062007263010176010107000c069e2d0f0b06454d4801001d4615ca0101632b8e007607000c0408872e620062007263070177010b06454d4801001d4615ca0172620165069efa837777078181c78203ff0101010104454d480177070100000009ff010101010b06454d4801001d4615ca0177070100010800ff63018201621e52ff5600000074ea0177070100010801ff0101621e52ff59000000000012d6870177070100010802ff0101621e52ff56000000000001770701000f0700ff0101621b52ff5500002f650177078181c78205ff010101018302ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff01010163b93f007607000c0408873162006200726302017101636a5300001b1b1b1b1a01b69d")
      self.send_uart_message(ehz_bin)
    end

    #- display sensor value in the web UI (configured entries only) -#
    def web_sensor()
      if !self.lp_running return end
      var msg = ""
      for obis_value:self.get_obis_values()
        if obis_value["unit"] != 0
          msg += format("{s}OBIS %s{m}%.3f{e}", obis_value["obis"], obis_value["value"])
        end
      end
      tasmota.web_send_decimal(msg)
    end
end
lp_uart_sml.lp_uart_sml = lp_uart_sml_class()


if tasmota
  tasmota.add_driver(lp_uart_sml.lp_uart_sml)

  def lp_uart_sml_cmd_wrap(fn)
    return def (cmd, idx, payload, payload_json)
      try
        var result = fn(payload, payload_json)
        tasmota.resp_cmnd(result)
      except .. as e, m
        tasmota.resp_cmnd(format('{"%s":"error: %s %s"}', cmd, e, m))
      end
    end
  end

  tasmota.add_cmd('get_obis_value', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    import json
    return json.dump(lp_uart_sml.lp_uart_sml.get_obis_value(int(payload)))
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

  # set_obis_config <index>,<obis hex>,<unit>,<scaler>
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

  # demo only: send the recorded eHZ telegram on GPIO7 (bridge GPIO7 -> GPIO4)
  tasmota.add_cmd('sml_test_send', lp_uart_sml_cmd_wrap(def (payload, payload_json)
    lp_uart_sml.lp_uart_sml.send_ehz_bin()
    return '{"sml_test_send":"sent"}'
  end))
end

return lp_uart_sml
