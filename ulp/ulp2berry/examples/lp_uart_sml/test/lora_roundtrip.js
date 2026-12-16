// LoRaWAN round trip, part 2: decodes the payloads that test_lora.be encoded
// (lora.json) with the TTN formatter and compares every period with
// aggregates computed here, independently, from the drained records.
// usage: node lora_roundtrip.js lora.json
var fs = require("fs");
var dec = require("../lora/ttn_decoder.js").decodeUplink;
var J = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
var fails = 0;
function check(c, m) { if (!c) { console.log("FAIL: " + m); fails++; } }
function rha(x) { return Math.sign(x) * Math.round(Math.abs(x)); }   // round half away
function obisName(h) { return [4, 6, 8].map(function (i) { return parseInt(h.substr(i, 2), 16); }).join("."); }

function reference(P) {
  var cols = J.cols, b = {}, order = [];
  var prev = cols.map(function (c, k) {
    if (c.mode !== "counter") return null;
    var v0 = J.records[0].v[k];
    return Math.round((parseFloat(v0[0]) - parseFloat(v0[1])) / Math.pow(10, Math.max(c.scaler, 0)));
  });
  J.records.forEach(function (r) {
    var s = Math.floor((r.ts - 1) / P) * P;
    if (!b[s]) { b[s] = cols.map(function () { return { last: null, sum: 0, n: 0, min: null, max: null }; }); order.push(s); }
    cols.forEach(function (c, k) {
      var x = r.v[k];
      if (x === null) return;
      var e = b[s][k];
      if (c.mode === "counter") e.last = Math.round(parseFloat(x[0]) / Math.pow(10, Math.max(c.scaler, 0)));
      else {
        var m = parseFloat(x[0]), lo = parseFloat(x[1]), hi = parseFloat(x[2]);
        e.sum += m; e.n++;
        e.min = e.min === null ? lo : Math.min(e.min, lo);
        e.max = e.max === null ? hi : Math.max(e.max, hi);
      }
    });
  });
  var out = {};
  for (var s = order[0]; s <= order[order.length - 1]; s += P) {
    var p = {};
    cols.forEach(function (c, k) {
      var e = b[s] ? b[s][k] : null, n = obisName(c.obis);
      if (c.mode === "counter") {
        var cur = e ? e.last : null;
        p[n] = { d: cur !== null && prev[k] !== null ? cur - prev[k] : null, v: cur };
        prev[k] = cur;
      } else p[n] = e && e.n ? { mean: rha(e.sum / e.n), min: e.min, max: e.max } : null;
    });
    out[new Date(s * 1000).toISOString()] = p;
  }
  return out;
}

J.cases.forEach(function (cs) {
  var ref = reference(cs.period), seen = 0, label = cs.period + "/" + cs.max + "/" + cs.abs, next = null;
  cs.payloads.forEach(function (hx, u) {
    var bytes = Buffer.from(hx, "hex");
    check(bytes.length <= cs.max, label + ": payload " + u + " has " + bytes.length + " B");
    var r = dec({ bytes: Array.from(bytes), fPort: 1 });
    if (r.errors) { check(false, label + ": " + r.errors.join()); return; }
    var d = r.data;
    check(next === null || d.t0 === next, label + ": uplink " + u + " starts at " + d.t0 + ", expected " + next);
    d.periods.forEach(function (p) {
      var e = ref[p.start];
      if (!e) { check(false, label + ": unexpected period " + p.start); return; }
      seen++;
      d.columns.forEach(function (c) {
        var got = p[c.obis], exp = e[c.obis];
        if (c.kind === "counter") {
          check(got.d === exp.d, label + " " + p.start + " " + c.obis + " d " + got.d + " vs " + exp.d);
          var hasAbs = cs.abs === "all" || (cs.abs === "first" && u === 0);
          if (hasAbs) check(got.v === exp.v, label + " " + p.start + " " + c.obis + " v " + got.v + " vs " + exp.v);
          else check(got.v === undefined, label + ": v without abs");
        } else check(JSON.stringify(got) === JSON.stringify(exp),
          label + " " + p.start + " " + c.obis + " " + JSON.stringify(got) + " vs " + JSON.stringify(exp));
      });
      next = p.end;
    });
  });
  check(seen === Object.keys(ref).length, label + ": " + seen + " of " + Object.keys(ref).length + " periods decoded");
  console.log("roundtrip " + label + ": " + cs.payloads.length + " uplinks, " + seen + " periods" +
    (fails ? "" : ", e.g. " + JSON.stringify(dec({ bytes: Array.from(Buffer.from(cs.payloads[0], "hex")) }).data.periods[0])));
});
console.log(fails ? fails + " FAILED" : "roundtrip: all passed");
process.exit(fails ? 1 : 0);
