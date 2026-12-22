# Real AES-128 (encryption only) in Berry for the host tests: crypto.AES_CBC.encrypt1(key, iv, data) encrypts
# data in place in CBC mode, as Tasmota's does. Slow, test-only. Use: import aes_real  aes_real.install(crypto)
var aes_real = module('aes_real')

var SBOX = bytes(
  "637C777BF26B6FC53001672BFED7AB76CA82C97DFA5947F0ADD4A2AF9CA472C0"
  "B7FD9326363FF7CC34A5E5F171D8311504C723C31896059A071280E2EB27B275"
  "09832C1A1B6E5AA0523BD6B329E32F8453D100ED20FCB15B6ACBBE394A4C58CF"
  "D0EFAAFB434D338545F9027F503C9FA851A3408F929D38F5BCB6DA2110FFF3D2"
  "CD0C13EC5F974417C4A77E3D645D197360814FDC222A908846EEB814DE5E0BDB"
  "E0323A0A4906245CC2D3AC629195E479E7C8376D8DD54EA96C56F4EA657AAE08"
  "BA78252E1CA6B4C6E8DD741F4BBD8B8A703EB5664803F60E613557B986C11D9E"
  "E1F8981169D98E949B1E87E9CE5528DF8CA1890DBFE6426841992D0FB054BB16")

def xt(a) a = a << 1 return (a & 0x100) ? (a ^ 0x11B) : a end

def expand(key)
  var w = key.copy()
  var rc = 1
  var i = 16
  while i < 176
    var t = w[i - 4 .. i - 1]
    if i % 16 == 0
      t = bytes().add(SBOX[t[1]] ^ rc, 1).add(SBOX[t[2]], 1).add(SBOX[t[3]], 1).add(SBOX[t[0]], 1)
      rc = xt(rc)
    end
    for j:0..3 w.add(w[i - 16 + j] ^ t[j], 1) end
    i += 4
  end
  return w
end

def block(w, s)          # s: 16 bytes, encrypted in place
  for i:0..15 s[i] = s[i] ^ w[i] end
  for r:1..10
    var t = bytes(-16)
    for c:0..3 for row:0..3 t[4 * c + row] = SBOX[s[4 * ((c + row) % 4) + row]] end end   # SubBytes + ShiftRows
    if r < 10
      for c:0..3                                                                             # MixColumns
        var a0 = t[4 * c] var a1 = t[4 * c + 1] var a2 = t[4 * c + 2] var a3 = t[4 * c + 3]
        t[4 * c] = xt(a0) ^ xt(a1) ^ a1 ^ a2 ^ a3
        t[4 * c + 1] = a0 ^ xt(a1) ^ xt(a2) ^ a2 ^ a3
        t[4 * c + 2] = a0 ^ a1 ^ xt(a2) ^ xt(a3) ^ a3
        t[4 * c + 3] = xt(a0) ^ a0 ^ a1 ^ a2 ^ xt(a3)
      end
    end
    for i:0..15 s[i] = t[i] ^ w[16 * r + i] end
  end
end

class AES_CBC_real
  static def encrypt1(key, iv, b)
    var w = expand(key)
    var prev = iv.copy()
    var o = 0
    while o < size(b)
      var s = bytes(-16)
      for i:0..15 s[i] = b[o + i] ^ prev[i] end
      block(w, s)
      for i:0..15 b[o + i] = s[i] end
      prev = s
      o += 16
    end
    return true
  end
end

aes_real.install = def (crypto) crypto.AES_CBC = AES_CBC_real end
return aes_real
