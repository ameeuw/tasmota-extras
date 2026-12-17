# lorawan_ui.be -- web page of the LoRaWAN app (Tasmota web server, Berry)
#
# Main menu button "LoRaWAN node" -> /lorawan. The page (HTML+CSS+JS, no CDN) is streamed in 1 KB
# chunks from lorawan_ui.html (inside lorawan.tapp when packed).
#
# Routes (JSON):
#   GET  /lorawan            the page
#   GET  /lw_st              status: global.lorawan.status() (no keys)
#   POST /lw_keys j=<json>   {"deveui","joineui","appkey"} (hex): WRITE-ONLY, stores /lorawan_keys.json
#                            -> {"st":<status>} or {"err"}; no route returns the keys
#   POST /lw_do   j=<json>   {"act":"on"|"off"|"join"|"forget"} -> {"st":<status>} or {"err"}

import webserver
import json

class LoRaWanUI
  static PAGE = "lorawan_ui.html"
  var a                         # LoRaWanApp
  var wd

  def init(a, wd)
    self.a = a
    self.wd = wd
    tasmota.add_driver(self)
  end

  def web_add_main_button()
    webserver.content_send("<p></p><form id=but_lw style='display:block;' action='lorawan' method='get'><button>LoRaWAN node</button></form>")
  end

  def web_add_handler()
    webserver.on("/lorawan", / -> self.page(), webserver.HTTP_GET)
    webserver.on("/lw_st", / -> self.h_st(), webserver.HTTP_GET)
    webserver.on("/lw_keys", / -> self.h_keys(), webserver.HTTP_POST)
    webserver.on("/lw_do", / -> self.h_do(), webserver.HTTP_POST)
  end

  def send_json(s)
    webserver.content_open(200, "application/json")
    webserver.content_send(s)
    webserver.content_close()
  end

  def page()
    if !webserver.check_privileged_access() return nil end
    webserver.content_start("LoRaWAN node")
    webserver.content_send_style()
    var fn = (size(self.wd) > 0 ? self.wd : "/") + self.PAGE
    var fh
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
      webserver.content_send("<p>Missing " + webserver.html_escape(fn) + "</p>")
    end
    webserver.content_button(webserver.BUTTON_MAIN)
    webserver.content_stop()
  end

  def arg_map()
    var p = webserver.has_arg("j") ? json.load(webserver.arg("j")) : nil
    if !isinstance(p, map) self.send_json('{"err":"bad json"}') return nil end
    return p
  end

  def h_st()
    if !webserver.check_privileged_access() return nil end
    self.send_json(json.dump(self.a.status()))
  end

  # write-only: the keys go to the key file and are never sent back or logged
  def h_keys()
    if !webserver.check_privileged_access() return nil end
    var p = self.arg_map()
    if p == nil return nil end
    var e = self.a.set_keys(p)
    p = nil
    if e != nil return self.send_json(json.dump({"err": e})) end
    self.send_json(json.dump({"st": self.a.status()}))
  end

  def h_do()
    if !webserver.check_privileged_access() return nil end
    var p = self.arg_map()
    if p == nil return nil end
    var act = p.find("act")
    var e
    if act == "on" e = self.a.set_on(true)
    elif act == "off" e = self.a.set_on(false)
    elif act == "join" e = self.a.join_now()
    elif act == "forget" self.a.forget()
    else e = "unknown action"
    end
    if e != nil return self.send_json(json.dump({"err": e, "st": self.a.status()})) end
    self.send_json(json.dump({"st": self.a.status()}))
  end
end

return LoRaWanUI
