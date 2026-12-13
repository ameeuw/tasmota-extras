var m = module('lp_uart_sml_hb_hook')
import global
global._hb = def ()
  import ULP
  var a = global._hb_addr
  if a != nil ULP.mem[a] = ULP.mem[a] + 1 end
end
return m
