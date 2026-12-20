# ferraris.be -- read the counter digits of a Ferraris meter
#
# Pipeline (Tasmota 15.5 with USE_BERRY_CAM + USE_BERRY_IMAGE + USE_BERRY_TF_LITE):
#   cam.get_image(img, img.RGB888)    sensor JPEG -> RGB888 (JPEGDEC, byte order R,G,B)
#   img.get_buffer(roi_descriptor)    affine nearest-neighbour crop+resize to 20x32x3
#   bytes -> float32 (raw 0..255)     dig-class11 is dynamic-range quantized: float32 in/out
#   TFL.input / TFL.output            11 softmax outputs: digits 0..9 + 10 = "not a digit"
#
# Files (works both as loose files in / and packed as ferraris.tapp, see README.md):
#   /ferraris.json                 live config, written by Save / FerrarisRois / FerrarisSet.
#                                  Always on the FS root: a .tapp archive is read-only.
#   <wd>ferraris_default.json      bundled default, used while /ferraris.json does not exist
#   /dig-class11_2000_s2_q.tflite  model; looked up on the FS root first, then in <wd>
#   <wd>ferraris_ui.be/.html       web UI
#   <wd> = tasmota.wd at load time: "/ferraris.tapp#" inside the archive, "" for loose files
#
# Config format (ferraris.json):
#   {"mode":10, "frames":1, "bgr":false, "rows":[6,6], "names":["I","II"], "thr":0.6, "auto":0,
#    "rois":[[x,y,w,h], ...], "model":"dig-class11_2000_s2_q.tflite"}
#   mode  = esp32-camera framesize (6 = 320x240, 8 = 400x296, 10 = 640x480, 11 = 800x600);
#           ROIs are in that frame's pixels
#   rows  = how many ROIs belong to each counter row (in ROI order, left to right)
#   names = display names of the rows (register I, II, ...)
#   rois  = top-left x,y and size w,h of each digit window; w:h should be about 20:32
#   thr   = confidence threshold 0..1: a digit below it (or "not a digit") is uncertain and the
#           row keeps the last good value of that digit position (kept in RAM, reset on ROI change)
#   model = model file name (optional; default above)
#   auto  = periodic read interval in s, started 60 s after boot (0 = off; set from the web UI)
#   light = illumination (the Tasmota light, e.g. the WS2812 strip): "read" (default) = on only
#           while a picture is taken, "on" = always on, "none" = not touched by the app
#   light_ms = "read" only: wait this long after switching the light on before the picture
#           (camera auto exposure must settle; default 2500)
#   plaus, unit_wh, max_kw, dir, rebase, rebase_h, rebase_n, confirm, confirm_new
#         = plausibility check of the readings (ferraris_plaus.be, README "Accepted reading")
#   lw, lw_space, lw_hb = LoRaWAN uplink of the accepted values (ferraris_lw.be, README "LoRaWAN uplink"):
#         on/off (default off), minimum spacing and heartbeat in minutes. Sent through the LoRaWAN app
#         (lorawan.tapp, global.lorawan), which owns the radio, keys and session; the keys are NOT here.
#
# Commands:
#   FerrarisRead            capture + classify all ROIs (async; result in log, published
#                           as {"Ferraris":{...}} and kept for FerrarisLast)
#   FerrarisLast            last result as JSON: rows (with last-good substitution; "?" = low
#                           confidence and no good value yet, "N" = not a digit and none yet),
#                           raw (as recognised), digits, conf (%), unc (indices of uncertain
#                           digits), ms, time
#   FerrarisSnap            write /ferraris_snap.jpg (sensor JPEG) and ferraris_crops.rgb
#                           (raw RGB888 mosaic of all model inputs, n*20 x 32) to the FS root
#   FerrarisRois [json]     show or replace the ROI list (saved to ferraris.json)
#   FerrarisSet {"k":v}     change mode/frames/bgr/rows/names/thr/auto (saved)
#   FerrarisAuto <sec>      periodic reading every <sec> seconds, 0 = off (runtime only)
#   FerrarisState           accepted reading per row (plausibility check)
#   FerrarisAccept<n> [v]   accept value v for row n (default: the last read of that row)
#   FerrarisReset<n>        forget the accepted value of row n (0 = all rows)
#   FerrarisLw              LoRaWAN status (no keys; LoRaWAN app installed/too old, joined, last uplink)
#   FerrarisLwSend          one LoRaWAN uplink of the accepted values now, handed to the LoRaWAN app
#                           (the spacing does not apply; its duty cycle and running reads still hold it back)
#
# Web UI: ferraris_ui.be (loaded at the end of this file) serves /ferraris.

import cam
import TFL
import json
import string

class Ferraris
  static MODEL = "dig-class11_2000_s2_q.tflite"     # default; override with "model" in the config
  static CFG_FILE = "/ferraris.json"                  # writable copy, always on the FS root
  static CFG_DEFAULT = "ferraris_default.json"        # read-only default next to this file (<wd>)
  static IN_W = 20
  static IN_H = 32
  static ARENA = 200000        # do not shrink: 64000 crashed in ESP-NN softmax scratch buffer (TFL "used_arena" 28 KB is misleading)
  static MODES = [6, 8, 10, 11]
  static TFL_BOOT_MS = 8000    # load the model this long after boot (before any camera use, no inference)
  static TFL_SETTLE_MS = 2000  # min. time between TFL.load and the first TFL.input
  static LIGHT_MODES = ["read", "on", "none"]
  static LIGHT_MS = 2500       # default settle time after light on (measured: 1.2 s too short, 2 s enough)
  static LIGHT_GUARD_MS = 20000  # light forced off this long after the settle time if nobody released it
  static STATE_FILE = "/ferraris_state.json"         # accepted values (plausibility check)
  static TIME_MIN = 1700000000 # utc below this: clock not set
  var wd                  # "/ferraris.tapp#" when loaded from the archive, "" for loose files
  var cfg, cfg_src        # cfg_src: file the config was read from (nil = built-in defaults)
  var cam_mode            # mode the camera was last set up with (nil = not yet)
  var frame               # img instance, reused
  var model, out, inbuf, tfl_ok
  var job                 # current read: {"rois","rows","mode","frames","bgr","thr","test"}
  var crops, idx, res, busy, tries, t0
  var last, auto_s, good
  var test, test_crops, test_seq, err
  var tfl_begun, tfl_t, tfl_stack   # TFL.begin done (never again in this VM), load time, task stack high-water
  var holds, lit_t        # light users (tag -> true); millis when the app switched the light on (nil = not on)
  var plaus, plaus_rows   # FerrarisPlaus instance (nil = check off); rows it was set up for
  var st_writes           # writes of STATE_FILE since boot
  var test_hook           # TEST ONLY: FerrarisInject works only after `Br ferraris.test_hook=true` (off at boot)
  var lw                  # FerrarisLwApp: LoRaWAN uplink of the accepted values (ferraris_lw.be)

  def init(wd)
    self.wd = (wd != nil) ? wd : ""
    self.st_writes = 0
    self.test_hook = false
    self.load_cfg()
    self.frame = img()
    self.out = bytes(-44)
    self.inbuf = bytes(-(self.IN_W * self.IN_H * 3 * 4))
    self.busy = false
    self.auto_s = 0
    self.test_seq = 0
    self.holds = {}
    self.light_apply()
    tasmota.add_cmd("FerrarisRead", def (cmd, idx, payload) self.cmd_read() end)
    tasmota.add_cmd("FerrarisLast", def (cmd, idx, payload)
      if self.last == nil return tasmota.resp_cmnd_error() end
      if self.plaus != nil self.last["accepted"] = self.plaus_status() end
      tasmota.resp_cmnd(json.dump({"Ferraris": self.last}))
    end)
    tasmota.add_cmd("FerrarisSnap", def (cmd, idx, payload) self.cmd_snap() end)
    tasmota.add_cmd("FerrarisRois", def (cmd, idx, payload) self.cmd_rois(payload) end)
    tasmota.add_cmd("FerrarisSet", def (cmd, idx, payload) self.cmd_set(payload) end)
    tasmota.add_cmd("FerrarisAuto", def (cmd, idx, payload) self.cmd_auto(payload) end)
    tasmota.add_cmd("FerrarisState", def (cmd, idx, payload) self.cmd_state() end)
    tasmota.add_cmd("FerrarisAccept", def (cmd, idx, payload) self.cmd_accept(idx, payload) end)
    tasmota.add_cmd("FerrarisReset", def (cmd, idx, payload) self.cmd_reset(idx) end)
    tasmota.add_cmd("FerrarisInject", def (cmd, idx, payload) self.cmd_inject(payload) end)
    tasmota.add_driver(self)      # save_before_restart
    import global
    self.lw = global.FerrarisLwApp(self)
    # TFL is loaded once, early and quietly: the interpreter (AllocateTensors) is built in its task
    # long before the first input, and the PSRAM arena is allocated before the camera buffers.
    # No inference runs at boot, so a TFL problem cannot cause a boot loop.
    tasmota.set_timer(self.TFL_BOOT_MS, def () if !self.busy self.tfl_start() end end, "ferraris_tfl")
    var a = int(self.cfg["auto"])
    if a > 0
      # persistent auto read (set from the web UI): first read 60 s after boot
      self.auto_s = a
      tasmota.set_timer(60000, /-> self.auto_tick(), "ferraris_auto")
    end
  end

  ###################################################################### config
  def default_cfg()
    return {"mode": 10, "frames": 1, "bgr": false, "rows": [6, 6], "names": ["I", "II"],
            "thr": 0.6, "auto": 0, "rois": [], "light": "read", "light_ms": self.LIGHT_MS}
  end

  # read a JSON config file, nil if missing or invalid
  def read_json(fn)
    import path
    if !path.exists(fn) return nil end
    var f
    try
      f = open(fn, "r")
      var c = json.load(f.read())
      f.close()
      if isinstance(c, map) return c end
      log("FER: " + fn + " is not a JSON object, ignored", 1)
    except .. as e, m
      if f != nil f.close() end
      log("FER: cannot read " + fn + " (" + str(m) + ")", 1)
    end
    return nil
  end

  # config: built-in defaults, overlaid with /ferraris.json, or if that does not exist
  # (first start) with the bundled <wd>ferraris_default.json
  def load_cfg()
    self.cfg = self.default_cfg()
    self.cfg_src = nil
    for fn : [self.CFG_FILE, self.file(self.CFG_DEFAULT)]
      var c = self.read_json(fn)
      if c != nil
        for k : c.keys() self.cfg[k] = c[k] end
        self.cfg_src = fn
        break
      end
    end
    log("FER: config from " + (self.cfg_src != nil ? self.cfg_src : "built-in defaults"), 2)
    self.good = []
    self.plaus_apply()
  end

  # path of a file shipped with the app (inside the .tapp, or next to the loose files)
  def file(name)
    return (size(self.wd) > 0) ? self.wd + name : "/" + name
  end

  # model: an uploaded file on the FS root wins over one bundled in the archive
  def model_path()
    import path
    var name = self.cfg.find("model", self.MODEL)
    for fn : ["/" + name, self.file(name)]
      if path.exists(fn) return fn end
    end
    return nil
  end

  def save_cfg()
    var f = open(self.CFG_FILE, "w")
    f.write(json.dump(self.cfg))
    f.close()
    self.cfg_src = self.CFG_FILE
  end

  # validate a ROI list: returns list of [x,y,w,h] ints, or nil
  def clean_rois(r)
    if !isinstance(r, list) return nil end
    var o = []
    for e : r
      if !isinstance(e, list) || size(e) < 4 return nil end
      var q = [int(e[0]), int(e[1]), int(e[2]), int(e[3])]
      if q[0] < 0 || q[1] < 0 || q[2] < 2 || q[3] < 2 || q[2] > 400 || q[3] > 400 return nil end
      o.push(q)
    end
    return o
  end

  # validate row counts: list of ints summing to n
  def clean_rows(r, n)
    if !isinstance(r, list) return nil end
    var o = []
    var t = 0
    for e : r
      var v = int(e)
      if v < 0 return nil end
      o.push(v)
      t += v
    end
    if t != n return nil end
    return o
  end

  ###################################################################### light
  # Light mode "read": every picture holds the light (light_hold) and releases it after the
  # capture (light_release); it goes off when the last user releases it. Several users may hold it
  # at once (a page snapshot during an automatic read), so one never switches it off under another.
  def light_mode()
    var m = self.cfg.find("light", "read")
    return self.LIGHT_MODES.find(m) != nil ? m : "read"
  end

  def light_ms()
    var w = int(self.cfg.find("light_ms", self.LIGHT_MS))
    return w < 0 ? 0 : (w > 10000 ? 10000 : w)
  end

  # switch the Tasmota light (not a relay); false if there is none. Sends nothing if the light is
  # already in that state (each real change of the power state is a settings save with SetOption0 1)
  def light_power(on)
    import light
    try
      var l = light.get()
      if l == nil return false end
      if l.find("power") == on return true end
      light.set({"power": on})
      return true
    except .. as e, m
      log("FER: light " + str(m), 1)
    end
    return false
  end

  # at boot and after the mode was changed: "read" -> off, "on" -> on, "none" -> untouched
  def light_apply()
    tasmota.remove_timer("ferraris_light")
    var was = self.lit_t != nil       # switched on by the app for a picture
    self.holds = {}
    self.lit_t = nil
    var m = self.light_mode()
    if m == "on" self.light_power(true)
    elif m == "none"
      if was self.light_power(false) end
    else
      self.light_power(false)
      if tasmota.get_option(0) log("FER: SetOption0 is on: every light switch writes the settings to flash (see README)", 2) end
    end
  end

  # take the light for a picture; returns ms still to wait (0 = capture now)
  def light_hold(tag)
    if self.light_mode() != "read" return 0 end
    self.holds[tag] = true
    if self.lw != nil self.lw.busy_changed() end   # no LoRaWAN frame during a picture
    if self.lit_t == nil
      self.light_power(true)
      self.lit_t = tasmota.millis()
      # safety net: off again even if a user never releases it (page closed during a snapshot)
      tasmota.set_timer(self.light_ms() + self.LIGHT_GUARD_MS, def ()
        if self.lit_t != nil log("FER: light not released (" + str(self.holds.keys()) + "), off", 2) end
        self.light_off()
      end, "ferraris_light")
    end
    var w = self.light_ms() - (tasmota.millis() - self.lit_t)
    return w > 0 ? w : 0
  end

  def light_release(tag)
    if self.holds.contains(tag) self.holds.remove(tag) end
    if size(self.holds) == 0 && self.lit_t != nil self.light_off() end
    if self.lw != nil self.lw.busy_changed() end
  end

  # release tag after ms (timer per tag; a later call replaces it)
  def light_release_in(tag, ms)
    var id = "ferraris_rel_" + tag
    tasmota.remove_timer(id)
    tasmota.set_timer(ms, / -> self.light_release(tag), id)
  end

  def light_off()
    tasmota.remove_timer("ferraris_light")
    self.holds = {}
    if self.lit_t == nil return end
    self.lit_t = nil
    if self.light_mode() == "read" self.light_power(false) end
  end

  ###################################################################### camera
  def cam_ready(mode)
    if mode == nil mode = int(self.cfg["mode"]) end
    if self.cam_mode == mode return true end
    cam.init()
    cam.setup(mode)     # NB: returns its argument, not the WcSetup() result -> check info()
    if cam.info()["width"] == 0
      log("FER: cam.setup(" + str(mode) + ") failed", 1)
      self.cam_mode = nil
      return false
    end
    self.cam_mode = mode
    # let auto exposure / white balance settle after (re)initialisation
    for i : 1 .. 5 cam.get_image() end
    var ci = cam.info()
    log(format("FER: camera mode %i, %ix%i", mode, ci["width"], ci["height"]), 2)
    return true
  end

  # fresh JPEG of the current scene (second frame: fb_count is 1, the first may be stale)
  def snap_jpeg(mode)
    if !self.cam_ready(mode) return nil end
    cam.get_image()
    return cam.get_image()
  end

  # 24-byte ROI descriptor for img.get_buffer():
  #   float32 scale_X, shear_X, shear_Y, scale_Y; uint16 trans_X, trans_Y, out_w, out_h
  #   src_x = x*scale_X + y*shear_Y + trans_X ; src_y = x*shear_X + y*scale_Y + trans_Y
  def descriptor(r)
    var d = bytes(-24)
    d.setfloat(0, real(r[2]) / self.IN_W)
    d.setfloat(4, 0.0)
    d.setfloat(8, 0.0)
    d.setfloat(12, real(r[3]) / self.IN_H)
    d.set(16, r[0], 2)
    d.set(18, r[1], 2)
    d.set(20, self.IN_W, 2)
    d.set(22, self.IN_H, 2)
    return d
  end

  # get_buffer() has no bounds check in C: refuse ROIs that leave the frame
  def roi_ok(r, w, h)
    return r[0] >= 0 && r[1] >= 0 && r[2] > 0 && r[3] > 0 && r[0] + r[2] <= w && r[1] + r[3] <= h
  end

  # capture nf frames and return a list of 20x32 RGB888 crops (one per ROI),
  # averaged over the frames. Sets self.err on failure.
  def capture_crops(rois, mode, nf)
    if rois == nil rois = self.cfg["rois"] end
    if nf == nil nf = int(self.cfg["frames"]) end
    if !self.cam_ready(mode) self.err = "camera setup failed" return nil end
    var n = size(rois)
    if nf < 1 nf = 1 end
    var npx = self.IN_W * self.IN_H * 3
    var acc = []
    var descs = []
    for r : rois descs.push(self.descriptor(r)) end
    # fb_count is 1: the buffered frame may be from before the light went on
    if self.lit_t != nil cam.get_image() end
    for f : 1 .. nf
      cam.get_image(self.frame, img.RGB888)
      var inf = self.frame.info()
      if inf["format"] != img.RGB888 || inf["size"] != inf["width"] * inf["height"] * 3
        log("FER: frame decode failed " + str(inf), 1)
        self.err = "frame decode failed"
        self.frame = img()
        return nil
      end
      for i : 0 .. n - 1
        if !self.roi_ok(rois[i], inf["width"], inf["height"])
          self.err = "ROI " + str(i) + " " + str(rois[i]) + " outside " + str(inf["width"]) + "x" + str(inf["height"])
          log("FER: " + self.err, 1)
          self.frame = img()
          return nil
        end
        var c = self.frame.get_buffer(descs[i])
        if nf == 1
          acc.push(c)
        else
          if f == 1
            var a = []
            a.resize(npx)
            for j : 0 .. npx - 1 a[j] = c[j] end
            acc.push(a)
          else
            var a = acc[i]
            for j : 0 .. npx - 1 a[j] += c[j] end
          end
        end
      end
    end
    if nf > 1
      for i : 0 .. n - 1
        var a = acc[i]
        var b = bytes(-npx)
        for j : 0 .. npx - 1 b[j] = (a[j] + nf / 2) / nf end
        acc[i] = b
      end
    end
    # free the big decoded frame (~900 KB PSRAM at VGA)
    self.frame = img()
    return acc
  end

  ###################################################################### TFL
  # Load the model once per Berry VM. Never call TFL.begin again: it tears down the running task
  # and frees its arena (TFL_delete_tasks). If load fails, stay failed until restart.
  def tfl_start()
    if self.tfl_ok return true end
    if self.tfl_begun return false end
    self.tfl_begun = true
    if size(self.inbuf) != self.IN_W * self.IN_H * 3 * 4 || size(self.out) != 11 * 4
      log("FER: TFL buffer size mismatch", 1)
      return false
    end
    var fn = self.model_path()
    if fn == nil
      log("FER: model " + self.cfg.find("model", self.MODEL) + " not found on / (upload it, see README)", 1)
      return false
    end
    var f = open(fn, "rb")
    self.model = f.readbytes()       # must stay referenced: TFL keeps a pointer into it
    f.close()
    log("FER: model " + fn + " (" + str(size(self.model)) + " bytes)", 2)
    if size(self.model) % 8 != 0 log("FER: model size not 8-byte multiple", 1) return false end
    TFL.begin("BUF")
    self.tfl_ok = TFL.load(self.model, self.out, self.ARENA)
    self.tfl_t = tasmota.millis()
    log(format("FER: TFL %s (model %i B, arena %i)", self.tfl_ok ? "loaded" : "load FAILED", size(self.model), self.ARENA), 2)
    return self.tfl_ok
  end

  # ms still to wait before the first TFL.input after TFL.load
  def tfl_wait()
    var w = self.TFL_SETTLE_MS - (tasmota.millis() - self.tfl_t)
    return w > 10 ? w : 10
  end

  # once per boot, after the first successful inference (TFL.stats() dereferences TFL->input and
  # TFL->stats without NULL checks, so never call it before that), keep the TFL task stack high-water
  def tfl_note_stack()
    if self.tfl_stack != nil return end
    try
      var s = TFL.stats()
      var i = string.find(s, '"loop_stack":')
      if i >= 0 self.tfl_stack = int(s[i + 13 ..]) end
      log("FER: TFL stats " + s[(i >= 40 ? i - 40 : 0) ..], 2)
    except .. as e, m
      self.tfl_stack = -1
    end
  end

  def fill_input(c)
    var bgr = self.job["bgr"]
    var b = self.inbuf
    var npx = self.IN_W * self.IN_H
    for p : 0 .. npx - 1
      var o = p * 3
      if bgr
        b.setfloat(o * 4, c[o + 2])
        b.setfloat(o * 4 + 4, c[o + 1])
        b.setfloat(o * 4 + 8, c[o])
      else
        b.setfloat(o * 4, c[o])
        b.setfloat(o * 4 + 4, c[o + 1])
        b.setfloat(o * 4 + 8, c[o + 2])
      end
    end
  end

  def step()
    if self.idx >= size(self.crops) return self.finish() end
    if self.tries == 0 self.fill_input(self.crops[self.idx]) end
    if TFL.input(self.inbuf)
      self.tries = 0
      tasmota.set_timer(30, /-> self.poll(), "ferraris")
    else
      self.tries += 1
      if self.tries > 60 return self.abort("TFL.input not accepted") end
      tasmota.set_timer(50, /-> self.step(), "ferraris")
    end
  end

  def poll()
    if TFL.output(self.out)
      var best = 0
      var bp = self.out.getfloat(0)
      for k : 1 .. 10
        var v = self.out.getfloat(k * 4)
        if v > bp bp = v best = k end
      end
      self.res.push([best, bp])
      self.idx += 1
      self.tries = 0
      tasmota.set_timer(60, /-> self.step(), "ferraris")    # pace invocations
    else
      self.tries += 1
      if self.tries > 100 return self.abort("no TFL output") end
      tasmota.set_timer(20, /-> self.poll(), "ferraris")
    end
  end

  def abort(why)
    self.light_release("read")
    log("FER: " + why, 1)
    if self.job != nil && !self.job["test"] self.plaus_fail() end
    self.err = why
    self.busy = false
    self.crops = nil
    self.job = nil
    if self.lw != nil self.lw.read_done() end
  end

  # build the result map. Uncertain = "not a digit" or confidence < thr.
  # good: list of last good digit per ROI (nil = none to use); updated in place if update
  def assemble(res, rows, thr, good, update)
    var digits = []
    var conf = []
    var unc = []
    var out = []
    var raw = []
    for r : res
      digits.push(r[0] == 10 ? nil : r[0])
      conf.push(int(r[1] * 100 + 0.5))
    end
    var k = 0
    for n : rows
      var s = ""
      var w = ""
      for j : 0 .. n - 1
        if k < size(res)
          var d = res[k][0]
          var ch = (d == 10) ? "N" : str(d)
          w += ch
          if d != 10 && res[k][1] >= thr
            s += ch
            if update good[k] = d end
          else
            unc.push(k)
            var g = (good != nil && k < size(good)) ? good[k] : nil
            s += (g != nil) ? str(g) : ((d == 10) ? "N" : "?")
          end
        end
        k += 1
      end
      out.push(s)
      raw.push(w)
    end
    return {"rows": out, "raw": raw, "digits": digits, "conf": conf, "unc": unc}
  end

  def finish()
    var j = self.job
    var test = j["test"]
    var n = size(self.res)
    var good = nil
    if !test || size(j["rois"]) == size(self.cfg["rois"]) good = self.good end
    if good != nil && size(good) < n good.resize(n) end    # new entries are nil
    var r = self.assemble(self.res, j["rows"], real(j["thr"]), good, !test)
    r["ms"] = tasmota.millis() - self.t0
    self.tfl_note_stack()
    if self.tfl_stack != nil r["tfl_stack"] = self.tfl_stack end
    r["time"] = tasmota.time_str(tasmota.rtc()["local"])
    self.busy = false
    self.crops = nil
    self.job = nil
    if test
      self.test = r
      self.test_seq += 1
      log("FER: test " + json.dump(r), 3)
    else
      if self.plaus != nil
        self.plaus_feed(j["rows"], self.res, real(j["thr"]))
        r["accepted"] = self.plaus_status()
      end
      self.last = r
      var js = json.dump({"Ferraris": r})
      log("FER: " + js, 2)
      tasmota.publish_result(js, "FERRARIS")
      self.plaus_persist()
    end
    if self.lw != nil self.lw.read_done() end      # a LoRaWAN uplink may follow 0.5 s later
  end

  # start an async read. opt (optional, for test reads from the web UI) may override
  # rois, rows, mode, frames, bgr, thr; opt["test"] = true keeps the result separate
  # (self.test, crops in self.test_crops) and does not touch last / last-good / MQTT.
  # opt["defer"] = true captures in a timer so an HTTP handler can return at once.
  # Light mode "read": the light goes on here and the capture waits for light_ms in a timer.
  def read(opt)
    if self.busy log("FER: busy", 2) self.err = "busy" return false end
    var j = {"rois": self.cfg["rois"], "rows": self.cfg["rows"], "mode": int(self.cfg["mode"]),
             "frames": int(self.cfg["frames"]), "bgr": self.cfg["bgr"], "thr": self.cfg.find("thr", 0.6),
             "test": false}
    if opt != nil for k : opt.keys() j[k] = opt[k] end end
    if size(j["rois"]) == 0 log("FER: no ROIs configured", 1) self.err = "no ROIs" if !j["test"] self.plaus_fail() end return false end
    if !self.tfl_start()
      self.err = (self.model == nil) ? "model file not found" : "TFL.load failed"
      if !j["test"] self.plaus_fail() end
      return false
    end
    self.busy = true
    if self.lw != nil self.lw.busy_changed() end   # hold the LoRaWAN radio during the read
    self.err = nil
    self.job = j
    self.t0 = tasmota.millis()
    self.idx = 0
    self.crops = nil
    var w = self.light_hold("read")
    if w > 0 || j.find("defer")
      tasmota.set_timer(w > 20 ? w : 20, /-> self.start_job(), "ferraris")
      return true
    end
    return self.start_job()
  end

  def start_job()
    var j = self.job
    if j == nil self.light_release("read") return false end
    var crops
    try
      crops = self.capture_crops(j["rois"], j["mode"], j["frames"])
    except .. as e, m
      self.err = "capture error " + str(e) + " " + str(m)
      log("FER: " + self.err, 1)
    end
    self.light_release("read")      # the picture is taken; classification needs no light
    if crops == nil
      if !j["test"] self.plaus_fail() end
      self.busy = false
      self.job = nil
      if self.lw != nil self.lw.read_done() end
      return false
    end
    self.crops = crops
    if j["test"] self.test_crops = crops end
    self.idx = 0
    self.tries = 0
    self.res = []
    tasmota.set_timer(self.tfl_wait(), /-> self.step(), "ferraris")
    return true
  end

  # crops -> mosaic, n crops side by side, row-major (n*20) x 32, 3 bytes/px
  # bmp = true: 24-bit top-down BMP (B,G,R) with header, else raw RGB888
  def mosaic(crops, bmp)
    var n = size(crops)
    var W = self.IN_W
    var H = self.IN_H
    var stride = n * W * 3            # multiple of 4 since W*3 = 60
    var hl = bmp ? 54 : 0
    var m = bytes(-(hl + stride * H))
    if bmp
      m[0] = 0x42 m[1] = 0x4D
      m.set(2, hl + stride * H, 4)
      m.set(10, hl, 4)
      m.set(14, 40, 4)
      m.set(18, n * W, 4)
      m.set(22, -H, 4)                # negative height = top-down rows
      m.set(26, 1, 2)
      m.set(28, 24, 2)
      m.set(34, stride * H, 4)
    end
    for i : 0 .. n - 1
      var c = crops[i]
      for y : 0 .. H - 1
        var o = hl + y * stride + i * W * 3
        if bmp
          var s = y * W * 3
          for x : 0 .. W - 1
            m[o] = c[s + 2] m[o + 1] = c[s + 1] m[o + 2] = c[s]
            o += 3 s += 3
          end
        else
          m.setbytes(o, c[y * W * 3 .. (y + 1) * W * 3 - 1])
        end
      end
    end
    return m
  end

  def set_auto(s)
    tasmota.remove_timer("ferraris_auto")
    self.auto_s = s
    if s > 0 self.auto_tick() end
  end

  ###################################################################### commands
  def cmd_read()
    if self.read() tasmota.resp_cmnd('{"FerrarisRead":"started"}') else tasmota.resp_cmnd_failed() end
  end

  def cmd_snap()
    if self.busy return tasmota.resp_cmnd_failed() end
    var w = self.light_hold("cmd")
    if w > 0
      # light mode "read": take the pictures once the light has settled; result in the log
      tasmota.set_timer(w, def ()
        var r
        try r = self.snap_files() except .. as e, m log("FER: snap error " + str(m), 1) end
        self.light_release("cmd")
        log("FER: " + json.dump({"FerrarisSnap": r != nil ? r : "failed"}), 2)
      end, "ferraris")
      return tasmota.resp_cmnd(json.dump({"FerrarisSnap": {"wait": w}}))
    end
    var r
    try r = self.snap_files() except .. as e, m log("FER: snap error " + str(m), 1) end
    self.light_release("cmd")
    if r == nil return tasmota.resp_cmnd_failed() end
    tasmota.resp_cmnd(json.dump({"FerrarisSnap": r}))
  end

  # FerrarisSnap: write the JPEG and the crop mosaic to the FS root; nil on camera error
  def snap_files()
    var jpg = self.snap_jpeg()
    if jpg == nil return nil end
    var f = open("/ferraris_snap.jpg", "wb")
    f.write(jpg)
    f.close()
    var crops = self.capture_crops()
    var n = crops == nil ? 0 : size(crops)
    if n > 0
      var m = self.mosaic(crops, false)
      f = open("/ferraris_crops.rgb", "wb")
      f.write(m)
      f.close()
    end
    return {"jpg": size(jpg), "crops": n, "w": n * self.IN_W, "h": self.IN_H, "mode": self.cam_mode}
  end

  def cmd_rois(payload)
    if payload != nil && size(payload) > 0
      var r = self.clean_rois(json.load(payload))
      if r == nil return tasmota.resp_cmnd_error() end
      var changed = json.dump(r) != json.dump(self.cfg["rois"])
      self.cfg["rois"] = r
      self.good = []
      self.save_cfg()
      if changed && self.plaus != nil self.plaus.reconfigured() self.plaus_persist() end
    end
    tasmota.resp_cmnd(json.dump({"FerrarisRois": self.cfg["rois"]}))
  end

  def cmd_set(payload)
    if payload != nil && size(payload) > 0
      var p = json.load(payload)
      if !isinstance(p, map) return tasmota.resp_cmnd_error() end
      import global
      var rows = p.find("rows", self.cfg["rows"])
      var pv = global.FerrarisPlaus.validate(p, isinstance(rows, list) ? size(rows) : 0)
      if pv[1] == nil pv = global.FerrarisLw.validate(p, global.FerrarisLw.settings(self.cfg)) end
      if pv[1] != nil return tasmota.resp_cmnd(json.dump({"FerrarisSet": {"err": pv[1]}})) end
      var lm = self.light_mode()
      for k : p.keys()
        if k != "rois" self.cfg[k] = p[k] end
      end
      self.save_cfg()
      if self.light_mode() != lm self.light_apply() end
      self.plaus_apply()
    end
    var c = {}
    for k : self.cfg.keys() if k != "rois" c[k] = self.cfg[k] end end
    tasmota.resp_cmnd(json.dump({"FerrarisSet": c}))
  end

  def cmd_auto(payload)
    var s = int(payload)
    self.set_auto(s)
    tasmota.resp_cmnd(json.dump({"FerrarisAuto": s}))
  end

  ###################################################################### plausibility check
  # Decisions in ferraris_plaus.be (pure, host-tested); here: settings, time, persistence, commands.

  def now_utc()
    var t = tasmota.rtc()["utc"]
    return t >= self.TIME_MIN ? t : nil
  end

  # (re)create / reconfigure the check from self.cfg; at boot the stored state is loaded.
  # Rows or digits per row changed: the accepted values are dropped.
  def plaus_apply()
    import global
    if self.lw != nil self.lw.apply() end          # LoRaWAN settings (on/off, spacing, heartbeat)
    var P = global.FerrarisPlaus
    var rows = self.cfg["rows"]
    if !isinstance(rows, list) rows = [] end
    var s = P.settings(self.cfg, size(rows))
    if !s["plaus"]
      if self.plaus != nil
        if self.plaus.dirty self.write_state() end
        tasmota.remove_timer("ferraris_state")
        log("FER: plausibility check off", 2)
      end
      self.plaus = nil
      return
    end
    var rj = json.dump(rows)
    if self.plaus == nil
      self.plaus = P(s)
      var m = self.read_json(self.STATE_FILE)
      if m != nil && !self.plaus.load(m, rows)
        log("FER: " + self.STATE_FILE + " is for other rows, accepted values reset", 2)
        self.plaus.reset(nil)
      end
    else
      self.plaus.configure(s)
      if rj != self.plaus_rows
        log("FER: rows changed, accepted values reset", 2)
        self.plaus.reset(nil)
      end
    end
    self.plaus_rows = rj
    self.plaus_persist()
  end

  # one normal read: per row the raw digits, nil where uncertain (class N or conf < thr)
  def plaus_feed(rows, res, thr)
    var p = self.plaus
    if size(rows) != size(p.regs) return end
    var t = self.now_utc()
    var k = 0
    for i : 0 .. size(rows) - 1
      var ds = []
      for j : 1 .. rows[i]
        var e = k < size(res) ? res[k] : nil
        ds.push((e != nil && e[0] != 10 && e[1] >= thr) ? e[0] : nil)
        k += 1
      end
      p.step(i, ds, t)
    end
  end

  def plaus_fail()
    if self.plaus == nil return end
    self.plaus.fail(self.now_utc())
    self.plaus_persist()
  end

  def plaus_status()
    return self.plaus != nil ? self.plaus.status(self.cfg.find("names"), self.now_utc()) : nil
  end

  # write the state now if due, else set a timer for when it is (at most one write per 15 min,
  # bootstrap / manual / re-base / reset / box change at once)
  def plaus_persist()
    var p = self.plaus
    if p == nil return end
    var now = tasmota.millis() / 1000
    var w = p.save_wait(now)
    if w == nil return end
    tasmota.remove_timer("ferraris_state")
    if w > 0
      tasmota.set_timer(w * 1000 + 100, / -> self.plaus_persist(), "ferraris_state")
      return
    end
    self.write_state()
    p.saved(now)
  end

  # STATE_FILE holds only the accepted values; removed when there are none
  def write_state()
    import path
    var p = self.plaus
    try
      if p.empty()
        if path.exists(self.STATE_FILE) path.remove(self.STATE_FILE) self.st_writes += 1 end
      else
        var f = open(self.STATE_FILE, "w")
        f.write(json.dump(p.state(self.cfg["rows"])))
        f.close()
        self.st_writes += 1
      end
      log("FER: accepted values saved", 3)
    except .. as e, m
      log("FER: cannot write " + self.STATE_FILE + " (" + str(m) + ")", 1)
    end
  end

  # driver callback: a pending (throttled) change is written before a restart
  def save_before_restart()
    if self.plaus != nil && self.plaus.dirty
      self.write_state()
      self.plaus.saved(tasmota.millis() / 1000)
    end
  end

  # Berry API for other code (e.g. a LoRaWAN uplink): accepted values only, per row
  # [{"name","value" (count, nil = none yet),"kwh","time","since","corrected"}], nil if the check is off.
  # ferraris.plaus.add_listener(def (i, reg) ... end) is called whenever an accepted value changes.
  def accepted()
    if self.plaus == nil return nil end
    var l = self.plaus.accepted()
    var names = self.cfg.find("names", [])
    for i : 0 .. size(l) - 1 l[i]["name"] = i < size(names) ? str(names[i]) : str(i + 1) end
    return l
  end

  # manual acceptance of row i (0-based); v: digits as text or int, nil = the last read of the row.
  # Returns nil or an error text.
  def accept_row(i, v)
    import global
    var p = self.plaus
    if p == nil return "the plausibility check is off" end
    if i < 0 || i >= size(p.regs) return "no such row" end
    if v == nil || v == ""
      v = p.regs[i]["raw"]
      if v == nil return "no read of this row yet; give the value" end
    end
    var n = global.FerrarisPlaus.parse(v)
    if n == nil return "the value must be digits only (read the meter)" end
    var e = p.accept(i, n, self.now_utc(), self.cfg["rows"][i])
    if e == nil
      log(format("FER: row %i accepted manually: %i", i + 1, n), 2)
      self.plaus_persist()
    end
    return e
  end

  # i: row (0-based), nil = all rows
  def reset_rows(i)
    var p = self.plaus
    if p == nil return "the plausibility check is off" end
    if i != nil && (i < 0 || i >= size(p.regs)) return "no such row" end
    p.reset(i)
    log("FER: accepted value reset (" + (i == nil ? "all rows" : "row " + str(i + 1)) + ")", 2)
    self.plaus_persist()
    return nil
  end

  def cmd_state()
    if self.plaus == nil return tasmota.resp_cmnd(json.dump({"FerrarisState": "off"})) end
    tasmota.resp_cmnd(json.dump({"FerrarisState": self.plaus_status()}))
  end

  def cmd_accept(idx, payload)
    var e = self.accept_row(idx - 1, (payload != nil && size(payload) > 0) ? payload : nil)
    if e != nil return tasmota.resp_cmnd(json.dump({"FerrarisAccept": {"err": e}})) end
    tasmota.resp_cmnd(json.dump({"FerrarisAccept": self.plaus_status()[idx - 1]}))
  end

  def cmd_reset(idx)
    var e = self.reset_rows(idx == 0 ? nil : idx - 1)
    if e != nil return tasmota.resp_cmnd(json.dump({"FerrarisReset": {"err": e}})) end
    tasmota.resp_cmnd(json.dump({"FerrarisReset": self.plaus_status()}))
  end

  # TEST HOOK, off by default: feeds a made-up read into the check as if it came from the camera.
  # Enable for one boot with `Br ferraris.test_hook=true`. Payload {"raw":["059505","02003?"],"t":utc}
  # ("?" = uncertain digit, "t" optional, default now). Not published, last reading untouched.
  def cmd_inject(payload)
    if !self.test_hook return tasmota.resp_cmnd(json.dump({"FerrarisInject": {"err": "test hook disabled"}})) end
    if self.plaus == nil return tasmota.resp_cmnd(json.dump({"FerrarisInject": {"err": "check off"}})) end
    var p = json.load(payload)
    if !isinstance(p, map) || !isinstance(p.find("raw"), list) || size(p["raw"]) != size(self.plaus.regs)
      return tasmota.resp_cmnd(json.dump({"FerrarisInject": {"err": "bad payload"}}))
    end
    var t = p.find("t", self.now_utc())
    for i : 0 .. size(p["raw"]) - 1
      var s = str(p["raw"][i])
      var ds = []
      for j : 0 .. size(s) - 1 ds.push(s[j] == "?" ? nil : int(s[j])) end
      self.plaus.step(i, ds, t)
    end
    log("FER: TEST HOOK injected " + json.dump(p["raw"]), 2)
    self.plaus_persist()
    tasmota.resp_cmnd(json.dump({"FerrarisInject": self.plaus_status()}))
  end

  def auto_tick()
    if self.auto_s <= 0 return end
    self.read()
    tasmota.set_timer(self.auto_s * 1000, /-> self.auto_tick(), "ferraris_auto")
  end
end

# tasmota.wd is only valid while this file is being loaded: hand it to the instance now.
# Guard against a second copy (e.g. ferraris.tapp installed while a loose /autoexec.be
# still loads /ferraris.be): two instances would both register the commands and the UI.
import global
if global.contains("ferraris") && global.ferraris != nil
  log("FER: already loaded (from '" + str(global.ferraris.wd) + "'), skipping " + tasmota.wd + "ferraris.be", 2)
else
  # Tasmota runs Berry in strict mode: a new global can't be created by plain assignment
  # inside a block, so set it through the global module
  var wd = tasmota.wd           # reset when the nested load() below returns
  load((size(wd) > 0 ? wd : "/") + "ferraris_plaus.be")      # defines the class FerrarisPlaus
  load((size(wd) > 0 ? wd : "/") + "ferraris_lw.be")         # FerrarisLw, FerrarisLwApp (LoRaWAN)
  global.ferraris = Ferraris(wd)
  load(global.ferraris.file("ferraris_ui.be"))
end
