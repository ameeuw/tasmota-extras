# minimal LVGL mock for the agent_remote UI host test: every object accepts any setter (no-op); texts,
# the hidden flag, sizes/positions, event callbacks and the display inactivity time are tracked
import global
var lv = module('lv')
lv.LABEL_LONG_DOT = 1
lv.LABEL_LONG_WRAP = 0
lv.TEXT_ALIGN_CENTER = 2
lv.TEXT_ALIGN_RIGHT = 3
lv.OBJ_FLAG_HIDDEN = 1
lv.OBJ_FLAG_SCROLLABLE = 16
lv.OBJ_FLAG_CLICKABLE = 2
lv._sb = -1                     # what get_scroll_bottom() returns (content below the visible part)
lv.EVENT_CLICKED = 10
lv.objs = []
class LvEvent var code def init(c) self.code = c end def get_code() return self.code end end
class LvObj
  var flags, text, cbs, parent, x, y, w, h, kind, sy
  def init(parent, kind)
    self.flags = 0 self.text = nil self.cbs = [] self.parent = parent self.kind = kind
    self.x = 0 self.y = 0 self.w = 0 self.h = 0 self.sy = 0
    lv.objs.push(self)
  end
  def add_flag(f) self.flags = self.flags | f end
  def remove_flag(f) self.flags = self.flags & ~f end
  def has_flag(f) return (self.flags & f) != 0 end
  def set_text(t) if type(t) != "string" raise "type_error", "set_text needs a string" end self.text = t end
  def get_text() return self.text end
  def set_pos(x, y) self.x = x self.y = y end
  def set_size(w, h) self.w = w self.h = h end
  def set_width(w) self.w = w end
  def set_height(h) self.h = h end
  def get_height() return self.h end
  def get_scroll_y() return self.sy end
  def scroll_to_y(y, anim) self.sy = y end
  def get_scroll_bottom() return lv._sb - self.sy end
  def add_event_cb(cb, ev, ud) self.cbs.push([ev, cb]) end
  def send_event(ev, p) for c : self.cbs if c[0] == ev c[1](self, LvEvent(ev)) end end end
  # visible: this object and every parent without the hidden flag
  def visible() var o = self while o != nil if o.has_flag(1) return false end o = o.parent end return true end
  def member(n) return def (*a) return nil end end
end
lv.LvObj = LvObj
lv._scr = LvObj(nil, "screen")
lv.scr_act = def () return lv._scr end
lv.obj = def (p) return LvObj(p, "obj") end
lv.label = def (p) return LvObj(p, "label") end
lv.button = def (p) return LvObj(p, "button") end
lv.color = def (c) return c end
lv.font_montserrat = def (s) if [10, 14, 20, 28].find(s) == nil raise "value_error", "unknown font size" end return "m" + str(s) end
lv.font_embedded = def (n, s) if [8, 12, 16, 24].find(s) == nil raise "value_error", "unknown font size" end return n + str(s) end
lv.get_hor_res = def () return 480 end
class LvDisp var inactive def init() self.inactive = 0 end
  def get_inactive_time() return self.inactive end
  def trigger_activity() self.inactive = 0 end
end
lv._disp = LvDisp()
lv.display_get_default = def () return lv._disp end
return lv
