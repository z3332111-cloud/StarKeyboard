#!/bin/bash
# 用別人封存的句子驗收：只出總分、分類總分、和另一版比變好變差幾題，不印題目。
# 用法：blind_check.sh <ios|android> <句子檔> <SHA256> <成績放哪個資料夾> [另一版的成績資料夾]
# 句子檔：句子<Tab>每個字的注音（中間空一格，一聲不寫）[<Tab>分類]，一行一句，UTF-8；有聲調、沒聲調會各測一次
set -euo pipefail
[ $# -ge 4 ] || { sed -n 2,5p "$0"; exit 2; }
cd "$(dirname "$0")/.."
got=$( (sha256sum "$2" 2>/dev/null || shasum -a 256 "$2") | cut -d' ' -f1)
[ "$got" = "$3" ] || { echo "檔案指紋不一樣，不測（$got）"; exit 1; }
mkdir -p "$4"
set -- "$1" "$(cd "$(dirname "$2")" && pwd)/$(basename "$2")" "$3" "$(cd "$4" && pwd)" "${5:+$(cd "$5" && pwd)}"
case "$1" in
  ios) (cd Core && SWEEP_FILE="$2" SWEEP_OUT="$4" SWEEP_BASE="${5:-}" swift test -c release -Xswiftc -enable-testing --filter ChatSweepTests/testExternalFile 2>&1 | grep -E "^SWEEP|error:") ;;
  android) (cd android && SWEEP_FILE="$2" SWEEP_OUT="$4" SWEEP_BASE="${5:-}" gradle :app:testDebugUnitTest --no-daemon --tests '*RealDictionaryTest.sentenceFile' -i 2>&1 | grep -E "ANDROID (blind|句子)|FAILED|BUILD") ;;
  *) echo "第一個要寫 ios 或 android"; exit 2 ;;
esac
