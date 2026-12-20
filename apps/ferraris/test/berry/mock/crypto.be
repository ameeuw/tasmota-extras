# host mock of Tasmota's crypto module, only what lorawan_node.be (LoRaWAN app, apps/lorawan) uses. NOT AES: encrypt1 leaves the
# block unchanged, so MICs and session keys are deterministic but meaningless (the real vectors are
# checked on the device with LwSelfTest).
var crypto = module('crypto')
class AES_CBC_mock static def encrypt1(key, iv, b) return true end end
crypto.AES_CBC = AES_CBC_mock
class SHA256_mock
  var d
  def init() self.d = bytes() end
  def update(b) self.d = self.d .. b end
  def out() var o = bytes() for i : 0 .. 31 o.add(size(self.d) > 0 ? self.d[i % size(self.d)] : 0, 1) end return o end
end
crypto.SHA256 = SHA256_mock
return crypto
