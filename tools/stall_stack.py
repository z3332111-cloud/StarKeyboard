#!/usr/bin/env python3
"""把 sample 的結果整理成看得懂的幾行：主畫面停在哪裡（只印我們的程式開始往下的部分），再列出其他正在忙的執行緒最深的幾層"""
import re, sys

lines = open(sys.argv[1], errors="replace").read().split("Call graph:", 1)[-1].split("Total number in stack", 1)[0].splitlines()
blocks, now = [], None
for line in lines:
    if re.match(r"\s+\d+ Thread_", line):
        now = [line.strip()]
        blocks.append(now)
    elif now is not None and line.strip():
        now.append(line)

def clean(line):
    return re.sub(r"\s*\[0x[0-9a-f,x. ]+\]", "", re.sub(r"^[\s+!:|]*", "", line))[:170]

for i, block in enumerate(blocks):
    main = "main-thread" in block[0]
    body = [clean(l) for l in block[1:]]
    if main:
        # 測試框架那幾十層不用印
        start = next((n for n, l in enumerate(body) if re.search(r"RealUseTests|FirstKeysTests|KeyboardViewController|TopBarView", l)), max(0, len(body) - 60))
        print(block[0]); print("\n".join(body[start:start + 90]))
    elif not re.search(r"__workq_kernreturn|mach_msg2_trap|__psynch_cvwait", body[-1] if body else "__workq_kernreturn"):
        print("-- " + block[0]); print("\n".join(body[-8:]))
