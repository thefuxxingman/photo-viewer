# AAC(ADTS)를 방송 조각처럼 나누고, 조각마다 시각이 적힌 ID3 꼬리표를 붙인다
import sys
src = open(sys.argv[1], 'rb').read()
frames = []; p = 0
while p + 7 <= len(src):
    assert src[p] == 0xFF and src[p+1] & 0xF6 == 0xF0
    n = (src[p+3] & 3) << 11 | src[p+4] << 3 | src[p+5] >> 5
    frames.append(src[p:p+n]); p += n
def ss(n): return bytes([n >> 21 & 127, n >> 14 & 127, n >> 7 & 127, n & 127])
def tag(t):
    body = b'com.apple.streaming.transportStreamTimestamp\0' + (t & (1 << 33) - 1).to_bytes(8, 'big')
    f = b'PRIV' + ss(len(body)) + b'\0\0' + body
    return b'ID3\x04\0\0' + ss(len(f)) + f
START = (1 << 33) - 90000 * 100      # 재생 중에 숫자가 한 바퀴 돌게
PER = 188                            # 약 4초
def build(out, when):
    b = bytearray()
    for i in range(0, len(frames), PER): b += tag(START + when(i)) + b''.join(frames[i:i+PER])
    open(out, 'wb').write(b)
t = lambda i: i * 1024 * 90000 // 48000
build(sys.argv[2], t)
build(sys.argv[3], lambda i: t(i) + (900000 if i > len(frames) // 2 else 0))           # 가운데 10초가 빠진 방송
build(sys.argv[4], lambda i: t(i) if i < len(frames) // 2 else t(i - len(frames) // 2)) # 중간에 시각이 처음으로 돌아간 것
d = open(sys.argv[2], 'rb').read(12); assert d.hex() == '494433040000000000' + '3f5052', d.hex()
