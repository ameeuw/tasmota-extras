var light = module('light')
light.st = {"power": false}
light.get = def () return light.st end
light.set = def (m) for k : m.keys() light.st[k] = m[k] end end
return light
