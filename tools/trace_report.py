"""把 tools/trace_memory.sh 查到的整理成幾行：前後多了哪些東西、沒放掉的畫面是誰抓著"""
import glob
import os
import re

D = "/tmp/nuonuo-trace"
UNIT = {"": 1, "B": 1, "K": 1024, "M": 1024 ** 2, "G": 1024 ** 3}


def size(text):
    m = re.fullmatch(r"([\d.]+)([BKMG]?)", text)
    return float(m[1]) * UNIT[m[2]] if m else 0.0


def heap(path):
    """個數  位元組  平均  類別"""
    out = {}
    for line in open(path, errors="replace"):
        m = re.match(r"\s*(\d+)\s+(\d+)\s+[\d.]+\s+(.+?)\s*$", line)
        if m:
            n, b = out.get(m[3], (0, 0))
            out[m[3]] = (n + int(m[1]), b + int(m[2]))
    return out


def vmmap(path):
    """區域  VIRTUAL  RESIDENT  DIRTY  SWAPPED"""
    out = {}
    for line in open(path, errors="replace"):
        m = re.match(r"(\S.*?)\s{2,}([\d.]+[KMG]?)\s+([\d.]+[KMG]?)\s+([\d.]+[KMG]?)\s+([\d.]+[KMG]?)", line)
        if m:
            out[m[1]] = (0, int(size(m[4]) + size(m[5])))
    return out


def compare(before, after, read, label):
    a, b = (os.path.join(D, f + ".txt") for f in (before, after))
    if not (os.path.exists(a) and os.path.exists(b)):
        return
    x, y = read(a), read(b)
    if not x or not y:
        print(f"TRACE {label} 讀不懂：" + open(b, errors="replace").read()[:300].replace("\n", " | "))
        return
    grow = sorted(((v[1] - x.get(k, (0, 0))[1], v[0] - x.get(k, (0, 0))[0], k) for k, v in y.items()), reverse=True)
    for size_, n, k in grow[:14]:
        if size_ > 50_000:
            print(f"TRACE {label} +{size_ / 1048576:.2f}MB {n:+d}個 {k[:110]}")


compare("typing-before-panels", "typing-after-panels", heap, "面板")
for p in ("kaomoji", "symbols"):
    compare(p + "-before", p + "-after", vmmap, p)
for f in sorted(glob.glob(D + "/screen-*.txt"))[:3]:
    print("TRACE 沒放掉的畫面 " + os.path.basename(f))
    for line in [x for x in open(f, errors="replace").read().splitlines() if x.strip()][:60]:
        print("TRACE   " + line[:220])
