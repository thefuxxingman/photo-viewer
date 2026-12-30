"""서버에 올라온 파일을 앱과 상관없이 확인: 이름의 내용 지문이 실제 내용과 맞는지"""
import sys, os, hashlib
bad = n = 0
for d, _, fs in sorted(os.walk(sys.argv[1])):
    for f in sorted(fs):
        p = os.path.join(d, f)
        rel = os.path.relpath(p, sys.argv[1])
        if f in ("album.json", "album.old.json"): print("  ", rel, os.path.getsize(p)); continue
        n += 1
        h = hashlib.sha256(open(p, "rb").read()).hexdigest()[:12]
        ok = f.rsplit(".", 1)[0].endswith(h)
        bad += not ok
        print("  ", "OK " if ok else "BAD", rel, os.path.getsize(p))
print("SERVER files %d bad %d" % (n, bad))
