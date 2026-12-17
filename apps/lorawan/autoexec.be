# LoRaWAN node app -- entry point
#
# packed: /lorawan.tapp (or /.extensions/lorawan.tapp); Tasmota loads this file with
# tasmota.wd = "/lorawan.tapp#". Loose: the files of this folder on the FS root (tasmota.wd = "").
# The app registers global.lorawan (lorawan.be); other apps look it up when they use it.
do
  import global
  var wd = tasmota.wd
  var d = size(wd) > 0 ? wd : "/"
  compile(d + "lorawan.be", "file")()
  if global.contains("lorawan") && global.lorawan != nil
    var UI = compile(d + "lorawan_ui.be", "file")()
    global.lorawan_ui = UI(global.lorawan, wd)
  end
end
