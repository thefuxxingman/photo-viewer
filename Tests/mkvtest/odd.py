# 트랙 정보를 파일 맨 뒤로 옮긴 MKV, 조각마다 zlib로 압축한 MKV를 만든다
import sys, zlib
src = open(sys.argv[1], 'rb').read()
def idlen(b): return 1 if b >= 0x80 else 2 if b >= 0x40 else 3 if b >= 0x20 else 4
def el(d, p):
    n = idlen(d[p]); i = d[p:p+n]; q = p + n
    l = 1; m = 0x80
    while not d[q] & m: m >>= 1; l += 1
    v = d[q] & (m - 1)
    for k in range(1, l): v = v << 8 | d[q+k]
    return i, q + l, v, l, q
def size8(n): return bytes([1]) + n.to_bytes(7, 'big')
p = 0
i, s, n, _, _ = el(src, p); p = s + n
seg_at = p
i, seg, segn, l, q = el(src, p)
assert l == 8
out = bytearray(src[:seg]); p = seg; tracks = None; seek = None; z = bytearray()
while p < seg + segn:
    i, s, n, _, _ = el(src, p); e = s + n; raw = src[p:e]
    if i == b'\x16\x54\xae\x6b':
        tracks = raw; raw = b'\xec' + size8(len(raw) - 9) + bytes(len(raw) - 9)
    if i == b'\x11\x4d\x9b\x74': seek = (len(out), len(raw))
    out += raw; p = e
at = len(out) - seg; out += tracks
out[q:q+8] = size8(len(out) - seg)
a, b = seek; sh = bytes(out[a:a+b]); k = sh.index(b'\x53\xab\x84\x16\x54\xae\x6b') + 7
assert sh[k:k+2] == b'\x53\xac'
w = sh[k+2] & 0x7f
pos = at.to_bytes(8, 'big')
# 자리 숫자 칸이 좁으면 넓혀서 다시 쓰고, 뒤따르는 Void에서 그만큼 뺀다
new = sh[:k+2] + bytes([0x88]) + pos + sh[k+3+w:]
grow = len(new) - len(sh)
i0, s0, n0, l0, q0 = el(new, 0)
new = new[:q0] + (((1 << (7*l0)) | (n0 + grow)).to_bytes(l0, 'big')) + new[q0+l0:]
for tag in (b'\x4d\xbb',):
    j = new.rindex(tag, 0, k)
    new = new[:j+2] + bytes([0x80 | ((new[j+2] & 0x7f) + grow)]) + new[j+3:]
v = a + b
assert out[v] == 0xec
i1, s1, n1, l1, q1 = el(bytes(out), v)
void_total = (s1 - v) + n1 - grow
out[a:s1+n1] = new + b'\xec' + size8(void_total - 9) + bytes(void_total - 9)
open(sys.argv[2], 'wb').write(out)

# zlib
def enc(ident, body): return ident + size8(len(body)) + body
def walk(d):
    r = bytearray(); p = 0
    while p < len(d):
        i, s, n, _, _ = el(d, p); b = d[s:s+n]; p = s + n
        if i == b'\xa3': r += enc(i, b[:4] + zlib.compress(b[4:]))
        elif i == b'\xa0': r += enc(i, walk(b))
        elif i == b'\xa1': r += enc(i, b[:4] + zlib.compress(b[4:]))
        elif i == b'\xae': r += enc(i, b + enc(b'\x6d\x80', enc(b'\x62\x40', enc(b'\x50\x34', enc(b'\x42\x54', b'\0')))))
        elif i in (b'\x1f\x43\xb6\x75', b'\x16\x54\xae\x6b'): r += enc(i, walk(b))
        elif i in (b'\x11\x4d\x9b\x74', b'\x1c\x53\xbb\x6b', b'\xec', b'\xbf'): pass
        else: r += enc(i, b)
    return bytes(r)
body = walk(src[seg:seg+segn])
open(sys.argv[3], 'wb').write(src[:seg_at] + enc(b'\x18\x53\x80\x67', body))
