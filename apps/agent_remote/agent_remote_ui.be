# agent_remote_ui.be -- LVGL screens of the agent remote (480x480 touch display, e.g. ESP32S3-4848S040)
#
# Every object is created once at start and reused (texts, colours, positions and the hidden flag change).
#   idle:    title, clock, bridge state, up to 6 session rows (tap one: inquiry menu; a session waiting for
#            input is highlighted "waiting for you"), Inbox (unread counter) and Ask buttons
#   request: coloured header (kind, source, queue counter and seconds left), title, optional command box
#            (monospace, long text trimmed in the middle), scrollable body with Up/Down page buttons when it
#            overflows, 1..6 buttons in 1 or 2 columns (allow green, deny red, primary blue, neutral grey)
#   menu:    canned inquiries for one session + "Pending?" (answered by the bridge itself) + Back
#   inbox:   the last 10 info cards (newest first, unread marked); tap one to read it again (card view)
#   pair:    "Pair with <computer>?" with the installer's code, Pair / Reject (wins over everything else)
# A waiting request always wins over the menu/inbox/card views; those go back to idle after 60 s untouched.
# Backlight: dimmed (DisplayDimmer) after cfg dim_s seconds without touch while idle; back to full on a
# touch or a new request (and switched on if the display power is off). Request buttons ignore taps for
# ARM_MS after a request appears, so a finger already on the glass cannot answer a request it has not seen.

import string

class ArUI
  static W = 480
  static H = 480
  static ARM_MS = 700
  static VIEW_IDLE_MS = 60000           # menu / inbox / card view: back to idle after this long untouched
  static C_BG = 0x101418
  static C_TEXT = 0xE8ECEF
  static C_DIM = 0x8A949C
  static C_PANEL = 0x1E252B
  static C_ROW = 0x182026
  static C_ROW_INPUT = 0x4A3A06
  static KIND = {"permission": [0xE07A10, "PERMISSION"], "question": [0x1565C0, "QUESTION"],
                 "finished": [0x2E7D32, "FINISHED"], "notice": [0x546E7A, "NOTICE"], "info": [0x00838F, "INFO"],
                 "pair": [0x6A1B9A, "PAIRING"]}
  static STYLE = {"allow": 0x2E7D32, "deny": 0xC62828, "primary": 0x1565C0, "neutral": 0x455A64}
  static STATE = {"working": 0x1E88E5, "waiting": 0xF9A825, "done": 0x43A047, "input": 0xFFB300, "?": 0x78909C}
  static STATE_TEXT = {"working": "working", "waiting": "needs approval", "done": "done", "input": "waiting for you", "?": "?"}
  static CMD_CHARS = 56                 # unscii 16: 8 px per character, 448 px
  static CMD_MAX = 250                  # characters shown in the command box (middle trimmed)
  var app
  var scr, idle, req, menu, inb
  var f_big, f_mid, f_small, f_body, f_mono
  # idle
  var l_title, l_clock, l_bridge, l_hint, rows, b_inbox, l_inbox, b_ask
  # request / card
  var hdr, l_kind, l_src, l_q, l_rtitle, cmdbox, l_cmd, body, l_body, btns, blabels, nbtn
  # menu
  var mhdr, l_msrc, l_mhint, mbtns, mlabels, mitems, msess
  # inbox
  var l_icount, ilist, irows, l_iempty, b_iback, b_iread, l_iread
  var toast_l
  var armed_at, shown_id, minute, mode, view, card_idx, card_shown
  var dimmed, bright

  def init(app)
    self.app = app
    self.f_big = lv.font_montserrat(28)
    self.f_mid = lv.font_montserrat(20)
    self.f_small = lv.font_embedded("robotocondensed", 16)
    self.f_body = self.f_small
    try self.f_mono = lv.font_embedded("unscii", 16) except .. self.f_mono = self.f_small end
    self.scr = lv.scr_act()
    self.scr.set_style_bg_color(lv.color(self.C_BG), 0)
    self.scr.set_style_bg_opa(255, 0)
    self.scr.set_scrollbar_mode(0)
    self.view = "idle"
    self.build_idle()
    self.build_req()
    self.build_menu()
    self.build_inbox()
    self.toast_l = self.label(self.scr, self.f_mid, 0xFFFFFF, 40, 410, 400)
    self.toast_l.set_style_bg_color(lv.color(0x263238), 0)
    self.toast_l.set_style_bg_opa(255, 0)
    self.toast_l.set_style_pad_all(10, 0)
    self.toast_l.set_style_radius(10, 0)
    self.toast_l.set_style_text_align(lv.TEXT_ALIGN_CENTER, 0)
    self.toast_l.add_flag(lv.OBJ_FLAG_HIDDEN)
    self.dimmed = false
    self.bright = app.cfg.find("bright", 100)
    self.armed_at = 0
    app.ui = self
    self.render(false)
    self.wake()
  end

  # ---------------------------------------------------------------- building blocks
  def panel(parent, x, y, w, h, color)
    var o = lv.obj(parent)
    o.set_pos(x, y)
    o.set_size(w, h)
    o.set_style_bg_color(lv.color(color), 0)
    o.set_style_bg_opa(255, 0)
    o.set_style_border_width(0, 0)
    o.set_style_radius(0, 0)
    o.set_style_pad_all(0, 0)
    o.set_scrollbar_mode(0)
    o.remove_flag(lv.OBJ_FLAG_SCROLLABLE)
    return o
  end

  def label(parent, font, color, x, y, w)
    var l = lv.label(parent)
    l.set_style_text_font(font, 0)
    l.set_style_text_color(lv.color(color), 0)
    l.set_pos(x, y)
    l.set_width(w)
    l.set_long_mode(lv.LABEL_LONG_DOT)
    l.set_text("")
    return l
  end

  def button(parent, x, y, w, h, font, text, cb)
    var bt = lv.button(parent)
    bt.set_pos(x, y)
    bt.set_size(w, h)
    bt.set_style_radius(12, 0)
    bt.set_style_border_width(0, 0)
    bt.set_style_bg_color(lv.color(self.STYLE["neutral"]), 0)
    var l = lv.label(bt)
    l.set_style_text_font(font, 0)
    l.set_style_text_color(lv.color(0xFFFFFF), 0)
    l.set_long_mode(lv.LABEL_LONG_DOT)
    l.set_style_text_align(lv.TEXT_ALIGN_CENTER, 0)
    l.set_width(w - 16)
    l.set_text(text)
    l.center()
    if cb != nil bt.add_event_cb(cb, lv.EVENT_CLICKED, 0) end
    return [bt, l]
  end

  # a clickable row (plain object, children are not clickable so the row gets the tap)
  def row(parent, x, y, w, h, cb)
    var o = self.panel(parent, x, y, w, h, self.C_ROW)
    o.set_style_radius(8, 0)
    o.add_flag(lv.OBJ_FLAG_CLICKABLE)
    o.add_event_cb(cb, lv.EVENT_CLICKED, 0)
    return o
  end

  def build_idle()
    var p = self.panel(self.scr, 0, 0, self.W, self.H, self.C_BG)
    self.idle = p
    self.l_title = self.label(p, self.f_big, self.C_TEXT, 20, 18, 300)
    self.l_title.set_text("Agent remote")
    self.l_clock = self.label(p, self.f_big, self.C_TEXT, 330, 18, 130)
    self.l_clock.set_style_text_align(lv.TEXT_ALIGN_RIGHT, 0)
    self.l_bridge = self.label(p, self.f_small, self.C_DIM, 20, 62, 440)
    self.panel(p, 20, 90, 440, 2, 0x2A333A)
    self.rows = []
    for i : 0 .. 5
      var r = self.row(p, 12, 98 + i * 48, 456, 44, self.mk_row_cb(i))
      var dot = self.panel(r, 10, 15, 14, 14, 0x78909C)
      dot.set_style_radius(7, 0)
      var n = self.label(r, self.f_mid, self.C_TEXT, 34, 11, 236)
      var s = self.label(r, self.f_mid, self.C_DIM, 272, 11, 174)
      s.set_style_text_align(lv.TEXT_ALIGN_RIGHT, 0)
      self.rows.push([r, dot, n, s])
    end
    self.l_hint = self.label(p, self.f_small, self.C_DIM, 20, 384, 440)
    var b = self.button(p, 8, 408, 228, 64, self.f_mid, "Inbox", / o, e -> self.inbox_clicked())
    self.b_inbox = b[0]
    self.l_inbox = b[1]
    self.b_ask = self.button(p, 244, 408, 228, 64, self.f_mid, "Ask...", / o, e -> self.ask_clicked())[0]
  end

  def build_req()
    var p = self.panel(self.scr, 0, 0, self.W, self.H, self.C_BG)
    self.req = p
    self.hdr = self.panel(p, 0, 0, self.W, 56, 0x546E7A)
    self.l_kind = self.label(self.hdr, self.f_mid, 0xFFFFFF, 14, 16, 150)
    self.l_src = self.label(self.hdr, self.f_mid, 0xFFFFFF, 160, 16, 190)
    self.l_q = self.label(self.hdr, self.f_small, 0xFFFFFF, 350, 19, 116)
    self.l_q.set_style_text_align(lv.TEXT_ALIGN_RIGHT, 0)
    self.l_rtitle = self.label(p, self.f_mid, self.C_TEXT, 14, 66, 452)
    self.cmdbox = self.panel(p, 8, 100, 464, 40, 0x05080A)
    self.cmdbox.set_style_radius(8, 0)
    self.l_cmd = lv.label(self.cmdbox)
    self.l_cmd.set_style_text_font(self.f_mono, 0)
    self.l_cmd.set_style_text_color(lv.color(0xFFE082), 0)
    self.l_cmd.set_pos(8, 8)
    self.l_cmd.set_width(448)
    self.l_cmd.set_long_mode(lv.LABEL_LONG_WRAP)
    self.l_cmd.set_text("")
    self.cmdbox.add_flag(lv.OBJ_FLAG_HIDDEN)
    var b = lv.obj(p)
    b.set_pos(8, 100)
    b.set_size(464, 140)
    b.set_style_bg_color(lv.color(self.C_PANEL), 0)
    b.set_style_bg_opa(255, 0)
    b.set_style_border_width(0, 0)
    b.set_style_radius(8, 0)
    b.set_style_pad_all(8, 0)
    self.body = b
    self.l_body = lv.label(b)
    self.l_body.set_style_text_font(self.f_body, 0)
    self.l_body.set_style_text_color(lv.color(self.C_TEXT), 0)
    self.l_body.set_width(440)
    self.l_body.set_long_mode(lv.LABEL_LONG_WRAP)
    self.l_body.set_text("")
    self.btns = []
    self.blabels = []
    for i : 0 .. 5
      var bb = self.button(p, 0, 0, 100, 64, self.f_mid, "", self.mk_cb(i))
      bb[0].add_flag(lv.OBJ_FLAG_HIDDEN)
      self.btns.push(bb[0])
      self.blabels.push(bb[1])
    end
    self.nbtn = 0
    p.add_flag(lv.OBJ_FLAG_HIDDEN)
  end

  def build_menu()
    var p = self.panel(self.scr, 0, 0, self.W, self.H, self.C_BG)
    self.menu = p
    self.mhdr = self.panel(p, 0, 0, self.W, 56, 0x1565C0)
    self.label(self.mhdr, self.f_mid, 0xFFFFFF, 14, 16, 80).set_text("ASK")
    self.l_msrc = self.label(self.mhdr, self.f_mid, 0xFFFFFF, 90, 16, 376)
    self.l_mhint = self.label(p, self.f_small, self.C_DIM, 14, 68, 452)
    self.l_mhint.set_long_mode(lv.LABEL_LONG_WRAP)
    self.mbtns = []
    self.mlabels = []
    for i : 0 .. 5
      var bb = self.button(p, 0, 0, 100, 64, self.f_mid, "", self.mk_menu_cb(i))
      bb[0].add_flag(lv.OBJ_FLAG_HIDDEN)
      self.mbtns.push(bb[0])
      self.mlabels.push(bb[1])
    end
    self.mitems = []
    p.add_flag(lv.OBJ_FLAG_HIDDEN)
  end

  def build_inbox()
    var p = self.panel(self.scr, 0, 0, self.W, self.H, self.C_BG)
    self.inb = p
    var h = self.panel(p, 0, 0, self.W, 56, 0x00838F)
    self.label(h, self.f_mid, 0xFFFFFF, 14, 16, 120).set_text("INBOX")
    self.l_icount = self.label(h, self.f_small, 0xFFFFFF, 140, 19, 326)
    self.l_icount.set_style_text_align(lv.TEXT_ALIGN_RIGHT, 0)
    var l = lv.obj(p)
    l.set_pos(8, 64)
    l.set_size(464, 334)
    l.set_style_bg_opa(0, 0)
    l.set_style_border_width(0, 0)
    l.set_style_pad_all(0, 0)
    self.ilist = l
    self.irows = []
    for i : 0 .. self.app.MAX_INBOX - 1
      var r = self.row(l, 0, i * 54, 456, 50, self.mk_inbox_cb(i))
      var dot = self.panel(r, 8, 19, 12, 12, 0x29B6F6)
      dot.set_style_radius(6, 0)
      var t = self.label(r, self.f_mid, self.C_TEXT, 28, 3, 420)
      var s = self.label(r, self.f_small, self.C_DIM, 28, 28, 420)
      self.irows.push([r, dot, t, s])
    end
    self.l_iempty = self.label(p, self.f_mid, self.C_DIM, 20, 100, 440)
    self.l_iempty.set_text("No cards yet.")
    self.b_iback = self.button(p, 8, 408, 228, 64, self.f_mid, "Back", / o, e -> self.go_idle())[0]
    var br = self.button(p, 244, 408, 228, 64, self.f_mid, "Mark all read", / o, e -> self.mark_read())
    self.b_iread = br[0]
    self.l_iread = br[1]
    p.add_flag(lv.OBJ_FLAG_HIDDEN)
  end

  def mk_cb(i) return def (obj, evt) self.clicked(i) end end
  def mk_row_cb(i) return def (obj, evt) self.row_clicked(i) end end
  def mk_menu_cb(i) return def (obj, evt) self.menu_clicked(i) end end
  def mk_inbox_cb(i) return def (obj, evt) self.inbox_row_clicked(i) end end

  # place n buttons (bottom aligned, 1 column up to 3 except 2 side by side) -> top y
  def place(btns, labels, opts)
    var n = size(opts)
    var cols = n <= 3 ? 1 : 2
    if n == 2 cols = 2 end
    var rows = (n + cols - 1) / cols
    var bh = rows == 1 ? 64 : (rows == 2 ? 58 : 52)
    var gap = 8
    var top = self.H - 8 - rows * bh - (rows - 1) * gap
    var bw = cols == 1 ? 464 : 228
    for i : 0 .. 5
      var bt = btns[i]
      if i < n
        bt.set_pos(8 + (i % cols) * (bw + gap), top + (i / cols) * (bh + gap))
        bt.set_size(bw, bh)
        bt.set_style_bg_color(lv.color(self.STYLE.find(opts[i].find("style", "neutral"), self.STYLE["neutral"])), 0)
        labels[i].set_width(bw - 16)
        labels[i].set_text(opts[i]["label"])
        labels[i].center()
        bt.remove_flag(lv.OBJ_FLAG_HIDDEN)
      else
        bt.add_flag(lv.OBJ_FLAG_HIDDEN)
      end
    end
    return top
  end

  # ---------------------------------------------------------------- events
  def clicked(i)
    self.wake()
    if self.mode == "card" return self.open_inbox() end
    if tasmota.millis() - self.armed_at < self.ARM_MS return nil end
    if self.mode == "pair" return self.app.pair_answer(i == 0) end
    var e = self.app.tap(i)
    if e != nil log("AR: tap " + str(i + 1) + ": " + e, 3) end
  end

  def row_clicked(i)
    if self.dimmed self.wake() return nil end      # the tap that wakes the screen opens nothing
    self.wake()
    var s = self.app.view_sessions()
    if i < size(s) self.open_menu(s[i]) end
  end

  def inbox_clicked() if self.dimmed self.wake() return nil end self.wake() self.open_inbox() end

  def ask_clicked()
    if self.dimmed self.wake() return nil end
    self.wake()
    var s = self.app.view_sessions()
    self.open_menu(size(s) > 0 ? s[0] : nil)
  end

  def menu_clicked(i)
    self.wake()
    if i >= size(self.mitems) return nil end
    var it = self.mitems[i]
    if it["id"] == "back" return self.go_idle() end
    var e = self.app.inquire(self.msess != nil ? self.msess["id"] : nil, it["id"])
    self.go_idle()
    if e == "demo"
      self.toast("Demo: " + it["label"])
    elif e != nil
      self.toast("Not sent: " + e)
    else
      self.toast("Asked: " + it["label"])
    end
  end

  def inbox_row_clicked(i) self.wake() self.open_card(i) end

  def mark_read()
    self.wake()
    if self.app.unread() > 0
      for c : self.app.view_inbox() c["read"] = true end
    elif self.app.demo == nil
      self.app.inbox.clear()                 # nothing unread: the button reads "Clear all"
    end
    self.render(false)
  end

  # ---------------------------------------------------------------- views
  def go_idle() self.view = "idle" self.render(false) end
  def open_inbox() self.view = "inbox" self.card_shown = nil self.render(false) self.ilist.scroll_to_y(0, 0) end

  def open_menu(sess)
    self.msess = sess
    self.view = "menu"
    self.render(false)
  end

  # i: row on the inbox screen (newest first)
  def open_card(i)
    var l = self.app.view_inbox()
    if i < 0 || i >= size(l) return nil end
    self.card_idx = size(l) - 1 - i
    l[self.card_idx]["read"] = true
    self.view = "card"
    self.card_shown = nil
    self.render(false)
  end

  # ArTap: send the click event to tap target i (0-based) of what is on the screen, as a finger would
  def press(i)
    var t = self.taps()
    if i < 0 || i >= size(t) return self.mode == "request" ? "no such button" : "no such tap target" end
    if self.mode == "pair"
      if tasmota.millis() - self.armed_at < self.ARM_MS return "not armed yet (request just appeared)" end
      t[i][0].send_event(lv.EVENT_CLICKED, nil)
      return nil
    end
    if self.mode == "request"
      if tasmota.millis() - self.armed_at < self.ARM_MS return "not armed yet (request just appeared)" end
      var n = self.app.stats["answered"]
      var before = self.shown_id
      t[i][0].send_event(lv.EVENT_CLICKED, nil)
      var q = self.app.current()
      return self.app.stats["answered"] > n || q == nil || q["id"] != before ? nil : "click had no effect"
    end
    t[i][0].send_event(lv.EVENT_CLICKED, nil)
    return nil
  end

  # [[object, label]] the tap targets on the screen, in ArTap order
  def taps()
    var t = []
    if self.mode == "request" || self.mode == "card" || self.mode == "pair"
      for i : 0 .. self.nbtn - 1 t.push([self.btns[i], self.blabels[i].get_text()]) end
    elif self.mode == "idle"
      for r : self.rows if !r[0].has_flag(lv.OBJ_FLAG_HIDDEN) t.push([r[0], r[2].get_text()]) end end
      t.push([self.b_inbox, self.l_inbox.get_text()])
      t.push([self.b_ask, "Ask..."])
    elif self.mode == "menu"
      for i : 0 .. size(self.mitems) - 1 t.push([self.mbtns[i], self.mitems[i]["label"]]) end
    elif self.mode == "inbox"
      for r : self.irows if !r[0].has_flag(lv.OBJ_FLAG_HIDDEN) t.push([r[0], r[2].get_text()]) end end
      t.push([self.b_iback, "Back"])
      t.push([self.b_iread, self.l_iread.get_text()])
    end
    return t
  end

  # ---------------------------------------------------------------- render
  # n: 0 idle, 1 request/card, 2 menu, 3 inbox (by index: LVGL objects are not compared)
  def show_panel(n)
    var l = [self.idle, self.req, self.menu, self.inb]
    for i : 0 .. 3
      if i == n l[i].remove_flag(lv.OBJ_FLAG_HIDDEN) else l[i].add_flag(lv.OBJ_FLAG_HIDDEN) end
    end
  end

  def render(new_req)
    var pr = self.app.pairing
    if pr != nil
      self.wake()
      self.show_panel(1)
      self.card_shown = nil
      var pid = "pair:" + pr["host"] + ":" + pr["code"]
      if self.mode != "pair" || self.shown_id != pid
        self.mode = "pair"
        self.shown_id = pid
        self.armed_at = tasmota.millis()
        self.toast_l.add_flag(lv.OBJ_FLAG_HIDDEN)
        var body = pr["host"] + " wants to use this display: show requests from its coding sessions and get your answers."
        if pr["replace"] body += " The computer paired now loses access." end
        body += "\n\nPair only if you started the installer yourself and the code matches the one it shows."
        self.render_req({"kind": "pair", "source": "", "title": pr["replace"] ? "Replace the pairing?" : "Pair with this computer?",
                         "cmd": "Computer: " + pr["host"] + "\nCode:     " + (size(pr["code"]) > 0 ? pr["code"] : "-"), "body": body},
                        [{"id": "yes", "label": "Pair", "style": "allow"}, {"id": "no", "label": "Reject", "style": "deny"}])
      end
      self.render_pair_left(pr)
      return nil
    end
    if self.mode == "pair" self.mode = nil self.shown_id = nil end
    var q = self.app.current()
    if q != nil
      self.wake()
      self.show_panel(1)
      self.mode = "request"
      self.card_shown = nil
      if q["id"] != self.shown_id || new_req
        if q["id"] != self.shown_id
          self.armed_at = tasmota.millis()
          self.toast_l.add_flag(lv.OBJ_FLAG_HIDDEN)      # the toast would cover the new buttons
        end
        self.shown_id = q["id"]
        self.render_req(q, q["options"])
      end
      self.render_q(q)
      return nil
    end
    self.shown_id = nil
    if self.view == "card" && (self.card_idx == nil || self.card_idx >= size(self.app.view_inbox())) self.view = "inbox" end
    self.mode = self.view
    if self.view == "menu"
      self.show_panel(2)
      self.render_menu()
    elif self.view == "inbox"
      self.show_panel(3)
      self.render_inbox()
    elif self.view == "card"
      self.show_panel(1)
      var c = self.app.view_inbox()[self.card_idx]
      if self.card_shown != c["id"]
        self.card_shown = c["id"]
        self.render_req({"kind": "info", "source": c["source"], "title": c["title"], "body": c["body"]},
                        [{"id": "back", "label": "Back to inbox", "style": "neutral"}])
        self.l_q.set_text(c["t"] > 0 ? tasmota.strftime("%H:%M", c["t"]) : "")
      end
    else
      self.show_panel(0)
      self.render_idle()
    end
  end

  static def trim_mid(s, n)
    if size(s) <= n return s end
    var h = (n - 5) * 2 / 3
    return s[0 .. h - 1] + " ... " + s[size(s) - (n - 5 - h) ..]
  end

  def render_req(q, opts)
    var k = self.KIND.find(q["kind"], self.KIND["notice"])
    self.hdr.set_style_bg_color(lv.color(k[0]), 0)
    self.l_kind.set_text(k[1])
    self.l_src.set_text(q["source"])
    self.l_rtitle.set_text(q["title"])
    var body = q["body"]
    var y = 100
    var cmd = q.find("cmd")
    if cmd != nil
      var shown = self.trim_mid(cmd, self.CMD_MAX)
      if shown != cmd body = (size(body) > 0 ? body + "\n\n" : "") + "Full text:\n" + cmd end
      var lines = 0
      for seg : string.split(shown, "\n")
        var n = (size(seg) + self.CMD_CHARS - 1) / self.CMD_CHARS
        lines += n > 0 ? n : 1
      end
      if lines > 6 lines = 6 end
      var h = lines * 16 + 16
      self.l_cmd.set_text(shown)
      self.cmdbox.set_height(h)
      self.cmdbox.remove_flag(lv.OBJ_FLAG_HIDDEN)
      y += h + 6
    else
      self.l_cmd.set_text("")
      self.cmdbox.add_flag(lv.OBJ_FLAG_HIDDEN)
    end
    self.l_body.set_text(body)
    if size(opts) == 0 opts = [{"label": "OK", "style": "neutral"}] end
    self.nbtn = size(opts)
    var top = self.place(self.btns, self.blabels, opts)
    var bh = top - y - 8
    if bh < 40 bh = 40 end
    self.body.set_pos(8, y)
    self.body.set_height(bh)
    self.body.scroll_to_y(0, 0)
  end

  def render_pair_left(pr)
    var left = (pr["exp"] - tasmota.millis()) / 1000
    if left < 0 left = 0 end
    self.l_q.set_text(str(left) + " s")
  end

  def render_q(q)
    var left = (q["exp"] - tasmota.millis()) / 1000
    if left < 0 left = 0 end
    var n = size(self.app.queue)
    self.l_q.set_text((n > 1 ? f"1 of {n}   " : "") + f"{left} s")
  end

  def render_idle()
    var a = self.app
    if a.token() == nil
      self.l_bridge.set_text("Not paired: run the installer on your computer")
      self.l_bridge.set_style_text_color(lv.color(0xF9A825), 0)
    elif a.bridge_online()
      self.l_bridge.set_text("Bridge connected")
      self.l_bridge.set_style_text_color(lv.color(0x43A047), 0)
    else
      self.l_bridge.set_text(a.last_seen == nil ? "Bridge: not seen since start" : "Bridge: not seen for " + str((tasmota.millis() - a.last_seen) / 60000) + " min")
      self.l_bridge.set_style_text_color(lv.color(self.C_DIM), 0)
    end
    var s = a.view_sessions()
    for i : 0 .. 5
      var r = self.rows[i]
      if i < size(s)
        var st = s[i]["state"]
        r[0].set_style_bg_color(lv.color(st == "input" ? self.C_ROW_INPUT : self.C_ROW), 0)
        r[1].set_style_bg_color(lv.color(self.STATE.find(st, 0x78909C)), 0)
        r[2].set_text(s[i]["name"])
        r[3].set_text(self.STATE_TEXT.find(st, st))
        r[3].set_style_text_color(lv.color(st == "input" ? 0xFFD54F : self.C_DIM), 0)
        r[0].remove_flag(lv.OBJ_FLAG_HIDDEN)
      else
        r[0].add_flag(lv.OBJ_FLAG_HIDDEN)
      end
    end
    if size(s) == 0
      self.l_hint.set_pos(20, 110)
      self.l_hint.set_text("No sessions known yet. Requests appear here.")
    else
      self.l_hint.set_pos(20, 384)
      self.l_hint.set_text(size(s) < 6 ? "Tap a session to ask it something." : "")
    end
    var u = a.unread()
    var n = size(a.view_inbox())
    self.l_inbox.set_text(u > 0 ? f"Inbox ({u} new)" : "Inbox")
    self.b_inbox.set_style_bg_color(lv.color(u > 0 ? self.STYLE["primary"] : self.STYLE["neutral"]), 0)
    self.minute = nil
    self.clock()
  end

  def render_menu()
    var s = self.msess
    var items = []
    if s != nil for it : self.app.view_inquiries() items.push({"id": it["id"], "label": it["label"], "style": "primary"}) end end
    items.push({"id": "pending", "label": "Pending?", "style": "allow"})
    items.push({"id": "back", "label": "Back", "style": "neutral"})
    self.mitems = items
    self.l_msrc.set_text(s != nil ? s["name"] : "(no session)")
    if s == nil
      self.l_mhint.set_text("No session known: only Pending? (answered by the bridge) works.")
    elif size(self.app.view_inquiries()) == 0
      self.l_mhint.set_text("No inquiries from the bridge yet (it sends them with the session list).")
    else
      self.l_mhint.set_text("The session answers on a card (also kept in the Inbox). Pending? is answered by the bridge at once.")
    end
    self.place(self.mbtns, self.mlabels, items)
  end

  def render_inbox()
    var l = self.app.view_inbox()
    var n = size(l)
    var u = self.app.unread()
    self.l_icount.set_text(n == 0 ? "" : f"{n} cards, {u} new")
    self.l_iread.set_text(u > 0 ? "Mark all read" : "Clear all")
    if n == 0 self.b_iread.add_flag(lv.OBJ_FLAG_HIDDEN) else self.b_iread.remove_flag(lv.OBJ_FLAG_HIDDEN) end
    for i : 0 .. size(self.irows) - 1
      var r = self.irows[i]
      if i < n
        var c = l[n - 1 - i]
        r[2].set_text(c["title"])
        r[3].set_text(c["source"] + (c["t"] > 0 ? "   " + tasmota.strftime("%H:%M", c["t"]) : ""))
        if c["read"] r[1].add_flag(lv.OBJ_FLAG_HIDDEN) else r[1].remove_flag(lv.OBJ_FLAG_HIDDEN) end
        r[0].remove_flag(lv.OBJ_FLAG_HIDDEN)
      else
        r[0].add_flag(lv.OBJ_FLAG_HIDDEN)
      end
    end
    if n == 0 self.l_iempty.remove_flag(lv.OBJ_FLAG_HIDDEN) else self.l_iempty.add_flag(lv.OBJ_FLAG_HIDDEN) end
  end

  def clock()
    var t = tasmota.rtc()["local"]
    var m = t / 60
    if m == self.minute return nil end
    self.minute = m
    self.l_clock.set_text(t > 1700000000 ? tasmota.strftime("%H:%M", t) : "--:--")
  end

  def sessions_changed()
    if self.mode == "idle" self.render_idle() elif self.mode == "menu" self.render_menu() end
  end

  def toast(s)
    self.toast_l.set_text(s)
    self.toast_l.remove_flag(lv.OBJ_FLAG_HIDDEN)
    self.toast_l.move_foreground()
    tasmota.remove_timer("ar_toast")
    tasmota.set_timer(2000, / -> self.toast_l.add_flag(lv.OBJ_FLAG_HIDDEN), "ar_toast")
  end

  # ---------------------------------------------------------------- once per second
  def tick()
    var q = self.app.current()
    var idle_ms = lv.display_get_default().get_inactive_time()
    if self.app.pairing != nil
      self.render_pair_left(self.app.pairing)
    elif q != nil
      self.render_q(q)
    elif self.mode == "idle"
      self.clock()
      if self.app.bridge_online() != (self.l_bridge.get_text() == "Bridge connected") self.render_idle() end
    elif idle_ms > self.VIEW_IDLE_MS
      self.go_idle()
    end
    var dim_s = self.app.cfg.find("dim_s", 60)
    if self.dimmed
      if idle_ms < 1500 self.wake() end
    elif q == nil && self.app.pairing == nil && dim_s > 0 && idle_ms > dim_s * 1000
      self.dimmed = true
      tasmota.cmd("DisplayDimmer " + str(self.app.cfg.find("dim", 10)), true)
    end
  end

  # backlight to full: after dimming, and also when the display's power (Tasmota's display relay is the
  # last POWER index) is off, e.g. switched off or still off after boot; DisplayDimmer > 0 switches it on
  def wake()
    var want = self.bright > 0 ? self.bright : 100
    var off = false
    try var p = tasmota.get_power() off = size(p) > 0 && !p[-1] except .. end
    if !off && !self.dimmed       # the real level, not only our own flag (it may have been set elsewhere)
      try var r = tasmota.cmd("DisplayDimmer", true) off = r["DisplayDimmer"] < want except .. end
    end
    if self.dimmed || off
      self.dimmed = false
      tasmota.cmd("DisplayDimmer " + str(want), true)
    end
    lv.display_get_default().trigger_activity()
  end

  def hide() for o : [self.idle, self.req, self.menu, self.inb] o.add_flag(lv.OBJ_FLAG_HIDDEN) end end

  # what is on the screen, read back from the LVGL objects (for ArStatus and tests)
  def readback()
    var scr = "none"
    if !self.req.has_flag(lv.OBJ_FLAG_HIDDEN) scr = self.mode == "card" ? "card" : (self.mode == "pair" ? "pair" : "request")
    elif !self.idle.has_flag(lv.OBJ_FLAG_HIDDEN) scr = "idle"
    elif !self.menu.has_flag(lv.OBJ_FLAG_HIDDEN) scr = "menu"
    elif !self.inb.has_flag(lv.OBJ_FLAG_HIDDEN) scr = "inbox"
    end
    var r = {"screen": scr, "dimmed": self.dimmed}
    if scr == "request" || scr == "card" || scr == "pair"
      r["kind"] = self.l_kind.get_text()
      r["source"] = self.l_src.get_text()
      r["title"] = self.l_rtitle.get_text()
      if !self.cmdbox.has_flag(lv.OBJ_FLAG_HIDDEN) r["cmd"] = self.l_cmd.get_text() end
      r["body_len"] = size(self.l_body.get_text())
      r["counter"] = self.l_q.get_text()
    elif scr == "idle"
      var sl = []
      var hl = []
      for x : self.rows
        if !x[0].has_flag(lv.OBJ_FLAG_HIDDEN)
          sl.push(x[2].get_text() + ": " + x[3].get_text())
          if x[3].get_text() == self.STATE_TEXT["input"] hl.push(x[2].get_text()) end
        end
      end
      r["title"] = self.l_title.get_text()
      r["clock"] = self.l_clock.get_text()
      r["bridge"] = self.l_bridge.get_text()
      r["sessions"] = sl
      r["waiting_for_you"] = hl
      r["hint"] = self.l_hint.get_text()
      r["inbox"] = self.l_inbox.get_text()
    elif scr == "menu"
      r["session"] = self.l_msrc.get_text()
    elif scr == "inbox"
      r["count"] = self.l_icount.get_text()
    end
    var tl = []
    for t : self.taps() tl.push(t[1]) end
    if scr == "request" || scr == "card" || scr == "pair" r["buttons"] = tl else r["taps"] = tl end
    if !self.toast_l.has_flag(lv.OBJ_FLAG_HIDDEN) r["toast"] = self.toast_l.get_text() end
    return r
  end
end

return ArUI
