# Tasmota LoRaWAN bridge decoder (LwDecode.be) for the ferraris meter reader's uplink,
# payload format version 1 on FPort 20 (encoder: apps/ferraris/ferraris_lw.be, README "LoRaWAN uplink").
# On the bridge: upload this file, LoRaWanDecoder<n> LwDecoFerraris.be, and load("LwDecode.be") in autoexec.be.
#
# Output: {"Device":"Ferraris reader","Version":1,"Event":false,"Start":false,"WhPerCount":100,
#          "Registers":[{"Register":1,"Accepted":true,"Count":20036,"Wh":2003600,"kWh":"2003.6",
#                        "AgeMin":7,"Corrected":false,"New":false}, ...]}
# kWh is text with the decimals of the unit (exact; the ESP32's single-precision floats are not),
# Wh an integer (absent when it would not fit). Without an accepted value: "Accepted":false and no
# Count/Wh/kWh. AgeMin is absent when the reader did not know it.

import strict
import global

global.FerrarisLwNodes = {}

class LwDecoFerraris
  static hashCheck = false          # every uplink counts: a heartbeat may repeat the previous bytes

  # count x 10^e Wh as kWh text with the decimals of the unit (e = 0..6)
  static def kwh(n, e)
    if e >= 3
      var k = 1
      for i : 1 .. e - 3 k *= 10 end
      return str(n * k)
    end
    var d = 3 - e                    # decimals
    var q = 1
    for i : 1 .. d q *= 10 end
    var s = str(n % q)
    while size(s) < d s = "0" + s end
    return str(n / q) + "." + s
  end

  static def decodeUplink(Name, Node, RSSI, FPort, Bytes)
    var data = {"Device": "Ferraris reader"}
    if FPort != 20 return data end
    var b = Bytes
    if size(b) < 2 data["Error"] = "payload too short" return data end
    var ver = b[0] >> 4
    var n = b[0] & 0x0F
    if ver != 1 data["Error"] = f"unknown format version {ver}" return data end
    if size(b) != 2 + 6 * n data["Error"] = f"{size(b)} bytes for {n} registers" return data end
    var fl = b[1]
    var e = fl & 0x07
    data["Version"] = ver
    data["Event"] = (fl & 0x08) != 0
    data["Start"] = (fl & 0x10) != 0
    if e < 7
      var u = 1
      for i : 1 .. e u *= 10 end
      data["WhPerCount"] = u
    end
    var regs = []
    var show = []
    for i : 0 .. n - 1
      var o = 2 + 6 * i
      var cnt = (b[o] << 16) | (b[o + 1] << 8) | b[o + 2]
      var age = (b[o + 3] << 8) | b[o + 4]
      var st = b[o + 5]
      var r = {"Register": i + 1, "Accepted": (st & 0x01) != 0}
      if st & 0x01
        r["Count"] = cnt
        if e < 7
          var u = data["WhPerCount"]
          if cnt <= 2000000000 / u r["Wh"] = cnt * u end
          r["kWh"] = LwDecoFerraris.kwh(cnt, e)
        end
        if age != 0xFFFF r["AgeMin"] = age end
        r["Corrected"] = (st & 0x02) != 0
        if st & 0x08 r["Overflow"] = true end
        show.push(r.find("kWh") != nil ? r["kWh"] + " kWh" : str(cnt))
      else
        show.push("-")
      end
      r["New"] = (st & 0x04) != 0
      regs.push(r)
    end
    data["Registers"] = regs
    global.FerrarisLwNodes[Node] = [Name, show, tasmota.rtc()["local"]]
    return data
  end

  static def HAssSensors() return {} end
  static def deviceInfo() return {"manufacturer": "tasmota-extras", "model": "ferraris reader"} end

  static def add_web_sensor()
    var msg = ""
    for n : global.FerrarisLwNodes
      var l = []
      for i : 0 .. size(n[1]) - 1 l.push(f"{i + 1}: {n[1][i]}") end
      msg += f"{{s}}{n[0]} meter{{m}}{l.concat(', ')}{{e}}"
    end
    return msg
  end
end

global.LwDeco = LwDecoFerraris
