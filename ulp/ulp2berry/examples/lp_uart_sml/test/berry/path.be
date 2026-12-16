var path = module('path')
path.exists = def (p) try var f = open(p, "r") f.close() return true except .. return false end end
return path
