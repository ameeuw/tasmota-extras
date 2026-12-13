#!/usr/bin/env python3
"""Make test telegrams from real SML captures without the meter's identity.

usage: make_as2020_dummy.py in1.hex [in2.hex ...] > out.hex  (one telegram per line)

Replaces the server ID (meter serial, from the PublicOpen.Res), the client ID
and the transaction IDs of all messages (constant per meter on the AS2020) by
dummy bytes of the same length, then
recomputes every message CRC and the transport CRC (CRC-16/X-25, LSB first).
Values and secIndex are kept.
"""
import sys

def x25(data):
    crc = 0xFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0x8408 if crc & 1 else crc >> 1
    return crc ^ 0xFFFF

def octet(buf, i):
    """(start of value, length, next index) of the octet string TL at i"""
    tl = buf[i]
    assert tl & 0xF0 == 0x00 and tl & 0x0F >= 1, f"no short octet string at {i}"
    n = (tl & 0x0F) - 1
    return i + 1, n, i + 1 + n

def dummy(n, seed):
    return bytes((seed + k) & 0xFF if k == n - 1 else 0 for k in range(n))

def anonymize(t):
    t = bytearray(t)
    assert t[:8] == bytes.fromhex("1b1b1b1b01010101")
    # first message = PublicOpen.Res: 76 <trId> 62 xx 62 xx 72 63 0101 76 <codepage> <clientId> <reqFileId> <serverId>
    i = 8
    assert t[i] == 0x76
    _, _, i = octet(t, i + 1)                  # transactionId
    i += 4                                     # groupNo, abortOnError
    assert t[i:i + 5] == bytes.fromhex("7263010176"), "not a PublicOpen.Res"
    i += 5
    i = octet(t, i)[2] if t[i] != 0x01 else i + 1   # codepage
    cs, cn, i = octet(t, i)                    # clientId
    _, _, i = octet(t, i)                      # reqFileId
    ss, sn, i = octet(t, i)                    # serverId
    server, client = bytes(t[ss:ss + sn]), bytes(t[cs:cs + cn])
    fake_server = server[:min(5, sn - 4)] + dummy(sn - min(5, sn - 4), 1)  # keep the manufacturer prefix
    t = bytearray(bytes(t).replace(server, fake_server).replace(client, dummy(cn, 2)))
    # GetList.Res transaction ID (ASCII digits on the AS2020)
    j = bytes(t).find(bytes.fromhex("620162007263070177"))
    if j > 0:
        k = j - 1
        while k > 8 and not (t[k] & 0xF0 == 0 and (t[k] & 0x0F) - 1 == j - k - 1):
            k -= 1
        n = j - k - 1
        t[k + 1:j] = (b"1" + b"0" * (n - 2) + b"1")[:n]
    # message CRCs: each message runs from 76 to "63 crc crc 00"; every
    # message's transactionId (first field) becomes a dummy too
    i = 8
    m = 0
    while t[i] == 0x76:
        ts_, tn_, _ = octet(t, i + 1)
        if bytes(t[ts_:ts_ + tn_]) != (b"1" + b"0" * (tn_ - 2) + b"1")[:tn_]:   # GetList's, already done
            t[ts_:ts_ + tn_] = dummy(tn_, 0x10 + m)
        m += 1
        # walk the message with a tiny TL parser to find its end
        end = skip(t, i)
        crc_at = end - 4
        assert t[crc_at] == 0x63 and t[end - 1] == 0x00
        c = x25(t[i:crc_at])
        t[crc_at + 1], t[crc_at + 2] = c & 0xFF, c >> 8   # LSB first, like the transport CRC
        i = end
    while t[i] == 0x00:
        i += 1
    assert t[i:i + 5] == bytes.fromhex("1b1b1b1b1a")
    c = x25(t[:i + 6])
    t[i + 6], t[i + 7] = c & 0xFF, c >> 8
    return bytes(t)

def skip(t, i):
    """index after the SML element at i (lists, ints, octets; 1-byte TLs + 8x long octets)"""
    tl = t[i]
    if tl & 0x70 == 0x70:                      # list
        n = tl & 0x0F
        if tl & 0x80:
            n = (n << 4) | (t[i + 1] & 0x0F)
            i += 1
        i += 1
        for _ in range(n):
            i = skip(t, i)
        return i
    if tl == 0x00:
        return i + 1
    if tl & 0x80:                              # 2-byte TL octet string
        n = ((tl & 0x0F) << 4 | (t[i + 1] & 0x0F)) - 2
        return i + 2 + n
    return i + (tl & 0x0F)

if __name__ == "__main__":
    for f in sys.argv[1:]:
        t = bytes.fromhex(open(f).read().strip())
        print(anonymize(t).hex())
