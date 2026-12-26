#!/usr/bin/env python3
"""表符的中文關鍵字表：打「蛋糕」「珍奶」就找得到 🍰🧋。

資料來源：Unicode CLDR 的繁體中文表符註解（Unicode License v3，可自由使用，要附版權聲明）。
只收表符面板裡有的表符（舊手機才畫得出來），順序照面板。

    python3 tools/build_emoji_keywords.py

產生：
    Keyboard/Resources/emoji_zh.txt
    android/app/src/main/res/raw/emoji_zh.txt
每行：表符<TAB>名稱|關鍵字|關鍵字…
"""
import os
import re
import sys
import urllib.request
import xml.etree.ElementTree as ET

CLDR_TAG = "release-49"
BASE = f"https://raw.githubusercontent.com/unicode-org/cldr/{CLDR_TAG}/common"
FILES = ["annotations/zh_Hant.xml", "annotationsDerived/zh_Hant.xml"]
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIN = re.compile("[\U0001F3FB-\U0001F3FF]")


def norm(s):
    return s.replace("\ufe0f", "")


def load_cldr():
    names, words = {}, {}
    for rel in FILES:
        with urllib.request.urlopen(f"{BASE}/{rel}", timeout=60) as r:
            root = ET.fromstring(r.read())
        for a in root.iter("annotation"):
            cp = norm(a.get("cp", ""))
            text = (a.text or "").strip()
            if not cp or not text:
                continue
            if a.get("type") == "tts":
                # 「旗子：台灣」→ 名稱用「台灣」
                names.setdefault(cp, text.split("：")[-1].strip())
            else:
                words.setdefault(cp, [w.strip() for w in text.split("|") if w.strip()])
    return names, words


def panel_emoji():
    src = open(os.path.join(ROOT, "Core/Sources/KeyboardCore/SymbolData.swift"), encoding="utf-8").read()
    i = src.index("static let emoji")
    j = src.index("static let", i + 10)
    seen, out = set(), []
    for title, body in re.findall(r'SymbolCategory\(title: "([^"]*)", items: \[(.*?)\]\)', src[i:j], re.S):
        for e in re.findall(r'"([^"]*)"', body):
            if e not in seen:
                seen.add(e)
                out.append(e)
    return out


def main():
    names, words = load_cldr()
    lines = []
    for e in panel_emoji():
        key = norm(e)
        if SKIN.search(key):
            continue
        name = names.get(key)
        kws = words.get(key, [])
        if not name and not kws:
            continue
        ordered = []
        for w in ([name] if name else []) + kws:
            w = w.replace("\t", " ").replace("|", " ")
            if w and w not in ordered:
                ordered.append(w)
        lines.append(e + "\t" + "|".join(ordered))
    text = "\n".join(lines) + "\n"
    for rel in ["Keyboard/Resources/emoji_zh.txt", "android/app/src/main/res/raw/emoji_zh.txt"]:
        path = os.path.join(ROOT, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
    print(f"{len(lines)} emoji, {len(text.encode())} bytes", file=sys.stderr)


if __name__ == "__main__":
    main()
