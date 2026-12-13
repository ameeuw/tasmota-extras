# Ferraris meter reader -- entry point
#
# Works both ways:
#   - packed: /ferraris.tapp (or /.extensions/ferraris.tapp); Tasmota loads its autoexec.be
#     with tasmota.wd = "/ferraris.tapp#", so the app's own files are read from the archive
#   - loose:  the files of this folder copied to the FS root; this file is /autoexec.be and
#     tasmota.wd is ""
# tasmota.wd is reset when a nested load() returns, so every file reads it while it loads.
load(tasmota.wd + "ferraris.be")
