# host mock of Tasmota's path module
var path = module('path')
path.exists = def (f) import os return os.path.exists(f) end
path.remove = def (f) import os return os.remove(f) == nil || true end
return path
