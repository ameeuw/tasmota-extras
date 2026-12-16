# ULP2Berry Module
# This module provides a driver class for interfacing with the ESP32's Ultra Low Power (ULP) coprocessor.
# It handles initialization, memory operations, and data type conversions between Berry and ULP.

var ulp2berry = module('ulp2berry')

# ULP2Berry driver class
# Provides methods to interact with the ULP coprocessor, including memory operations
# and data type conversions
class ulp2berry_class : Driver
    var ulp_sleep_time
    var uart_error            # text of the last failed init_lp_uart(), else nil

    # Size of the LP/ULP memory reserved for the program in 32-bit words
    # (CONFIG_ULP_COPROC_RESERVE_MEM = 8192 bytes in Tasmota's C6 build).
    # ULP.get_mem/set_mem do no bounds checks at all, so every access from
    # this class goes through check_mem().
    static ULP_MEM_WORDS = 2048

    # Raise if a word index lies outside the ULP reserved memory
    def check_mem(pos)
      if type(pos) != 'int' || pos < 0 || pos >= self.ULP_MEM_WORDS
        raise "index_error", format("ULP word index %s out of range 0..%i", pos, self.ULP_MEM_WORDS - 1)
      end
    end

    # Initialize the LP UART without risking an abort/reboot.
    # The firmware's ULP.uart_init uses ESP_ERROR_CHECK, so any argument the
    # IDF driver rejects aborts (and from autoexec.be: boot-loops) the device.
    # Only the IOMUX pins are accepted by the driver on these chips, so the
    # arguments are validated here before the call. `config` is a
    # serial.SERIAL_xxx constant (Arduino value, e.g. 8N1 = 0x800001C).
    # @return bool true if the UART was initialized
    def init_lp_uart(rx, tx, baud, config)
      import ULP
      if config == nil config = serial.SERIAL_8N1 end
      var arch = tasmota.arch()
      # LP UART fixed pins (rx, tx) per target, see soc/<target>/lp_uart_pins
      var pins = {'esp32c6': [4, 5], 'esp32c5': [4, 5], 'esp32p4': [15, 14]}
      var ok_pins = pins.find(arch)
      if ok_pins == nil
        self.uart_error = f"LP UART not supported on {arch}"
        print(f"ULP: {self.uart_error}")
        return false
      end
      if rx != ok_pins[0] || tx != ok_pins[1]
        self.uart_error = f"LP UART on {arch} needs rx={ok_pins[0]} tx={ok_pins[1]} (got rx={rx} tx={tx})"
        print(f"ULP: {self.uart_error}")
        return false
      end
      if type(baud) != 'int' || baud < 300 || baud > 115200
        self.uart_error = f"LP UART baud {baud} out of range 300..115200"
        print(f"ULP: {self.uart_error}")
        return false
      end
      if type(config) != 'int' || (config & ~0x0800003F) != 0 || ((config & 0x30) >> 4) == 0 || (config & 0x3) == 1
        self.uart_error = f"LP UART config {config} not supported"
        print(f"ULP: {self.uart_error}")
        return false
      end
      # Two firmware flavours: older builds raise a Berry error, newer ones
      # (upstream) return an int: 0 = OK, -2 bad rx pin, -3 bad tx pin,
      # otherwise an esp_err_t. Handle both.
      var ret
      try
        ret = ULP.uart_init(rx, tx, baud, config)
      except .. as e, m
        self.uart_error = f"LP UART init failed: {m} ({e})"
        print(f"ULP: {self.uart_error}")
        return false
      end
      if ret != nil && ret != 0
        self.uart_error = f"LP UART init failed: {self.uart_err_name(ret)} ({ret})"
        print(f"ULP: {self.uart_error}")
        return false
      end
      self.uart_error = nil
      return true
    end

    # Text for a ULP.uart_init return code (upstream firmware)
    static def uart_err_name(code)
      var names = {-2: "bad rx pin", -3: "bad tx pin", -1: "ESP_FAIL",
                   257: "ESP_ERR_NO_MEM", 258: "ESP_ERR_INVALID_ARG",
                   259: "ESP_ERR_INVALID_STATE", 260: "ESP_ERR_INVALID_SIZE",
                   261: "ESP_ERR_NOT_FOUND", 262: "ESP_ERR_NOT_SUPPORTED",
                   263: "ESP_ERR_TIMEOUT"}
      var n = names.find(code)
      return n != nil ? n : "error"
    end

    # Returns the ULP binary code as a byte array
    # The binary is embedded as a base64 string during template processing
    # @return bytes The ULP binary code
    def get_code()
      return bytes().fromb64("{{binary.base64}}")
    end
  
    # Initializes the ULP coprocessor
    # Sets up the wake period and loads the binary code
    def init_ulp()
      self.ulp_sleep_time = 5 * 1000 * 1000  # 5 seconds in microseconds
      import ULP
      ULP.wake_period(0, self.ulp_sleep_time)
      ULP.load(self.get_code())
      ULP.run()
    end

    # Reads a float value from ULP memory
    # @param address int The base memory address to read from
    # @param index int (optional) Offset from the base address, defaults to 0
    # @return float The value read from memory
    def get_float(address, index)
      if index == nil
        index = 0
      end
      
      import ULP
      self.check_mem(address + index)
      var float_bytes = bytes(-4)
      float_bytes.seti(0, ULP.get_mem(address+index), 4)
      return float_bytes.getfloat(0)
    end

    # Writes a float value to ULP memory
    # @param value float The value to write
    # @param address int The base memory address to write to
    # @param index int (optional) Offset from the base address, defaults to 0
    # @return float The value read back from memory for verification
    def set_float(value, address, index)
      if index == nil
        index = 0
      end
      import ULP
      self.check_mem(address + index)
      var float_bytes = bytes(-4)
      float_bytes.setfloat(0, value)
      ULP.set_mem(address + index, float_bytes.geti(0,4))
      return self.get_float(address, index)
    end

    # Reads an integer value from ULP memory
    # @param address int The base memory address to read from
    # @param index int (optional) Offset from the base address, defaults to 0
    # @return int The value read from memory
    def get_int(address, index)
      if index == nil
        index = 0
      end
      import ULP
      self.check_mem(address + index)
      return ULP.get_mem(address+index)
    end

    # Writes an integer value to ULP memory
    # @param value int The value to write
    # @param address int The base memory address to write to
    # @param index int (optional) Offset from the base address, defaults to 0
    # @return int The value read back from memory for verification
    def set_int(value, address, index)
      if index == nil
        index = 0
      end
      import ULP
      self.check_mem(address + index)
      ULP.set_mem(address + index, value)
      return self.get_int(address, index)
    end

    # Reads a string value from ULP memory
    # @param address int The base memory address to read from
    # @param length int The number of 4-byte words to read
    # @return string The string read from memory
    def get_string(address, length)
      import ULP
      self.check_mem(address)
      self.check_mem(address + length - 1)
      var char_bytes = bytes(-4 * length)
      for i:0..length-1
        char_bytes.seti(i * 4, ULP.get_mem(address+i), 4)
      end
      # asstring() stops at the first NUL; a full buffer has no NUL, so add one
      char_bytes.add(0, 1)
      return char_bytes.asstring()
    end

    # Writes a string value to ULP memory
    # @param value string The string to write
    # @param address int The base memory address to write to
    # @param length int The number of 4-byte words to write
    # @return string The string read back from memory for verification
    def set_string(value, address, length)
      import ULP
      self.check_mem(address)
      self.check_mem(address + length - 1)
      # keep room for the terminating NUL, then zero-pad to `length` words
      var char_bytes = bytes().fromstring(value)
      if char_bytes.size() > 4 * length - 1
        char_bytes.resize(4 * length - 1)
      end
      char_bytes.resize(4 * length)
      for i:0..length-1
        ULP.set_mem(address+i, char_bytes.geti(i * 4, 4))
      end
      return self.get_string(address, length)
    end
end

# Register the class in the module
ulp2berry.ulp2berry_class = ulp2berry_class

return ulp2berry