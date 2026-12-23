# Agent remote app -- entry point
#
# packed: /agent_remote.tapp (or /.extensions/agent_remote.tapp); Tasmota loads this file with
# tasmota.wd = "/agent_remote.tapp#". Loose: the files of this folder on the FS root (tasmota.wd = "").
# The app registers global.agent_remote (agent_remote.be); the screens (agent_remote_ui.be) start only
# when LVGL runs on a display, without one the app still takes requests (status and commands only).
do
  import global
  var wd = tasmota.wd
  var d = size(wd) > 0 ? wd : "/"
  compile(d + "agent_remote.be", "file")()
  if global.contains("agent_remote") && global.agent_remote != nil
    var has_lv = false
    try has_lv = lv.get_hor_res() > 0 except .. end
    if has_lv
      # build the screens once Tasmota has finished starting LVGL (objects created while autoexec.be
      # runs at boot fail with "Unexpected class type 'lv_obj'")
      var start_ui = def ()
        if global.agent_remote.ui != nil return nil end
        try
          var UI = compile(d + "agent_remote_ui.be", "file")()
          UI(global.agent_remote)
          log("AR: screen started", 2)
        except .. as e, m
          log("AR: no screen: " + str(e) + " " + str(m), 2)
        end
      end
      tasmota.set_timer(1000, start_ui, "ar_ui_start")
    end
  end
end
