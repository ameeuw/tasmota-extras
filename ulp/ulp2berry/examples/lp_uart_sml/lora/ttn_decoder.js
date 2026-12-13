// TTN v3 uplink payload formatter (decodeUplink) for the LP UART SML history,
// payload format version 1 (encoder: lp_uart_sml_lora.be, format: README.md).
//
// data: {version, period_s, t0, partial, columns: [{obis, kind, scaler}],
//        periods: [{start, end, "<obis>": {d, v} | {mean, min, max} | null}]}
// Counter: d = consumption in the period, v = meter value at the period end
// (only if the uplink carries absolute values). Units: the meter's (Wh, W, ...).

var LP_SML_IDS = ["1.8.0", "2.8.0", "16.7.0", "1.8.1", "1.8.2", "2.8.1", "2.8.2", "15.7.0",
  "36.7.0", "56.7.0", "76.7.0", "32.7.0", "52.7.0", "72.7.0", "31.7.0", "51.7.0",
  "71.7.0", "14.7.0", "3.8.0", "4.8.0"];

function lpSmlScale(n, sc) {
  if (n === null) return null;
  if (sc >= 0) return n * Math.pow(10, sc);
  return Number((n / Math.pow(10, -sc)).toFixed(-sc));
}

function decodeUplink(input) {
  var b = input.bytes, i = 0, errors = [], warnings = [];
  function u8() {
    if (i >= b.length) throw new Error("payload too short");
    return b[i++];
  }
  function uv() {           // unsigned LEB128, exact up to 2^53
    var v = 0, m = 1, x;
    do { x = u8(); v += (x & 0x7f) * m; m *= 128; } while (x & 0x80);
    return v;
  }
  function unzig(z) { return z % 2 ? -(z + 1) / 2 : z / 2; }
  function nv() { var z = uv(); return z === 0 ? null : unzig(z - 1); }
  try {
    var ver = u8();
    if (ver !== 1) return { errors: ["unknown format version " + ver] };
    var fl = u8();
    var period = (fl & 3) === 2 ? 86400 : (fl & 3) === 1 ? 3600 : 0;
    if (!period) return { errors: ["unknown period code " + (fl & 3)] };
    var t0 = ((u8() << 24) >>> 0) + (u8() << 16) + (u8() << 8) + u8();
    var nc = u8(), cols = [];
    for (var k = 0; k < nc; k++) {
      var id = u8(), obis;
      if (id === 0) obis = u8() + "." + u8() + "." + u8();
      else obis = LP_SML_IDS[id - 1] || ("id" + id);
      var d = u8();
      cols.push({ obis: obis, kind: d & 0x80 ? "profile" : "counter", scaler: (d & 0x0f) - 8 });
    }
    var abs = {};
    if (fl & 4)
      cols.forEach(function (c) {
        if (c.kind === "counter") { var a = uv(); abs[c.obis] = a === 0 ? null : a - 1; }
      });
    var periods = [], start = t0;
    while (i < b.length) {
      var p = { start: new Date(start * 1000).toISOString(), end: new Date((start + period) * 1000).toISOString() };
      cols.forEach(function (c) {
        if (c.kind === "counter") {
          var dv = nv(), e = { d: lpSmlScale(dv, c.scaler) };
          if (fl & 4) {
            // abs is the value at the end of the first period; later ones add up
            if (periods.length > 0) abs[c.obis] = (abs[c.obis] === null || dv === null) ? null : abs[c.obis] + dv;
            e.v = lpSmlScale(abs[c.obis], c.scaler);
          }
          p[c.obis] = e;
        } else {
          var mean = nv();
          if (mean === null) { p[c.obis] = null; return; }
          var lo = uv(), hi = uv();
          p[c.obis] = { mean: lpSmlScale(mean, c.scaler), min: lpSmlScale(mean - lo, c.scaler), max: lpSmlScale(mean + hi, c.scaler) };
        }
      });
      periods.push(p);
      start += period;
    }
    if (periods.length === 0) warnings.push("no periods");
    return {
      data: { version: ver, period_s: period, t0: new Date(t0 * 1000).toISOString(), partial: !!(fl & 8),
              columns: cols, periods: periods },
      warnings: warnings
    };
  } catch (e) {
    errors.push(e.message);
    return { errors: errors };
  }
}

if (typeof module !== "undefined") module.exports = { decodeUplink: decodeUplink };
