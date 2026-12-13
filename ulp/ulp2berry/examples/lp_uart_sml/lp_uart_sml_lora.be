# LoRaWAN encoder for the LP UART SML history (format version 1)
#
# Turns history records (lp_uart_sml.hist_read()) into compact uplinks:
# hourly aggregates (default) or daily summaries, split so that each payload
# fits the given maximum (51 B: EU868 DR0-2 / SF12-10, 222 B: DR5 / SF7).
# The C6 has no LoRa radio: `sml_lora` only prints the payloads; a board with
# a radio would send them (e.g. Tasmota's LoRaWanSend) and then drain.
# Decoder: lora/ttn_decoder.js (TTN v3 decodeUplink). Format: README.md.
#
# Payload:
#   0      version (1)
#   1      flags: bits 0-1 period (1 = hour, 2 = day), bit 2 absolute
#          counter values present, bit 3 last period incomplete
#   2..5   start of the first period, UTC seconds, big endian
#   6      number of columns
#   per column: OBIS id (1 byte, table below; 0 = followed by C, D, E),
#          1 byte: bit 7 profile, bits 0-3 scaler + 8 of the values
#   if bit 2, per counter column: uvarint(value + 1) at the end of the first
#          period (0 = unknown)
#   per period, per column:
#     counter: uvarint(zigzag(delta in the period) + 1), 0 = unknown
#     profile: uvarint(zigzag(mean) + 1) (0 = no data, nothing follows),
#              uvarint(mean - min), uvarint(max - mean)
#   (periods follow each other without gaps until the end of the payload)
#
# Counters are sent in Wh (varh) by default: scaler max(column scaler, 0); the
# deltas are differences of the rounded meter values, so they add up exactly.

class lp_uart_sml_lora

  static VERSION = 1
  # OBIS C.D.E (A = 1) with a 1-byte id: index + 1
  static IDS = ["010800", "020800", "100700", "010801", "010802", "020801", "020802", "0f0700",
                "240700", "380700", "4c0700", "200700", "340700", "480700", "1f0700", "330700",
                "470700", "0e0700", "030800", "040800"]

  # 10^k for k 0..9
  static def pow10(k)
    var m = 1
    for i:1..k m *= 10 end
    return m
  end

  # round(n / m), half away from zero (m > 0)
  static def rdiv(n, m)
    if m == 1 return n end
    return n >= 0 ? (n + m / 2) / m : -((-n + m / 2) / m)
  end

  # 64-bit [lo, hi] (non-negative) divided by a small m: [[q_lo, q_hi], r]
  static def divmod64(lo, hi, m)
    var limbs = [(hi >> 16) & 0xffff, hi & 0xffff, (lo >> 16) & 0xffff, lo & 0xffff]
    var q = []
    var r = 0
    for l:limbs
      var a = r * 65536 + l
      q.push(a / m)
      r = a % m
    end
    return [[(q[2] << 16) | q[3], (q[0] << 16) | q[1]], r]
  end

  # [lo, hi] + int32
  static def add64(lo, hi, d)
    var l0 = (lo & 0xffff) + (d & 0xffff)
    var l1 = ((lo >> 16) & 0xffff) + ((d >> 16) & 0xffff) + (l0 >> 16)
    return [(l0 & 0xffff) | ((l1 & 0xffff) << 16), hi + (l1 >> 16) + (d < 0 ? -1 : 0)]
  end

  # unsigned LEB128 of [lo, hi]
  static def uvarint(b, lo, hi)
    while true
      var x = lo & 0x7f
      lo = ((lo >> 7) & 0x01ffffff) | ((hi & 0x7f) << 25)
      hi = (hi >> 7) & 0x01ffffff
      if lo == 0 && hi == 0
        b.add(x, 1)
        return b
      end
      b.add(x | 0x80, 1)
    end
  end

  static def zigzag(v) return (v << 1) ^ (v >> 31) end

  # lp_uart_sml_lora.uvarint(lp_uart_sml_lora.zigzag(v) + 1), 0 for nil
  static def nvarint(b, v)
    if v == nil return b.add(0, 1) end
    var z = lp_uart_sml_lora.add64(lp_uart_sml_lora.zigzag(v), 0, 1)   # zigzag as uint32, + 1
    return lp_uart_sml_lora.uvarint(b, z[0], z[1])
  end

  # Aggregate records into periods.
  # r: lp_uart_sml.hist_read() result; opts: {"period": 3600|86400, "wh": true}
  # -> {"period", "t0", "cols": [{"id", "obis", "profile", "osc"}], "periods":
  #    [{"start", "v": [counter: [delta|nil, abs [lo,hi]|nil], profile: [mean,min,max]|nil]}], "partial"}
  static def aggregate(r, opts)
    var P = opts.find("period", 3600)
    var cols = []
    for c:r["cols"]
      var prof = c["mode"] == "profile"
      var osc = c["scaler"]
      if !prof && opts.find("wh", true) && osc < 0 osc = 0 end
      var m = lp_uart_sml_lora.pow10(osc - c["scaler"])
      var base = c["base"]                       # [lo, hi]
      var dm = lp_uart_sml_lora.divmod64(base[0], base[1], m)
      cols.push({"obis": c["obis"], "profile": prof, "osc": osc, "m": m, "q": dm[0], "r": dm[1]})
    end
    var nc = size(cols)
    # counter value in the output scaler, relative to q (int32), from a raw delta to the base
    def cval(k, x) return x == nil ? nil : lp_uart_sml_lora.rdiv(cols[k]["r"] + x, cols[k]["m"]) end
    var buckets = {}
    var order = []
    var last_ts = nil
    for rec:r["recs"]
      var ts = rec["ts"]
      if ts == nil continue end
      var s = ((ts - 1) / P) * P
      var bk = buckets.find(s)
      if bk == nil
        bk = {"last": [], "sum": [], "n": [], "min": [], "max": []}
        for k:0..nc-1 bk["last"].push(nil) bk["sum"].push(0) bk["n"].push(0) bk["min"].push(nil) bk["max"].push(nil) end
        buckets[s] = bk
        order.push(s)
      end
      for k:0..nc-1
        var x = rec["x"][k]
        if x == nil continue end
        if cols[k]["profile"]
          bk["sum"][k] += x[0]
          bk["n"][k] += 1
          if bk["min"][k] == nil || x[1] < bk["min"][k] bk["min"][k] = x[1] end
          if bk["max"][k] == nil || x[2] > bk["max"][k] bk["max"][k] = x[2] end
        else
          bk["last"][k] = cval(k, x)
        end
      end
      last_ts = ts
    end
    var out = {"period": P, "cols": cols, "periods": [], "partial": false}
    if size(order) == 0 return out end
    var t0 = order[0]
    var t1 = order[-1]
    out["t0"] = t0
    out["partial"] = last_ts < t1 + P
    var prev = []
    var ref = r.find("ref")
    for k:0..nc-1 prev.push(ref != nil && !cols[k]["profile"] ? cval(k, ref[k]) : nil) end
    var s = t0
    while s <= t1
      var bk = buckets.find(s)
      var v = []
      for k:0..nc-1
        if cols[k]["profile"]
          v.push(bk != nil && bk["n"][k] > 0 ? [lp_uart_sml_lora.rdiv(bk["sum"][k], bk["n"][k]), bk["min"][k], bk["max"][k]] : nil)
        else
          var cur = bk != nil ? bk["last"][k] : nil
          var d = (cur != nil && prev[k] != nil) ? cur - prev[k] : nil
          var abs = cur != nil ? lp_uart_sml_lora.add64(cols[k]["q"][0], cols[k]["q"][1], cur) : nil
          v.push([d, abs])
          prev[k] = cur
        end
      end
      out["periods"].push({"start": s, "v": v})
      s += P
    end
    return out
  end

  static def col_bytes(c)
    var b = bytes()
    var obis = bytes(c["obis"])
    var id = lp_uart_sml_lora.IDS.find(c["obis"][4..9])
    if obis[0] == 1 && id != nil
      b.add(id + 1, 1)
    else
      b.add(0, 1) b.add(obis[2], 1) b.add(obis[3], 1) b.add(obis[4], 1)
    end
    b.add((c["profile"] ? 0x80 : 0) | ((c["osc"] + 8) & 0x0f), 1)
    return b
  end

  static def period_bytes(a, p)
    var b = bytes()
    for k:0..size(a["cols"])-1
      var x = p["v"][k]
      if a["cols"][k]["profile"]
        if x == nil
          b.add(0, 1)
        else
          lp_uart_sml_lora.nvarint(b, x[0])
          lp_uart_sml_lora.uvarint(b, x[0] - x[1], 0)
          lp_uart_sml_lora.uvarint(b, x[2] - x[0], 0)
        end
      else
        lp_uart_sml_lora.nvarint(b, x[0])
      end
    end
    return b
  end

  # Uplinks for the records in r.
  # opts: "period" 3600 (default) | 86400, "max" payload bytes (default 51),
  #       "abs": "first" (default: absolute counters in the first uplink) | "all" | "none",
  #       "complete": true (default: leave out an incomplete last period), "wh": true
  # -> {"payloads": [bytes], "periods": n, "t0", "next": start of the first period not sent, "err"}
  static def encode(r, opts)
    if opts == nil opts = {} end
    var a = lp_uart_sml_lora.aggregate(r, opts)
    var per = a["periods"]
    var partial = a["partial"]
    if partial && opts.find("complete", true)
      per = per[0..-2]
      partial = false
    end
    var res = {"payloads": [], "periods": size(per), "t0": a.find("t0"), "next": nil, "err": nil}
    if size(per) == 0 return res end
    res["next"] = per[-1]["start"] + a["period"]
    var max = opts.find("max", 51)
    var absmode = opts.find("abs", "first")
    var pcode = a["period"] == 86400 ? 2 : 1
    var cb = bytes()
    for c:a["cols"] cb .. lp_uart_sml_lora.col_bytes(c) end
    var i = 0
    while i < size(per)
      var with_abs = absmode == "all" || (absmode == "first" && i == 0)
      var b = bytes()
      b.add(lp_uart_sml_lora.VERSION, 1)
      b.add(0, 1)
      b.add(per[i]["start"], -4)
      b.add(size(a["cols"]), 1)
      b .. cb
      if with_abs
        for k:0..size(a["cols"])-1
          if a["cols"][k]["profile"] continue end
          var abs = per[i]["v"][k][1]
          if abs == nil b.add(0, 1) else var z = lp_uart_sml_lora.add64(abs[0], abs[1], 1) lp_uart_sml_lora.uvarint(b, z[0], z[1]) end
        end
      end
      var n = 0
      while i < size(per)
        var pb = lp_uart_sml_lora.period_bytes(a, per[i])
        if size(b) + size(pb) > max break end
        b .. pb
        i += 1
        n += 1
      end
      if n == 0
        res["err"] = f"one period needs {size(b) + size(lp_uart_sml_lora.period_bytes(a, per[i]))} B, more than {max}"
        return res
      end
      b[1] = pcode | (with_abs ? 4 : 0) | ((partial && i == size(per)) ? 8 : 0)
      res["payloads"].push(b)
    end
    return res
  end
end

return lp_uart_sml_lora
