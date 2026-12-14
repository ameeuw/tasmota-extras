#######################################################################
# LP UART SML: the full config page (/lp_uart_sml)
#
# Not imported: lp_uart_sml_config.be compiles this file with compile() when
# the page is requested and drops it afterwards, so its HTML/JS/CSS doesn't
# stay in the heap. The live values (GET ?st=1) and the actions (POST) are
# handled by lp_uart_sml_config.be.
#
# The page's JS/CSS is plain text in this file (no external resources) and
# is sent in chunks.
#######################################################################
import webserver

class lp_uart_sml_page_class
  # LP RAM symbols with a known purpose: [group, title, what it holds, written by, bytes per entry]
  static PURPOSE = {
    "ulp_obis_configs": ["config", "OBIS table", "OBIS code, unit and scaler per entry", "Berry (this page, JSON restore)", 8],
    "ulp_obis_raw": ["results", "Values", "raw value per table entry (int64; value = raw × 10^meter scaler)", "LP core", 8],
    "ulp_sml_sec_index": ["results", "secIndex", "meter seconds counter (SML_Time) of the last telegram that had one", "LP core", 4],
    "ulp_sml_sec_flags": ["results", "secIndex flags", "bit 0: last good telegram had a secIndex, bit 1: seen since load", "LP core", 4],
    "ulp_sml_frame_count": ["results", "Telegrams OK", "+1 per telegram with a good CRC", "LP core", 4],
    "ulp_sml_unexpected_count": ["results", "Bad bytes", "unexpected bytes since the last good telegram", "LP core", 4],
    "ulp_sml_crc_error_count": ["results", "CRC rejects", "telegrams dropped for a bad CRC", "LP core", 4],
    "ulp_sml_unexpected_total": ["results", "Bad bytes (total)", "unexpected bytes since load", "LP core", 4],
    "ulp_obis_seen_mask": ["results", "Seen mask", "bit i: entry i was in the last good telegram", "LP core", 4],
    "ulp_obis_scalers": ["results", "Meter scalers", "scaler the meter sent per entry (int8, 10 used)", "LP core", 1],
    "ulp_learn": ["results", "Learn ring", "last 8 codes seen but not in the table: OBIS, unit, scaler, raw int64", "LP core", 16],
    "ulp_learn_valid": ["results", "Learn valid mask", "bit k: learn slot k came from a telegram with a good CRC", "LP core", 4],
    "ulp_lp_load_stamp": ["config", "Load stamp", "UTC time of the last ULP.load", "Berry (after load)", 4],
    "ulp_obis_hist_mode": ["config", "History modes", "per entry: 0 auto, 1 off, 2 counter, 3 profile (used at the ring start)", "Berry", 1],
    "ulp_hist": ["results", "History ring", "header (indexes, interval, calibration, columns) + one record per interval", "LP core (records), Berry (read index, settings)", 0],
    "ulp_sml_sec_lt": ["results", "secIndex LP time", "LP timer (ticks >> 8) when the last secIndex arrived", "LP core", 4],
    "ulp_lp_heartbeat": ["internal", "Heartbeat", "+1 per pass of the LP main loop (alive check)", "LP core", 4],
    "ulp_lp_stack_floor": ["internal", "Stack floor", "end of the static data; the stack below __stack_top is painted from here", "LP core", 4],
    "ulp_lp_uart_invert": ["config", "RX invert", "bit 0: invert the LP UART RX signal (applied by the LP core on its next pass)", "Berry (JSON restore, this page)", 4],
    "ulp_lp_uart_inv_state": ["results", "RX invert state", "rxd_inv bit read back from the LP UART | 0x100 once the LP core ran", "LP core", 4],
    "ulp_lp_sml_version": ["code", "Version word", "interface version 0x534D4C04, checked before attaching", "ULP.load (read-only)", 4],
    "ulp_hal": ["internal", "LP UART state", "UART HAL context of the IDF LP UART driver", "LP core", 4]
  }
  # Meter profiles: [title, [[obis hex, name, unit, scaler], ...]]. Typical
  # codes; check them against your meter with learn mode.
  static PROFILES = [
    ["eHZ / generic (1.8.0, 2.8.0, 16.7.0)", [["0100010800ff", "Import", 30, -1], ["0100020800ff", "Export", 30, -1], ["0100100700ff", "Power", 27, 0]]],
    ["Honeywell (Elster) AS2020", [["0100010800ff", "Import", 30, -2], ["0100020800ff", "Export", 30, -2], ["0100100700ff", "Power", 27, 0]]],
    ["EasyMeter Q3A", [["0100010800ff", "Import", 30, -1], ["0100010801ff", "Import_T1", 30, -1], ["0100010802ff", "Import_T2", 30, -1],
                       ["0100100700ff", "Power", 27, -2], ["0100240700ff", "Power_L1", 27, -2], ["0100380700ff", "Power_L2", 27, -2], ["01004c0700ff", "Power_L3", 27, -2]]],
    ["ISKRA MT175", [["0100010800ff", "Import", 30, -1], ["0100010801ff", "Import_T1", 30, -1], ["0100010802ff", "Import_T2", 30, -1],
                     ["0100020800ff", "Export", 30, -1], ["0100100700ff", "Power", 27, 0],
                     ["0100240700ff", "Power_L1", 27, 0], ["0100380700ff", "Power_L2", 27, 0], ["01004c0700ff", "Power_L3", 27, 0]]],
    ["Loopback demo (eHZ + AS2020 test telegrams)", [["0100010800ff", "Import", 30, -2], ["0100010801ff", "Import_T1", 30, -1],
                                           ["0100010802ff", "Import_T2", 30, -1], ["0100020800ff", "Export", 30, -2],
                                           ["01000f0700ff", "Power_abs", 27, -1], ["0100100700ff", "Power", 27, 0]]]
  ]
  static GROUPS = [["config", "Configuration (Berry → LP core)"], ["results", "Results (LP core → Berry)"], ["internal", "LP core internals"]]
  static COLORS = {"code": "#6b7280", "config": "#3b82f6", "results": "#22c55e", "internal": "#f59e0b", "static": "#b45309", "stack": "#a855f7", "shared": "#374151"}
  static LP_WORDS = 2048      # CONFIG_ULP_COPROC_RESERVE_MEM / 4

  #####################################################################
  # LP RAM map from the ulp2berry symbol table
  #####################################################################

  # All symbols as [name, word, length, is_lp_ram], sorted by address
  def symbols()
    import json
    var syms = json.load('{{symbols | json}}')
    var out = []
    for name:syms.keys()
      var s = syms[name]
      var w = s["address"]
      var lp = false
      if w == 0x50000000 w = 0 end      # base address isn't shifted by ulp2berry
      if w >= 0 && w <= self.LP_WORDS lp = true end
      out.push([name, w, s["length"], lp, s["address"]])
    end
    # insertion sort by word (short list)
    for i:1..size(out)-1
      var k = out[i]
      var j = i - 1
      while j >= 0 && out[j][1] > k[1]
        out[j+1] = out[j]
        j -= 1
      end
      out[j+1] = k
    end
    return out
  end

  # Regions covering the whole LP RAM: [kind, title, holds, writer, from word, words, entry bytes, symbol]
  def regions()
    var syms = self.symbols()
    var vars = []
    var stack_top = self.LP_WORDS - 4
    for s:syms
      if !s[3] continue end
      if s[0] == "ulp___stack_top" stack_top = s[1] continue end
      if s[0] == "ulp___mtvec_base" || s[0] == "ulp_reset_vector" continue end
      vars.push(s)
    end
    var r = []
    var pos = 0
    if size(vars) > 0
      r.push(["code", "Code + constants", ".vector, .text, .rodata: the LP program (identifies the binary)", "ULP.load", 0, vars[0][1], 0, ""])
      pos = vars[0][1]
    end
    for s:vars
      if s[1] > pos
        r.push(["static", "Not exported", "parser/driver variables and constants without a ulp_ symbol", "LP core / binary", pos, s[1] - pos, 0, ""])
      end
      var p = self.PURPOSE.find(s[0])
      if p == nil
        r.push(["internal", s[0][4..], "exported LP variable", "LP core", s[1], s[2], 4, s[0]])
      else
        r.push([p[0], p[1], p[2], p[3], s[1], s[2], p[4], s[0]])
      end
      pos = s[1] + s[2]
    end
    if stack_top > pos
      r.push(["stack", "Stack (+ a few static bytes)", "free RAM for the LP stack; it grows down from the top", "LP core", pos, stack_top - pos, 0, ""])
    end
    r.push(["shared", "Shared config", "ulp_lp_core_memory_shared_cfg_t (IDF, HP ↔ LP)", "IDF", stack_top, self.LP_WORDS - stack_top, 0, ""])
    return r
  end

  static def addr(w)
    return format("0x%08X", 0x50000000 + w * 4)
  end

  def send_memory_map()
    var regs = self.regions()
    var total = self.LP_WORDS
    webserver.content_send("<fieldset><legend><b>&nbsp;LP RAM&nbsp;</b></legend>")
    webserver.content_send(f"<div class=mm>")
    for g:regs
      var pct = g[5] * 100.0 / total
      var tip = f"{g[1]}: {self.addr(g[4])}..{self.addr(g[4] + g[5]) } ({g[5] * 4} B)"
      webserver.content_send(f"<div style='flex:{pct:.3f};background:{self.COLORS[g[0]]}' title='{tip}'></div>")
    end
    webserver.content_send(f"</div><div class=ml><span>{self.addr(0)}</span><span>{total * 4} B</span><span>{self.addr(total)}</span></div>")
    # grouped table
    webserver.content_send("<table class=r><tr><th>Region</th><th>Holds</th><th>Written by</th><th>Words / address</th><th>Size</th><th>Live</th></tr>")
    var order = []
    for g:self.GROUPS order.push(g) end
    order.push(["code", "LP program"])
    for grp:order
      var first = true
      for g:regs
        var kind = g[0]
        var in_grp = kind == grp[0] || (grp[0] == "internal" && (kind == "stack" || kind == "shared" || kind == "static"))
        if !in_grp continue end
        if first
          webserver.content_send(f"<tr class=g><td colspan=6>{grp[1]}</td></tr>")
          first = false
        end
        var entries = ""
        if g[6] > 0 && g[5] * 4 > g[6]
          entries = f", {g[5] * 4 / g[6]} entries"
        end
        var live = ""
        if g[7] == "ulp_sml_frame_count" live = "<span id=m_ok>–</span>" end
        if g[7] == "ulp_sml_unexpected_count" live = "<span id=m_bad>–</span>" end
        if g[7] == "ulp_obis_configs" live = "<span id=m_cfg></span>" end
        if g[7] == "ulp_sml_crc_error_count" live = "<span id=m_crc>–</span>" end
        if g[7] == "ulp_sml_unexpected_total" live = "<span id=m_badt>–</span>" end
        if g[7] == "ulp_lp_heartbeat" live = "<span id=m_hb>–</span>" end
        if kind == "stack" live = "<span id=m_stk>–</span>" end
        webserver.content_send(f"<tr><td><span class=k style='background:{self.COLORS[kind]}'></span>{g[1]}</td><td>{g[2]}</td><td>{g[3]}</td><td>{g[4]}..{g[4] + g[5] - 1}<br><small>{self.addr(g[4])}</small></td><td>{g[5] * 4} B{entries}</td><td>{live}</td></tr>")
      end
    end
    webserver.content_send("</table>")
    # raw symbol list
    webserver.content_send("<details><summary>Advanced: raw symbol table (ulp2berry)</summary><table class=r><tr><th>Symbol</th><th>Word</th><th>Address</th><th>Length (words)</th><th>Where</th></tr>")
    for s:self.symbols()
      var where = s[3] ? "LP RAM" : "HP side (flash/peripheral)"
      var a = s[3] ? self.addr(s[1]) : format("0x%08X", s[4])
      var word = s[3] ? str(s[1]) : ""
      webserver.content_send(f"<tr><td>{s[0]}</td><td>{word}</td><td>{a}</td><td>{s[2]}</td><td>{where}</td></tr>")
    end
    webserver.content_send("</table></details></fieldset>")
  end

  #####################################################################
  # Page
  #####################################################################

  def send_page()
    import json
    import lp_uart_sml
    var sml = lp_uart_sml.lp_uart_sml
    var cls = lp_uart_sml.lp_uart_sml_class

    webserver.content_start("LP UART SML")
    webserver.content_send_style()
    webserver.content_send("<style>")
    # @@CSS begin {% raw %}
    webserver.content_send("#tb td{padding:2px 2px;vertical-align:top}\n#tb input,#tb select{padding:3px;margin:0}\n.c-ob{width:9em}.c-nm{width:7em}.c-un{width:9em}.c-sc{width:4.6em}.c-hm{width:6.5em}.c-vl{min-width:9em}\n.sm{width:auto!important;line-height:1.7rem!important;font-size:1rem!important;padding:0 .6em!important}\n.oh,.pv{display:block;font-size:.8em;opacity:.75;white-space:nowrap}\n.uo{margin-top:2px!important}\n.bad{outline:2px solid #d43535}\n#err{display:none;border:1px solid #d43535;border-radius:4px;padding:4px 8px;margin:6px 0;color:#f06060}\n#msg{min-height:1.2em;color:#47c266;margin:4px 0}\n.mm{display:flex;height:26px;border-radius:4px;overflow:hidden;margin:8px 0 2px}\n.mm div{min-width:3px;border-right:1px solid var(--c_bg)}\n.ml{display:flex;justify-content:space-between;font-size:.75em;opacity:.7}\ntable.r{width:100%;border-collapse:collapse}\n")
    webserver.content_send("table.r td,table.r th{padding:2px 4px;text-align:left;vertical-align:top;font-weight:normal}\ntable.r th{opacity:.75}\ntable.r tr.g td{font-weight:bold;padding-top:8px}\n.k{display:inline-block;width:.9em;height:.9em;border-radius:2px;vertical-align:middle;margin-right:4px}\n.stale{color:#f06060;font-weight:bold}.okc{color:#47c266}\n.row2{display:flex;gap:6px;align-items:center}\n.row2>*{flex:1}\nfieldset{margin-bottom:10px}\ndetails summary{cursor:pointer;margin:6px 0}\n")
    # @@CSS end {% endraw %}
    webserver.content_send("</style>")

    # --- OBIS table
    webserver.content_send("<fieldset><legend><b>&nbsp;OBIS table&nbsp;</b></legend>")
    if !sml.lp_running
      var why = sml.uart_error != nil ? sml.uart_error : "LP core not started"
      webserver.content_send(f"<p class=stale>LP core not running: {webserver.html_escape(why)}</p>")
    end
    webserver.content_send("<p><small>Codes as <code>1-0:1.8.0*255</code>, <code>1.8.0</code> or hex <code>0100010800ff</code>. SML telegrams carry their own scaler; the LP core uses the meter's. The scaler set here is the one you expect and drives the preview.</small></p>")
    webserver.content_send("<table style='width:100%'><thead><tr><th>OBIS</th><th>Name</th><th>Unit</th><th>Scaler</th><th title='History: counter = 32-bit delta per interval, profile = 16-bit mean/min/max in this scaler'>History</th><th>Value</th><th></th></tr></thead><tbody id=tb></tbody></table>")
    webserver.content_send("<p class=row2><select id=ps><option value=''>empty row</option>")
    for p:cls.PRESETS
      webserver.content_send(f"<option value='{p[0]}'>{p[4]}</option>")
    end
    webserver.content_send("</select><button type=button id=addb class='button sm' onclick='preset()'>Add</button></p>")
    webserver.content_send("<p><small id=cnt></small> <small id=dty style='display:none' class=stale>· unsaved changes</small></p>")
    webserver.content_send("<div id=err></div><div id=msg></div>")
    webserver.content_send("<button type=button class='button bgrn' onclick='save()'>Save</button>")
    webserver.content_send("</fieldset>")

    # --- history ring
    webserver.content_send("<fieldset><legend><b>&nbsp;History (LP RAM ring)&nbsp;</b></legend>")
    webserver.content_send("<p><small>One record per interval, kept by the LP core while the HP core sleeps: counters (Wh, varh) as the value at the interval end, W/V/A/Hz as mean/min/max in the row's scaler (16 bit: ±32767 × scaler). Changing the codes, modes or interval restarts the ring and drops unread records.</small></p>")
    webserver.content_send("<div class=mm id=hbar style='background:var(--c_frm)'><div id=hfill style='flex:0;background:#3b82f6'></div><div style='flex:1'></div></div><div class=ml><span id=h_fill>–</span><span id=h_cap></span></div>")
    webserver.content_send("<table class=r>")
    for r:[["h_run", "State"], ["h_rec", "Unread records"], ["h_old", "Oldest / newest"], ["h_ovf", "Overflows"], ["h_time", "Time source"], ["h_cols", "Columns"], ["h_wake", "Wake HP"], ["h_dr", "Last drain"]]
      webserver.content_send(f"<tr><th>{r[1]}</th><td id={r[0]}>–</td></tr>")
    end
    webserver.content_send("</table>")
    webserver.content_send(f"<p class=row2><label>Interval (s) <input id=hiv type=number min=10 max=86400 value={sml.hist_interval}></label><label>Wake HP at (%, 0 = off) <input id=hwk type=number min=0 max=100 value={sml.hist_wake}></label><button type=button class='button sm' onclick='hcfg()'>Save</button></p>")
    webserver.content_send("<p><button type=button class='button bgrn' onclick='drn()'>Drain now</button></p><pre id=hj style='display:none;max-height:20em;overflow:auto;font-size:.75em;white-space:pre-wrap'></pre>")
    webserver.content_send("</fieldset>")

    # --- learn mode
    webserver.content_send("<fieldset><legend><b>&nbsp;Learn: seen in telegrams, not in the table&nbsp;</b></legend>")
    webserver.content_send("<p><small>The LP core keeps the last 8 numeric codes it saw that aren't configured (or are, with another unit). Only telegrams with a good CRC count.</small></p>")
    webserver.content_send("<table class=r><thead><tr><th>OBIS</th><th>Meaning</th><th>Unit</th><th>Raw × scaler</th><th>Value</th><th></th></tr></thead><tbody id=ln><tr><td colspan=6>–</td></tr></tbody></table>")
    webserver.content_send("</fieldset>")

    # --- profiles, import, export
    webserver.content_send("<fieldset><legend><b>&nbsp;Profiles, import, export&nbsp;</b></legend>")
    webserver.content_send("<p class=row2><select id=pf>")
    var pi = 0
    for p:self.PROFILES
      webserver.content_send(f"<option value={pi}>{p[0]}</option>")
      pi += 1
    end
    webserver.content_send("</select><button type=button class='button sm' onclick='prof()'>Load profile</button></p>")
    webserver.content_send("<p class=row2><button type=button class='button sm' onclick='exp()'>Export table (JSON)</button>")
    webserver.content_send("<button type=button class='button sm' onclick='eb(\"imf\").click()'>Import table (JSON)</button><input type=file id=imf accept='.json,application/json' style='display:none' onchange='imp(this)'></p>")
    webserver.content_send("<p><small>Loading a profile or importing only fills the table above; press Save to apply it.</small></p>")
    webserver.content_send("</fieldset>")

    # --- diagnostics
    webserver.content_send("<fieldset><legend><b>&nbsp;Diagnostics&nbsp;</b></legend><table class=r>")
    webserver.content_send("<tr><th>LP core</th><td id=d_run>–</td></tr>")
    webserver.content_send("<tr><th>Heartbeat</th><td id=d_hb>–</td></tr>")
    var chk = sml.uart_invert ? " checked" : ""
    webserver.content_send(f"<tr><th>LP UART</th><td>RX GPIO{sml.UART_RX}, TX GPIO{sml.UART_TX}, {sml.UART_BAUD} 8N1 <label title='Invert the RX signal (read heads with inverted output). Applied live and saved; the table and the history ring stay.'><input type=checkbox id=inv onchange='inv(this.checked)'{chk}> invert RX</label> <small id=d_inv></small></td></tr>")
    webserver.content_send("<tr id=d_hrow style='display:none'><th>Hint</th><td id=d_hint class=stale></td></tr>")
    webserver.content_send("<tr><th>Telegrams OK</th><td id=d_ok>–</td></tr>")
    webserver.content_send("<tr><th>CRC rejects</th><td id=d_crc>–</td></tr>")
    webserver.content_send("<tr><th>Bad bytes</th><td id=d_bad>–</td></tr>")
    webserver.content_send("<tr><th>Last good telegram</th><td id=d_age>–</td></tr>")
    webserver.content_send("<tr><th>Meter time</th><td id=d_sec>–</td></tr>")
    webserver.content_send("<tr><th>LP stack</th><td id=d_stk>–</td></tr>")
    webserver.content_send("<tr><th>Table from</th><td id=d_src>–</td></tr></table>")
    webserver.content_send("<p class=row2><button type=button class='button sm' onclick='tst(\"\")' title='Loopback: GPIO7 -> GPIO4'>Send eHZ telegram</button>")
    webserver.content_send("<button type=button class='button sm' onclick='tst(\"as2020\")' title='Loopback: GPIO7 -> GPIO4. secIndex, counter and power move on every send'>Send AS2020 telegram</button>")
    webserver.content_send("<button type=button class='button sm' onclick='tst(\"crc\")'>Send bad CRC</button>")
    webserver.content_send("<button type=button class='button sm' onclick='tst(\"junk\")'>Send garbage</button></p>")
    webserver.content_send("<p><button type=button class='button bred' onclick='rel()'>Reload LP core</button></p>")
    webserver.content_send("</fieldset>")

    # --- LP RAM
    self.send_memory_map()

    # --- data + script
    var units = []
    for k:cls.UNITS.keys() units.push([k, cls.UNITS[k][0], cls.UNITS[k][1]]) end
    # common units first, in this order
    var first = [30, 27, 32, 29, 31, 28, 35, 33, 44]
    var u_sorted = []
    for c:first u_sorted.push([c, cls.UNITS[c][0], cls.UNITS[c][1]]) end
    for u:units
      if first.find(u[0]) == nil u_sorted.push(u) end
    end
    var t = []
    for e:sml.get_table()
      t.push({"obis": e["obis"], "name": e["name"], "unit": e["unit"], "scaler": e["scaler"], "hist": e["hist"]})
    end
    var d = {"t": t, "u": u_sorted, "p": cls.PRESETS, "pr": self.PROFILES, "n": sml.num_configs(), "f": sml.CONFIG_FILE, "st": sml.lp_state, "stale": sml.STALE_S}
    webserver.content_send("<script>var D=" + json.dump(d) + ";\n")
    # @@JS begin {% raw %}
    webserver.content_send("var dirty=0,S={},PH={};\nD.p.forEach(function(p){PH[p[0]]=p});\nfunction eb(i){return document.getElementById(i)}\nfunction qs(e,c){return e.querySelector(c)}\nfunction esc(s){return String(s).replace(/[&<>'\"]/g,function(c){return '&#'+c.charCodeAt(0)+';'})}\nvar SUP={'-':'⁻','0':'⁰','1':'¹','2':'²','3':'³','4':'⁴','5':'⁵','6':'⁶','7':'⁷','8':'⁸','9':'⁹'};\nfunction p10(n){return '10'+String(n).split('').map(function(c){return SUP[c]}).join('')}\nfunction h2t(h){var b=[];for(var i=0;i<12;i+=2)b.push(parseInt(h.substr(i,2),16));return b[0]+'-'+b[1]+':'+b[2]+'.'+b[3]+'.'+b[4]+'*'+b[5]}\nfunction h2s(h){var t=h2t(h);return t.indexOf('1-0:')==0&&/\\*255$/.test(t)?t.slice(4,-4):t}\nfunction t2h(s){s=s.replace(/\\s/g,'').toLowerCase();if(/^[0-9a-f]{12}$/.test(s))return s;\nvar m=s.match(/^(?:(\\d{1,3})-(\\d{1,3}):)?(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})(?:[*&](\\d{1,3}))?$/);if(!m)return null;\n")
    webserver.content_send("var v=[m[1]||1,m[2]||0,m[3],m[4],m[5],m[6]||255],o='';\nfor(var i=0;i<6;i++){var n=+v[i];if(n>255)return null;o+=(n<16?'0':'')+n.toString(16)}return o}\nfunction usym(u){for(var i=0;i<D.u.length;i++)if(D.u[i][0]==u)return D.u[i][1];return ''}\nfunction uopt(u){var h='',f=0;D.u.forEach(function(x){h+='<option value='+x[0]+(x[0]==u?' selected':'')+'>'+x[0]+' – '+(x[1]||'–')+' – '+x[2]+'</option>';if(x[0]==u)f=1});\nreturn h+'<option value=o'+(f?'':' selected')+'>other (enter code)</option>'}\nfunction sopt(s){var h='';for(var i=-3;i<=3;i++)h+='<option value='+i+(i==s?' selected':'')+'>'+p10(i)+'</option>';\nif(s<-3||s>3)h+='<option value='+s+' selected>'+p10(s)+'</option>';return h}\nfunction rows(){return Array.prototype.slice.call(eb('tb').rows)}\nfunction eff(u){return [30,32,31].indexOf(u)>=0?'counter':[27,29,28,35,33,44].indexOf(u)>=0?'profile':'off'}\nfunction hopt(m){return ['auto','off','counter','profile'].map(function(x){return '<option value='+x+(x==m?' selected':'')+'>'+x+'</option>'}).join('')}\nfunction dflt(h){return PH[h]?PH[h][1]:'OBIS_'+h2s(h).replace(/[.\\-:*]/g,'_')}\n")
    webserver.content_send("function add(e,quiet){if(rows().length>=D.n){err(['Table full: all '+D.n+' slots are used. Delete a row first.']);return null}\nvar tr=document.createElement('tr');\ntr.innerHTML='<td class=c-ob><input class=ob value=\"'+esc(e.obis?h2s(e.obis):'')+'\" placeholder=\"1-0:1.8.0*255\"><small class=oh></small></td>'\n+'<td class=c-nm><input class=nm value=\"'+esc(e.name||'')+'\" maxlength=24></td>'\n+'<td class=c-un><select class=un>'+uopt(e.unit||30)+'</select><input class=uo type=number min=1 max=255 value=\"'+(e.unit||'')+'\"></td>'\n+'<td class=c-sc><select class=sc>'+sopt(e.scaler||0)+'</select></td>'\n+'<td class=c-hm><select class=hm>'+hopt(e.hist||'auto')+'</select></td>'\n+'<td class=c-vl><span class=v>–</span><small class=pv></small></td>'\n+'<td><button type=button class=\"button bred sm\" title=\"Delete row\">✕</button></td>';\neb('tb').appendChild(tr);\ntr.addEventListener('input',function(){upd(tr);chg()});\n")
    webserver.content_send("qs(tr,'.ob').addEventListener('change',function(){var h=t2h(this.value);if(h&&PH[h]&&!qs(tr,'.nm').value){var p=PH[h];qs(tr,'.nm').value=p[1];qs(tr,'.un').value=p[2];qs(tr,'.sc').innerHTML=sopt(p[3]);upd(tr)}});\nqs(tr,'button').onclick=function(){tr.remove();chg();cnt()};\nupd(tr);cnt();if(!quiet)chg();return tr}\nfunction unit(tr){var s=qs(tr,'.un').value;return s=='o'?parseInt(qs(tr,'.uo').value):+s}\nfunction upd(tr){var ob=qs(tr,'.ob'),h=t2h(ob.value),oh=qs(tr,'.oh');\nob.classList.toggle('bad',!h&&ob.value!='');\noh.textContent=h?(/^[0-9a-f]{12}$/i.test(ob.value.trim())?h2t(h):h):(ob.value?'not a valid OBIS code':'e.g. 1.8.0 or 0100010800ff');\nqs(tr,'.nm').placeholder=h?dflt(h):'Name';qs(tr,'.hm').options[0].textContent='auto ('+eff(unit(tr))+')';\nqs(tr,'.uo').style.display=qs(tr,'.un').value=='o'?'':'none';\nvar sc=+qs(tr,'.sc').value,u=unit(tr),sy=usym(u)||('unit '+(u||'?')),st=h&&S[h],v=qs(tr,'.v'),pv=qs(tr,'.pv'),d=sc<0?-sc:0;\n")
    webserver.content_send("if(st){var ms=st[2]==null?sc:st[2];v.textContent=st[0].toFixed(Math.max(d,ms<0?-ms:0))+' '+sy;v.title=st[1]==null?'not in a telegram since load':'updated '+st[1]+' s ago';\nvar raw=Math.round(st[0]/Math.pow(10,ms));pv.innerHTML=esc('raw '+raw+' × '+p10(ms)+' = '+(raw*Math.pow(10,ms)).toFixed(ms<0?-ms:0)+' '+sy+' · '+(st[1]==null?'not seen yet':st[1]+' s ago'))\n+(st[2]!=null&&st[2]!=sc?' <span class=stale>meter sends '+p10(st[2])+'</span>':'')}\nelse{v.textContent='–';v.title='';pv.textContent='e.g. raw 1234567 × '+p10(sc)+' = '+(1234567*Math.pow(10,sc)).toFixed(d)+' '+sy}}\nfunction chg(){dirty=1;eb('dty').style.display=''}\nfunction cnt(){var n=rows().length;eb('cnt').textContent=n+' of '+D.n+' slots used, '+(D.n-n)+' free';eb('addb').disabled=n>=D.n}\nfunction rd(){var t=[],e=[],so={},sn={},rs=rows();\nif(rs.length>D.n)e.push('Table full: '+rs.length+' rows, only '+D.n+' slots.');\n")
    webserver.content_send("rs.forEach(function(tr,i){var r='Row '+(i+1)+': ',ob=qs(tr,'.ob').value,h=t2h(ob),nm=qs(tr,'.nm').value.trim(),u=unit(tr),sc=+qs(tr,'.sc').value;\nif(!h){e.push(r+'OBIS “'+ob+'” is not valid (use 1-0:1.8.0*255, 1.8.0 or 0100010800ff).');return}\nif(so[h])e.push(r+'OBIS '+h2t(h)+' is already in row '+so[h]+'.');so[h]=i+1;\nif(!nm)nm=dflt(h);\nif(!/^[A-Za-z0-9_]{1,24}$/.test(nm))e.push(r+'name “'+nm+'” must be 1..24 letters, digits or _.');\nelse if(sn[nm])e.push(r+'name “'+nm+'” is already used in row '+sn[nm]+'.');sn[nm]=i+1;\nif(!(u>=1&&u<=255))e.push(r+'unit must be a DLMS unit code 1..255.');\nt.push({obis:h,name:nm,unit:u,scaler:sc,hist:qs(tr,'.hm').value})});return {t:t,e:e}}\nfunction err(l){var b=eb('err');b.innerHTML=l.map(esc).join('<br>');b.style.display=l.length?'block':'none';if(l.length)eb('msg').textContent=''}\nfunction msg(s){err([]);eb('msg').textContent=s}\n")
    webserver.content_send("function post(o,cb){var f=new URLSearchParams(o);fetch('/lp_uart_sml',{method:'POST',body:f}).then(function(r){return r.json()}).then(cb).catch(function(x){err(['Request failed: '+x])})}\nfunction save(){var r=rd();if(r.e.length){err(r.e);return}\npost({a:'save',t:JSON.stringify(r.t)},function(j){if(j.ok){dirty=0;eb('dty').style.display='none';msg('Saved: written to LP RAM (live) and '+D.f+'.');poll()}else err(j.err)})}\nfunction preset(){var s=eb('ps').value,e={};if(s){var p=PH[s];e={obis:p[0],name:p[1],unit:p[2],scaler:p[3]};\nif(rows().some(function(tr){return t2h(qs(tr,'.ob').value)==s})){err(['OBIS '+h2t(s)+' is already in the table.']);return}}\nvar tr=add(e);if(tr&&!s)qs(tr,'.ob').focus()}\nfunction inv(v){post({a:'inv',v:v?1:0},function(j){if(j.ok){msg('RX inversion '+(v?'on':'off')+': applied live and saved to '+D.f+'.');poll()}else err(j.err)})}\nfunction tst(k){post({a:'test',k:k},function(j){if(j.ok)msg('Sent '+j.bytes+' bytes ('+j.kind+') on GPIO7.');else err(j.err)})}\n")
    webserver.content_send("function rel(){if(confirm('Reload the LP core?\\nThis loads the binary again and resets LP RAM: values and counters start from 0, the table is restored from '+D.f+'.'))\npost({a:'reload'},function(j){if(j.ok)location.reload();else err(j.err)})}\nfunction ago(s){return s==null?'none since '+(D.st=='attached'?'attach':'load'):s<90?s+' s ago':s<5400?Math.round(s/60)+' min ago':Math.round(s/3600)+' h ago'}\nfunction dur(s){return s<90?s+' s':s<5400?Math.round(s/60)+' min':(s/3600).toFixed(1)+' h'}\nfunction st(id,t,c){var e=eb(id);if(e){e.textContent=t;if(c!==undefined)e.className=c}}\nfunction dg(d){var r;if(!d.running)r=['not running'+(d.uart_error?': '+d.uart_error:''),'stale'];\nelse if(d.state=='attached')r=['running since '+(d.loaded_utc?new Date(d.loaded_utc*1000).toLocaleString():'an earlier HP boot')+' – attached '+dur(d.since_s)+' ago, not reloaded','okc'];\n")
    webserver.content_send("else r=['freshly loaded '+dur(d.since_s)+' ago'+(d.note?' ('+d.note+')':'')+', table: '+d.source,'okc'];\nst('d_run',r[0],r[1]);\nst('d_hb',d.hb_rate==null?'–':d.hb_rate>0?'alive (+'+d.hb_rate+' loop passes/s)':'stopped',d.hb_rate===0?'stale':'okc');\nst('d_ok',d.frames);st('d_bad',d.bad_bytes+' since the last good telegram, '+d.bad_total+' since load');\nst('d_crc',d.crc);st('d_sec',d.sec_index==null?'no secIndex seen since load':'secIndex '+d.sec_index+(d.sec_last?' (last telegram)':' (not in the last telegram)'));\nst('d_age',ago(d.age)+(d.stale?' – stale (no telegram for more than '+D.stale+' s)':''),d.stale?'stale':'okc');\nst('d_stk','peak ≈'+d.stack_peak+' B used of '+d.stack_region+' B (high-water mark since load)');\nst('d_src',d.source);st('d_inv',d.invert_hw==null?'':d.invert_hw==d.invert?'(applied)':'(pending)');eb('d_hrow').style.display=d.hint?'':'none';st('d_hint',d.hint||'');st('m_ok',d.frames);st('m_bad',d.bad_bytes);st('m_crc',d.crc);st('m_badt',d.bad_total);st('m_hb',d.hb_rate==null?'':'+'+d.hb_rate+'/s');st('m_stk','peak '+d.stack_peak+' B')}\nvar L=[];\n")
    webserver.content_send("window.lrn=function(l){L=l||[];var b=eb('ln');if(!b)return;if(!L.length){b.innerHTML='<tr><td colspan=6>nothing yet – codes appear after the next good telegram</td></tr>';return}\nb.innerHTML=L.map(function(e,i){var p=PH[e.obis],sy=usym(e.unit),d=e.scaler<0?-e.scaler:0;\nreturn '<tr><td title=\"'+e.obis+'\">'+esc(h2s(e.obis))+'</td><td>'+esc(p?p[4].replace(/^\\S+ /,''):'unknown code')+'</td><td>'+e.unit+(sy?' ('+esc(sy)+')':'')+'</td><td>'+e.raw+' × '+p10(e.scaler)+'</td><td>'+esc(e.value)+' '+esc(sy)+'</td><td>'\n+(e.table_unit!=null?'<small class=stale>in the table with unit '+e.table_unit+'</small><br><button type=button class=\"button sm\" onclick=\"la('+i+')\">Fix unit</button>':'<button type=button class=\"button bgrn sm\" onclick=\"la('+i+')\">Add</button>')+'</td></tr>'}).join('')};\nfunction la(i){var e=L[i],tr=rows().filter(function(r){return t2h(qs(r,'.ob').value)==e.obis})[0];\n")
    webserver.content_send("if(tr){qs(tr,'.un').value=D.u.some(function(x){return x[0]==e.unit})?e.unit:'o';qs(tr,'.uo').value=e.unit;qs(tr,'.sc').innerHTML=sopt(e.scaler);upd(tr)}\nelse if(!add({obis:e.obis,name:dflt(e.obis),unit:e.unit,scaler:e.scaler}))return;\nsave()}\nfunction fill(t){eb('tb').innerHTML='';t.forEach(function(e){add({obis:t2h(String(e.obis))||'',name:e.name,unit:e.unit,scaler:e.scaler,hist:e.hist},1)});chg();cnt();rows().forEach(upd)}\nfunction prof(){var p=D.pr[eb('pf').value];if(rows().length&&!confirm('Replace the table with the profile “'+p[0]+'”? (not saved until you press Save)'))return;\nfill(p[1].map(function(x){return {obis:x[0],name:x[1],unit:x[2],scaler:x[3],hist:x[4]||'auto'}}));msg('Profile “'+p[0]+'” loaded. Check it, then press Save.')}\nfunction exp(){var r=rd();if(r.e.length){err(r.e);return}var a=document.createElement('a');\n")
    webserver.content_send("a.href=URL.createObjectURL(new Blob([JSON.stringify({version:1,table:r.t},null,1)],{type:'application/json'}));a.download='lp_uart_sml.json';document.body.appendChild(a);a.click();a.remove();msg('Exported '+r.t.length+' entries.')}\nfunction imp(inp){var f=inp.files[0];if(!f)return;var rd2=new FileReader();rd2.onload=function(){var j;try{j=JSON.parse(rd2.result)}catch(x){err(['Import: not valid JSON ('+x.message+').']);return}\nvar t=Array.isArray(j)?j:j&&j.table;if(!Array.isArray(t)||!t.every(function(e){return e&&typeof e=='object'&&'obis' in e})){err(['Import: expected {\"version\":1,\"table\":[{\"obis\":...,\"name\":...,\"unit\":...,\"scaler\":...}]}.']);return}\nif(t.length>D.n){err(['Import: '+t.length+' entries, only '+D.n+' slots.']);return}\n")
    webserver.content_send("fill(t);var r=rd();if(r.e.length)err(['Imported '+t.length+' entries with problems:'].concat(r.e));else msg('Imported '+t.length+' entries. Check them, then press Save.')};rd2.readAsText(f);inp.value=''}\nfunction tm(t){return t==null?'–':new Date(t*1000).toLocaleString()}\nfunction hs(h){if(!h||!h.running){st('h_run',h&&h.note?'stopped ('+h.note+')':'not running','stale');return}\nst('h_run','running, interval '+h.interval+' s, next record in '+dur(Math.max(0,h.next_s))+' · ring #'+h.epoch+(h.note?' ('+h.note+')':''),'okc');\neb('hfill').style.flex=h.fill/100;eb('hfill').nextSibling.style.flex=1-h.fill/100;st('h_fill',h.fill+' % full');st('h_cap',h.records+' of '+h.cap+' records ('+dur(h.cap*h.interval)+'), '+h.rec_bytes+' B each');\nst('h_rec',h.records+' ('+h.written+' written since the start)');st('h_old',tm(h.oldest)+' / '+tm(h.newest));\nst('h_ovf',h.overflows+(h.overflows?' records dropped (not drained in time)':''),h.overflows?'stale':'');\nst('h_time',h.time+' · LP timer '+h.lt_rate.toFixed(2)+' units/s');st('h_cols',h.cols.map(function(c){return c.name+' ('+c.mode+', '+p10(c.scaler)+')'}).join(', ')||'none');\nst('h_wake',h.wake_pct?'at '+h.wake_pct+' % ('+h.wake_at+' records), '+h.wakes+' wake requests sent':'off');\nst('h_dr',h.last_drain?tm(h.last_drain.utc)+': '+h.last_drain.records+' records '+(h.last_drain.published?'published (MQTT)':'printed (no MQTT)'):'none since boot')}\nfunction hcfg(){post({a:'hist',i:eb('hiv').value,w:eb('hwk').value},function(j){if(j.ok){msg('History settings saved.');poll()}else err(j.err)})}\nfunction drn(){post({a:'drain'},function(j){if(!j.ok){err(j.err);return}msg('Drained '+j.records+' records'+(j.published?', published on tele/…/SML_HIST.':' (no MQTT: printed to the console).'));\nvar p=eb('hj');p.style.display='';p.textContent=j.json.map(function(m){return JSON.stringify(JSON.parse(m),null,1)}).join('\\n');poll()})}\nvar pt;function poll(){clearTimeout(pt);fetch('/lp_uart_sml?st=1').then(function(r){return r.json()}).then(function(j){S=j.v;rows().forEach(upd);dg(j.d);lrn(j.l);hs(j.h)}).catch(function(){}).then(function(){clearTimeout(pt);pt=setTimeout(poll,2000)})}\nD.t.forEach(function(e){add(e,1)});cnt();poll();\n")
    # @@JS end {% endraw %}
    webserver.content_send("</script>")
    webserver.content_button(webserver.BUTTON_CONFIGURATION)
    webserver.content_stop()
  end

end

return lp_uart_sml_page_class
