# Mock of the LP core for the Berry tests: every tasmota.delay() is one LP
# loop pass. It moves the heartbeat and acknowledges history commands like
# hist_start() in main.c (columns from the table and the modes, no records).
var m = module('lp_uart_sml_hb_hook')
import global
global._hb = def ()
  import ULP
  var a = global._hb_addr
  if a != nil ULP.mem[a] = ULP.mem[a] + 1 end
  var h = global._hist_addr
  if h == nil || ULP.mem[h + 11] == 0 return end
  var cmd = ULP.mem[h + 11]
  ULP.mem[h] = 0x48495331
  if cmd == 1
    var cfg = global._cfg_addr
    var modes = bytes(-12)
    for k:0..2 modes.seti(k * 4, ULP.mem[global._mode_addr + k], 4) end
    var nc = 0
    var rb = 6
    for i:0..9
      var b = bytes(-8)
      b.seti(0, ULP.mem[cfg + 2 * i], 4)
      b.seti(4, ULP.mem[cfg + 2 * i + 1], 4)
      var unit = b[6]
      if unit == 0 break end
      var md = modes[i]
      if md == 0 md = [30, 32, 31].find(unit) != nil ? 2 : [27, 29, 28, 35, 33, 44].find(unit) != nil ? 3 : 1 end
      if (md != 2 && md != 3) || nc == 6 continue end
      b[6] = md
      ULP.mem[h + 18 + nc * 4] = b.geti(0, 4)
      ULP.mem[h + 19 + nc * 4] = b.geti(4, 4)
      ULP.mem[h + 20 + nc * 4] = 0
      ULP.mem[h + 21 + nc * 4] = 0
      nc += 1
      rb += md == 2 ? 4 : 6
    end
    ULP.mem[h + 5] = (1940 / rb) | (rb << 16) | (nc << 24)
    for w:[1, 2, 10] ULP.mem[h + w] = 0 end
    ULP.mem[h + 4] += 1
    ULP.mem[h + 8] = ULP.mem[h + 12] != 0 && nc > 0 ? 1 : 0
  else
    ULP.mem[h + 8] = ULP.mem[h + 8] & ~1
  end
  ULP.mem[h + 11] = 0
end
return m
