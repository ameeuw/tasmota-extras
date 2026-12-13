var ULP = module('ULP')
ULP.mem = []
for i:0..2047 ULP.mem.push(0) end
ULP.loads = 0
ULP.uart_ret = 0          # nil, int or "raise"
ULP.get_mem = def (i) if i < 0 || i > 2047 raise "index_error", "mock" end return ULP.mem[i] end
ULP.set_mem = def (i, v) if i < 0 || i > 2047 raise "index_error", "mock" end ULP.mem[i] = v return v end
ULP.load = def (b) for i:0..b.size()/4-1 ULP.mem[i] = b.geti(i*4, 4) end ULP.loads += 1 end
ULP.run = def () end
ULP.wake_period = def (a, b) end
ULP.uart_init = def (rx, tx, baud, cfg)
  if ULP.uart_ret == "raise" raise "ulp_uart_init_error", "LP UART pins are fixed" end
  return ULP.uart_ret
end
return ULP
