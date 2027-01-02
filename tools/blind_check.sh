#!/bin/bash
# 用別人封存的句子驗收：只出總分、分類總分、和另一版比變好變差幾題，不印題目。
# 用法：blind_check.sh <ios|android> <句子檔> <SHA256> <成績放哪個資料夾> [另一版的成績資料夾]
#       blind_check.sh selftest <ios|android>   用假句子確認：該擋的會擋，題目不會跑進輸出、錯誤訊息、留下的檔案
# 句子檔：句子<Tab>每個字的注音（中間空一格，一聲不寫）<Tab>分類，一行一句，UTF-8。
# 一定要剛好 216 句、6 類，有聲調、沒聲調各測一次，少一題或整個被跳過都算失敗
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
WANT="${BLIND_SENTENCES:-216}"; GROUPS_WANT="${BLIND_GROUPS:-6}"
sha() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1; }

if [ "${1:-}" = selftest ]; then
  T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
  SECRET=窗前明月照糯糯; bad=0
  make() {   # 幾句 幾類 注音對不對
    python3 - "$T/set.txt" "$1" "$2" "$3" "$SECRET" <<'PY'
import sys
path, n, groups, good, secret = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5]
read = "ㄔㄨㄤ ㄑㄧㄢˊ ㄇㄧㄥˊ ㄩㄝˋ ㄓㄠˋ ㄋㄨㄛˋ ㄋㄨㄛˋ"
with open(path, "w", encoding="utf-8", newline="\n") as f:
    for i in range(n):
        r = read if good == "yes" or i != n // 2 else read.rsplit(" ", 1)[0]
        f.write(f"{secret}\t{r}\t類{i % groups}\n")
PY
  }
  try() {   # 說明 該過(0)或該擋(1) 指紋
    rm -rf "$T/out"; mkdir "$T/out"
    BLIND_ALLOW_DIRTY=1 BLIND_KEEP="$T/out/raw.log" bash "$HERE" "$KIND" "$T/set.txt" "${3:-$(sha "$T/set.txt")}" "$T/out" > "$T/out/shown.log" 2>&1; code=$?
    [ "$2" = 0 ] && ok=$([ $code = 0 ] && echo 1 || echo 0) || ok=$([ $code != 0 ] && echo 1 || echo 0)
    leak=$(grep -rl "$SECRET" "$T/out" ${BLIND_SCAN:-} 2>/dev/null | wc -l | tr -d ' ')
    echo "selftest $KIND $1：$([ "$ok" = 1 ] && echo 對 || echo "不對（結束碼 $code）")，題目外流 $leak 處"
    if [ "$ok" != 1 ] || [ "$leak" != 0 ]; then bad=1; grep -v "$SECRET" "$T/out/shown.log" | head -20; fi
  }
  KIND="$2"
  make 216 6 yes; try "正常 216 句" 0
  try "指紋不對" 1 0000
  make 215 6 yes; try "少一句" 1
  make 216 5 yes; try "少一類" 1
  make 216 6 no;  try "有一句注音少一個" 1
  make 0 6 yes;   try "空的" 1
  exit $bad
fi

[ $# -ge 4 ] || { sed -n 2,7p "$0"; exit 2; }
KIND="$1"; HASH="$3"
SET="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
cd "$(dirname "$HERE")/.." || exit 2
mkdir -p "$4"; OUT="$(cd "$4" && pwd)"; BASE="${5:+$(cd "$5" && pwd)}"
got=$(sha "$SET")
[ "$got" = "$HASH" ] || { echo "檔案指紋不一樣，不測（$got）"; exit 1; }
version=$(git rev-parse HEAD)
if [ -n "$(git status --porcelain)" ]; then
  [ "${BLIND_ALLOW_DIRTY:-}" = 1 ] || { echo "有沒提交的改動，不知道測的是哪一版，不測"; exit 1; }
  version="$version+改過"
fi
RAW="${BLIND_KEEP:-$(mktemp)}"; [ -n "${BLIND_KEEP:-}" ] || trap 'rm -f "$RAW"' EXIT
export SWEEP_FILE="$SET" SWEEP_OUT="$OUT" SWEEP_BASE="$BASE" SWEEP_PACES=150 SWEEP_COUNT="$WANT" SWEEP_GROUPS="$GROUPS_WANT"
rm -f "$OUT"/external-*.tsv "$OUT"/android-*.tsv
case "$KIND" in
  ios) ${BLIND_IOS:-swift test --package-path Core -c release -Xswiftc -enable-testing --filter ChatSweepTests/testExternalFile} > "$RAW" 2>&1; code=$?; P="SWEEP external" ;;
  android) ${BLIND_ANDROID:-gradle -p android :app:testDebugUnitTest --no-daemon --rerun-tasks --tests *RealDictionaryTest.sentenceFile -i} > "$RAW" 2>&1; code=$?; P="ANDROID blind external" ;;
  *) echo "第一個要寫 ios 或 android"; exit 2 ;;
esac
echo "版本 $version　題目 ${got:0:12}…　每個鍵 150 毫秒"
# 只放行成績的格式，其他（包括錯誤訊息）一律不印
grep -oE "$P tones=(yes|no) (pace=[0-9]+ms )?sentences=[0-9]+ commit_exact=[0-9.]+ commit_chars=[0-9.]+( bar_top[0-9]+=[0-9.]+)*|$P tones=(yes|no) [^ /]{1,8} [0-9]+/[0-9]+$|$P tones=[a-z]+ 和另一版比 better=[0-9]+ worse=[0-9]+ same=[0-9]+|第 [0-9]+ 行的字數和注音數不一樣|題數或分類數不對：[0-9]+ 句、[0-9]+ 類" "$RAW" | awk '!seen[$0]++'
fail=0
for tone in yes no; do
  grep -qE "$P tones=$tone (pace=[0-9]+ms )?sentences=$WANT " "$RAW" || { echo "失敗：$([ $tone = yes ] && echo 有 || echo 沒有)聲調那次沒有測滿 $WANT 句"; fail=1; }
  n=$(grep -oE "$P tones=$tone [^ /]{1,8} [0-9]+/[0-9]+$" "$RAW" | sort -u | wc -l | tr -d ' ')
  [ "$n" = "$GROUPS_WANT" ] || { echo "失敗：分類只看到 $n 類"; fail=1; }
done
for f in "$OUT"/external-*.tsv "$OUT"/android-*.tsv; do
  [ -f "$f" ] || continue
  grep -qvE "^(OK|BAD)	[0-9]+$" "$f" && { echo "失敗：成績檔裡有不該有的東西，刪掉"; rm -f "$f"; fail=1; }
done
[ $code = 0 ] || { echo "失敗：測試結束碼 $code"; fail=1; }
exit $fail
