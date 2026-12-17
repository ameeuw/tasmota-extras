# ferraris_ui.be -- web configuration UI for ferraris.be (Tasmota web server, Berry)
#
# Main menu button "Ferraris meter" -> /ferraris. The page itself (HTML+CSS+JS, no CDN) is
# streamed in 1 KB chunks from ferraris_ui.html (next to this file, i.e. inside ferraris.tapp
# when packed), so no big string is held in RAM.
#
# Routes (all answer JSON unless noted):
#   GET  /ferraris            the page
#   GET  /fer_cfg[?reload=1]  current config (reload=1 re-reads /ferraris.json = Revert)
#   GET  /fer_snap?mode=N     fresh JPEG (image/jpeg) at framesize N (default: configured).
#                             Light mode "read": the first request switches the light on and answers
#                             202 {"wait":ms}; ask again after that time for the lit picture
#   POST /fer_test  j=<json>  start an async test read with unsaved settings:
#                             {"rois":[[x,y,w,h]..],"rows":[..],"mode":10,"frames":1,"bgr":false,"thr":0.6}
#   GET  /fer_st              progress / result: {"busy","i","n","el","seq","err","heap","test","last",
#                             "acc" (accepted reading per row, null if the check is off),"st_writes"}
#   GET  /fer_crops.bmp       20x32 crops the model saw in the last test read (image/bmp)
#   POST /fer_save  j=<json>  write /ferraris.json (rois, rows, names, mode, frames, bgr, thr, auto,
#                             light, light_ms, plus the plausibility keys plaus, unit_wh, max_kw, dir,
#                             rebase, rebase_h, rebase_n, confirm, confirm_new)
#   POST /fer_acc   j=<json>  {"row":0,"value":"059505"}: accept a value by hand -> {"acc":[..]} or {"err"}
#   POST /fer_reset j=<json>  {"row":0} (or -1 = all rows): forget the accepted value -> {"acc":[..]}
#   POST /fer_lw_keys j=<json> {"deveui","joineui","appkey"} (hex): WRITE-ONLY, stores the LoRaWAN keys in
#                             the node's key file -> {"lw":<status>} or {"err"}; no route returns the keys
#   /fer_save also takes lw, lw_space, lw_hb (LoRaWAN on/off, minutes); /fer_cfg has "lwset" (effective
#   values), /fer_st has "lw" (status: keys yes/no, DevEUI, joined, last uplink, frame counter, error)

import webserver
import json

class FerrarisUI
  static PAGE = "ferraris_ui.html"
  var f                   # Ferraris instance

  def init(f)
    self.f = f
    tasmota.add_driver(self)
  end

  def web_add_main_button()
    webserver.content_send("<p></p><form id=but_fer style='display:block;' action='ferraris' method='get'><button>Ferraris meter</button></form>")
  end

  def web_add_handler()
    webserver.on("/ferraris", / -> self.page(), webserver.HTTP_GET)
    webserver.on("/fer_cfg", / -> self.h_cfg(), webserver.HTTP_GET)
    webserver.on("/fer_snap", / -> self.h_snap(), webserver.HTTP_GET)
    webserver.on("/fer_test", / -> self.h_test(), webserver.HTTP_POST)
    webserver.on("/fer_st", / -> self.h_st(), webserver.HTTP_GET)
    webserver.on("/fer_crops.bmp", / -> self.h_crops(), webserver.HTTP_GET)
    webserver.on("/fer_save", / -> self.h_save(), webserver.HTTP_POST)
    webserver.on("/fer_acc", / -> self.h_acc(), webserver.HTTP_POST)
    webserver.on("/fer_reset", / -> self.h_reset(), webserver.HTTP_POST)
    webserver.on("/fer_lw_keys", / -> self.h_lw_keys(), webserver.HTTP_POST)
  end

  def send_json(s, code)
    webserver.content_open(code != nil ? code : 200, "application/json")
    webserver.content_send(s)
    webserver.content_close()
  end

  # binary bodies: content_send(bytes) only passes NULs through for chunks >= 500 bytes
  # (smaller ones go through strlcpy), so send the buffer in one piece
  def send_bin(mime, b)
    webserver.content_open(200, mime)
    webserver.content_send(b)
    webserver.content_close()
  end

  def page()
    if !webserver.check_privileged_access() return nil end
    webserver.content_start("Ferraris meter")
    webserver.content_send_style()
    var fh
    var fn = self.f.file(self.PAGE)
    try
      fh = open(fn, "r")
      while true
        var s = fh.read(1024)
        if size(s) == 0 break end
        webserver.content_send(s)
      end
      fh.close()
    except .. as e, m
      if fh != nil fh.close() end
      webserver.content_send("<p>Missing " + webserver.html_escape(fn) + ": " + webserver.html_escape(str(m)) + "</p>")
    end
    webserver.content_button(webserver.BUTTON_MAIN)
    webserver.content_stop()
  end

  def cfg_json()
    var c = self.f.cfg
    import global
    # pset: effective plausibility settings (defaults for keys an older ferraris.json does not have)
    var ps = global.FerrarisPlaus.settings(c, size(c["rows"]))
    # lwset: effective LoRaWAN settings (the keys are never part of the config)
    return json.dump({"cfg": c, "src": self.f.cfg_src, "auto_s": self.f.auto_s, "busy": self.f.busy, "pset": ps,
                      "lwset": global.FerrarisLw.settings(c)})
  end

  def h_cfg()
    if !webserver.check_privileged_access() return nil end
    if webserver.has_arg("reload") && !self.f.busy
      self.f.load_cfg()
    end
    self.send_json(self.cfg_json())
  end

  def h_snap()
    if !webserver.check_privileged_access() return nil end
    var mode = nil
    if webserver.has_arg("mode")
      mode = int(webserver.arg("mode"))
      if self.f.MODES.find(mode) == nil mode = nil end
    end
    # The page may ask for two pictures at once (page load + LLM): all snapshots share the "snap" hold,
    # released 1 s after the last picture, or 5 s after the expected retry if the client never came back
    var w = self.f.light_hold("snap")
    self.f.light_release_in("snap", w + 5000)
    if w > 0
      self.send_json(json.dump({"wait": w}), 202)
      return nil
    end
    var jpg
    try
      jpg = self.f.snap_jpeg(mode)
    except .. as e, m
      log("FER: snap error " + str(e) + " " + str(m), 1)
    end
    self.f.light_release_in("snap", 1000)
    if jpg == nil || size(jpg) < 500
      webserver.content_open(503, "text/plain")
      webserver.content_send("camera error")
      webserver.content_close()
      return nil
    end
    self.send_bin("image/jpeg", jpg)
    jpg = nil
  end

  # parse + validate the j=<json> argument; returns map or nil (and answers the request)
  def arg_json()
    var p = webserver.has_arg("j") ? json.load(webserver.arg("j")) : nil
    if !isinstance(p, map)
      self.send_json('{"err":"bad json"}')
      return nil
    end
    var r = self.f.clean_rois(p.find("rois"))
    if r == nil || size(r) == 0 || size(r) > 24
      self.send_json('{"err":"bad rois"}')
      return nil
    end
    var rows = self.f.clean_rows(p.find("rows"), size(r))
    if rows == nil
      self.send_json('{"err":"rows must add up to the number of boxes"}')
      return nil
    end
    var mode = int(p.find("mode", self.f.cfg["mode"]))
    if self.f.MODES.find(mode) == nil
      self.send_json('{"err":"bad mode"}')
      return nil
    end
    var thr = real(p.find("thr", 0.6))
    if thr < 0 thr = 0.0 end
    if thr > 1 thr = 1.0 end
    var fr = int(p.find("frames", 1))
    if fr < 1 fr = 1 end
    if fr > 5 fr = 5 end
    var o = {"rois": r, "rows": rows, "mode": mode, "frames": fr, "bgr": p.find("bgr") == true, "thr": thr}
    if p.contains("names") && isinstance(p["names"], list) o["names"] = p["names"] end
    if p.contains("auto") o["auto"] = int(p["auto"]) end
    if p.contains("light")
      if self.f.LIGHT_MODES.find(p["light"]) == nil
        self.send_json('{"err":"bad light mode"}')
        return nil
      end
      o["light"] = p["light"]
    end
    if p.contains("light_ms")
      var lw = int(p["light_ms"])
      o["light_ms"] = lw < 0 ? 0 : (lw > 10000 ? 10000 : lw)
    end
    import global
    var pv = global.FerrarisPlaus.validate(p, size(rows))
    if pv[1] != nil
      self.send_json(json.dump({"err": pv[1]}))
      return nil
    end
    for k : pv[0].keys() o[k] = pv[0][k] end
    var lv = global.FerrarisLw.validate(p, global.FerrarisLw.settings(self.f.cfg))
    if lv[1] != nil
      self.send_json(json.dump({"err": lv[1]}))
      return nil
    end
    for k : lv[0].keys() o[k] = lv[0][k] end
    return o
  end

  def h_test()
    if !webserver.check_privileged_access() return nil end
    var o = self.arg_json()
    if o == nil return nil end
    if self.f.busy return self.send_json('{"err":"busy (a read is running)"}') end
    o["test"] = true
    o["defer"] = true
    self.f.test_crops = nil
    if self.f.read(o)
      self.send_json('{"ok":1}')
    else
      self.send_json(json.dump({"err": self.f.err}))
    end
  end

  def h_st()
    if !webserver.check_privileged_access() return nil end
    var f = self.f
    var n = f.job != nil ? size(f.job["rois"]) : 0
    var st = {"busy": f.busy, "test_run": f.job != nil && f.job["test"], "i": f.idx, "n": n,
              "el": f.busy ? tasmota.millis() - f.t0 : 0, "seq": f.test_seq, "err": f.err,
              "heap": tasmota.get_free_heap(), "auto_s": f.auto_s, "test": f.test, "last": f.last,
              "acc": f.plaus_status(), "st_writes": f.st_writes, "lw": f.lw.status()}
    self.send_json(json.dump(st))
  end

  def h_crops()
    if !webserver.check_privileged_access() return nil end
    var c = self.f.test_crops
    if c == nil || size(c) == 0
      webserver.content_open(404, "text/plain")
      webserver.content_send("no test crops")
      webserver.content_close()
      return nil
    end
    var b = self.f.mosaic(c, true)
    self.send_bin("image/bmp", b)
    b = nil
  end

  def h_save()
    if !webserver.check_privileged_access() return nil end
    var o = self.arg_json()
    if o == nil return nil end
    if self.f.busy return self.send_json('{"err":"busy (a read is running), try again"}') end
    var c = self.f.cfg
    var changed = json.dump(c["rois"]) != json.dump(o["rois"])
    var lm = self.f.light_mode()
    for k : o.keys() c[k] = o[k] end
    if !c.contains("auto") c["auto"] = 0 end
    if changed self.f.good = [] end
    self.f.save_cfg()
    if self.f.light_mode() != lm self.f.light_apply() end
    self.f.plaus_apply()                         # settings; rows changed -> accepted values reset
    if changed && self.f.plaus != nil self.f.plaus.reconfigured() self.f.plaus_persist() end
    var a = int(c["auto"])
    if a != self.f.auto_s
      # first read after one interval (FerrarisAuto reads at once; not wanted inside a handler)
      tasmota.remove_timer("ferraris_auto")
      self.f.auto_s = a
      if a > 0 tasmota.set_timer(a * 1000, / -> self.f.auto_tick(), "ferraris_auto") end
    end
    self.send_json(self.cfg_json())
  end

  # body j=<json> as a map, or nil (answered)
  def arg_map()
    var p = webserver.has_arg("j") ? json.load(webserver.arg("j")) : nil
    if !isinstance(p, map) self.send_json('{"err":"bad json"}') return nil end
    return p
  end

  def h_acc()
    if !webserver.check_privileged_access() return nil end
    var p = self.arg_map()
    if p == nil return nil end
    var v = p.find("value")
    var e = self.f.accept_row(int(p.find("row", -1)), v != nil ? str(v) : nil)
    if e != nil return self.send_json(json.dump({"err": e})) end
    self.send_json(json.dump({"acc": self.f.plaus_status()}))
  end

  def h_reset()
    if !webserver.check_privileged_access() return nil end
    var p = self.arg_map()
    if p == nil return nil end
    var i = int(p.find("row", -2))
    var e = self.f.reset_rows(i == -1 ? nil : i)
    if e != nil return self.send_json(json.dump({"err": e})) end
    self.send_json(json.dump({"acc": self.f.plaus_status()}))
  end

  # write-only: the keys go to the node's key file and are never sent back or logged
  def h_lw_keys()
    if !webserver.check_privileged_access() return nil end
    var p = self.arg_map()
    if p == nil return nil end
    var e = self.f.lw.set_keys(p)
    p = nil
    if e != nil return self.send_json(json.dump({"err": e})) end
    self.send_json(json.dump({"lw": self.f.lw.status()}))
  end
end

ferraris_ui = FerrarisUI(ferraris)
