var webserver = module('webserver')
webserver.buf = []
webserver.args = {}
webserver.handlers = {}
webserver.HTTP_GET = 1
webserver.HTTP_POST = 2
webserver.BUTTON_CONFIGURATION = 1
webserver.BUTTON_MAIN = 0
webserver.content_send = def (s) webserver.buf.push(s) end
webserver.content_start = def (t) webserver.buf.push(f"<!DOCTYPE html><html><head><meta charset=utf-8><title>{t}</title>") end
webserver.content_send_style = def () webserver.buf.push("<!--STYLE--></head><body><div style='text-align:left;display:inline-block;min-width:340px'>") end
webserver.content_stop = def () webserver.buf.push("</div></body></html>") end
webserver.content_button = def (b) webserver.buf.push("<p><form action=cn><button>Configuration</button></form></p>") end
webserver.code = nil
webserver.ctype = nil
webserver.content_open = def (c, m) webserver.code = c webserver.ctype = m end
webserver.content_close = def () end
webserver.check_privileged_access = def () return true end
webserver.has_arg = def (a) return webserver.args.contains(a) end
webserver.arg = def (a) return webserver.args.find(a, "") end
webserver.on = def (u, f, m) webserver.handlers[str(m) + u] = f end
webserver.html_escape = def (s)
  import string
  s = string.replace(s, "&", "&amp;") s = string.replace(s, "<", "&lt;") s = string.replace(s, ">", "&gt;")
  s = string.replace(s, "'", "&#39;") return s
end
webserver.take = def () var s = webserver.buf.concat() webserver.buf = [] return s end
return webserver
