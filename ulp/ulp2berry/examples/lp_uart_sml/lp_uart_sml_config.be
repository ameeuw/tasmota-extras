#######################################################################
# LP UART SML config page: /lp_uart_sml
#
# - one editable OBIS table (code, name, unit, scaler, live value, delete),
#   presets, validation, saved to LP RAM (live) and /lp_uart_sml.json
# - diagnostics (LP core state, counters, telegram age, test telegrams)
# - LP RAM map, derived from the symbol table rendered by ulp2berry
#
# This module stays loaded and is kept small: it registers the page, answers
# the live status (GET ?st=1) and the actions (POST). The page itself is
# built by lp_uart_sml_page.be, which is compiled only when it's requested.
#######################################################################
import webserver

var lp_uart_sml_config = module('lp_uart_sml_config')

class lp_uart_sml_config_class
  var dir           # where the .be files are (tapp or file system root)

  def init()
    self.dir = size(tasmota.wd) ? tasmota.wd : "/"
  end

  def web_add_config_button()
    webserver.content_send("<p><form id=lp_uart_sml action='lp_uart_sml' style='display: block;' method='get'><button>LP UART SML</button></form></p>")
  end

  # Full page: compiled on demand from lp_uart_sml_page.be (see there)
  def get_lp_uart_sml()
    if !webserver.check_privileged_access() return nil end
    if webserver.has_arg("st")
      self.send_status()
      return
    end
    # compile() returns the file's result (the class); Tasmota's load() only returns a bool
    var page_class = compile(self.dir + "lp_uart_sml_page.be", "file")()
    page_class().send_page()
  end

  # GET /lp_uart_sml?st=1 -> {"v":{obis hex:[value, age s, meter scaler]},
  #                           "d":{diagnostics}, "l":[learned entries]}
  # age and meter scaler are null until the entry was in a good telegram.
  # The value is written as an exact decimal (json.dump would go through a
  # 32-bit float and lose e.g. the 0.01 Wh of a 500 kWh counter).
  def send_status()
    import json
    import lp_uart_sml
    var sml = lp_uart_sml.lp_uart_sml
    var v = []
    for e:sml.get_table()
      var i = e["index"]
      var age = sml.entry_age(i)
      var msc = age != nil ? str(sml.meter_scaler(i)) : "null"
      v.push(f"\"{e['obis']}\":[{sml.value_str(i)},{json.dump(age)},{msc}]")
    end
    webserver.content_open(200, "application/json")
    webserver.content_send('{"v":{' + v.concat(",") + '},"d":' + json.dump(sml.diagnostics()) + ',"l":' + json.dump(sml.get_learned()) +
                           ',"h":' + json.dump(sml.hist_status()) + '}')
    webserver.content_close()
  end

  def send_json(o)
    import json
    webserver.content_open(200, "application/json")
    webserver.content_send(json.dump(o))
    webserver.content_close()
  end

  # POST /lp_uart_sml: a=save&t=<json table> | a=test&k=[ehz|as2020|crc|junk] | a=reload
  #                    | a=hist&i=<interval s>&w=<wake %> | a=drain | a=inv&v=<0|1>
  def post_lp_uart_sml()
    if !webserver.check_privileged_access() return nil end
    import json
    import lp_uart_sml
    var sml = lp_uart_sml.lp_uart_sml
    var a = webserver.arg("a")
    try
      if a == "save"
        var t = json.load(webserver.arg("t"))
        var errors = sml.set_table(t)
        if size(errors) > 0
          self.send_json({"ok": false, "err": errors})
        else
          self.send_json({"ok": true})
        end
      elif a == "test"
        var k = webserver.arg("k")
        var n = sml.send_test(k)
        self.send_json({"ok": true, "bytes": n, "kind": size(k) ? k : "ehz"})
      elif a == "hist"
        var e = sml.set_hist_cfg(int(webserver.arg("i")), int(webserver.arg("w")))
        if e != nil
          self.send_json({"ok": false, "err": [e]})
        else
          self.send_json({"ok": true})
        end
      elif a == "inv"
        var e = sml.set_invert(webserver.arg("v"))
        if e != nil
          self.send_json({"ok": false, "err": [e]})
        else
          self.send_json({"ok": true})
        end
      elif a == "drain"
        var r = sml.hist_drain(1000)
        webserver.content_open(200, "application/json")
        webserver.content_send('{"ok":true,"records":' + str(r["records"]) + ',"published":' + (r["published"] ? "true" : "false") +
                               ',"messages":' + str(r["messages"]) + ',"json":[' + r["json"].concat(",") + ']}')
        webserver.content_close()
      elif a == "reload"
        var ok = sml.reload_lp()
        if ok
          self.send_json({"ok": true})
        else
          self.send_json({"ok": false, "err": [f"reload failed: {sml.uart_error}"]})
        end
      else
        self.send_json({"ok": false, "err": [f"unknown action '{a}'"]})
      end
    except .. as e, m
      print(f"LPSML: web error {e} {m}")
      self.send_json({"ok": false, "err": [f"{e}: {m}"]})
    end
  end

  def web_add_handler()
    webserver.on("/lp_uart_sml", / -> self.get_lp_uart_sml(), webserver.HTTP_GET)
    webserver.on("/lp_uart_sml", / -> self.post_lp_uart_sml(), webserver.HTTP_POST)
  end
end

lp_uart_sml_config.lp_uart_sml_config = lp_uart_sml_config_class()

#- create and register driver in Tasmota -#
if tasmota
  tasmota.add_driver(lp_uart_sml_config.lp_uart_sml_config)
  # web_add_handler() is only called at start-up; call it here for a hand load
  lp_uart_sml_config.lp_uart_sml_config.web_add_handler()
end

return lp_uart_sml_config
