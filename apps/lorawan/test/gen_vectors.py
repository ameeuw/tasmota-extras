# Independent LoRaWAN 1.0.x test vectors for test/berry/test_eu868.be (Python "cryptography", test keys only):
#   uv run --no-project --with cryptography python3 apps/lorawan/test/gen_vectors.py
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.cmac import CMAC
import struct
def aes_e(k, b): e = Cipher(algorithms.AES(k), modes.ECB()).encryptor(); return e.update(b) + e.finalize()
def aes_d(k, b): d = Cipher(algorithms.AES(k), modes.ECB()).decryptor(); return d.update(b) + d.finalize()
def cmac(k, m): c = CMAC(algorithms.AES(k)); c.update(m); return c.finalize()
K = bytes.fromhex("2B7E151628AED2A6ABF7158809CF4F3C")          # RFC 4493 key, used as a test AppKey
devnonce = 0x0007
joinnonce = bytes.fromhex("5A0B00")                              # LE 0x000B5A
netid = bytes.fromhex("130000")                                  # TTN NetID 0x000013, LE
devaddr = 0x260B1234
cf = b"".join(struct.pack("<I", int(f * 10000))[:3] for f in (867.1, 867.3, 867.5, 867.7, 867.9)) + b"\x00"
body = joinnonce + netid + struct.pack("<I", devaddr) + bytes([0x03, 0x05]) + cf
mhdr = b"\x20"
mic = cmac(K, mhdr + body)[:4]
ja = mhdr + aes_d(K, body + mic)
blk = joinnonce + netid + struct.pack("<H", devnonce)
nwk = aes_e(K, b"\x01" + blk + b"\x00" * 7)
app = aes_e(K, b"\x02" + blk + b"\x00" * 7)
print("JA_CF", ja.hex().upper()); print("NWK", nwk.hex().upper()); print("APP", app.hex().upper())
body2 = joinnonce + netid + struct.pack("<I", devaddr) + bytes([0x03, 0x01])
ja2 = mhdr + aes_d(K, body2 + cmac(K, mhdr + body2)[:4])
print("JA_NOCF", ja2.hex().upper())
def crypt(k, da, fc, d, data):
    out = b""
    for i in range(0, len(data), 16):
        a = b"\x01" + b"\0" * 4 + bytes([d]) + struct.pack("<II", da, fc) + b"\0" + bytes([i // 16 + 1])
        s = aes_e(k, a); out += bytes(x ^ y for x, y in zip(data[i:i + 16], s))
    return out
def fmic(k, da, fc, d, msg): return cmac(k, b"\x49" + b"\0" * 4 + bytes([d]) + struct.pack("<II", da, fc) + b"\0" + bytes([len(msg)]) + msg)[:4]
def frame(mt, fctrl_extra, fopts, fc, port, pl, d):
    m = bytes([mt << 5]) + struct.pack("<I", devaddr) + bytes([fctrl_extra | len(fopts)]) + struct.pack("<H", fc & 0xFFFF) + fopts
    if port is not None: m += bytes([port]) + crypt(nwk if port == 0 else app, devaddr, fc, d, pl)
    return m + fmic(nwk, devaddr, fc, d, m)
# downlink 0: FOpts LinkADRReq (DR0, TXPower 1, ChMask 00FF cntl 0, NbTrans 1) + DevStatusReq + RXTimingSetupReq(5), FPort 3 payload C0FFEE
fo = bytes.fromhex("03" "01" "FF00" "01") + bytes.fromhex("06") + bytes.fromhex("0805")
print("DN0", frame(3, 0, fo, 0, 3, bytes.fromhex("C0FFEE"), 1).hex().upper())
# downlink 1: FPort 0 (MAC in FRMPayload, NwkSKey): RXParamSetupReq (RX1DROffset 0, RX2 DR3, 869.525) + NewChannelReq ch 8 868.8 MHz? -> outside band (refused) + DutyCycleReq 0 + unknown 0x7F 1 2
pl = bytes.fromhex("05") + bytes([0x03]) + struct.pack("<I", 8695250)[:3] + bytes.fromhex("07") + bytes([8]) + struct.pack("<I", 8688000)[:3] + bytes([0x50]) + bytes.fromhex("0400") + bytes.fromhex("7F0102")
print("DN1", frame(3, 0, b"", 1, 0, pl, 1).hex().upper())
# expected uplink FCnt 0, FPort 2, payload 010203 with FOpts = answers of DN0 (LinkADRAns 07, DevStatusAns 00 <snr>, RXTimingSetupAns)
print("UP_FOPTS_ORDER", "sticky first: 08 | 0307 | 0600xx")
up = frame(2, 0, bytes.fromhex("08" "0307" "060008"), 0, 2, bytes.fromhex("010203"), 0)
print("UP0", up.hex().upper())
