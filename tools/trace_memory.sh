#!/bin/bash
# 鍵盤測試跑的時候在旁邊等：測試要查記憶體就寫一個 .job，這裡用 Mac 的工具查完寫 .done
# 只在 GitHub 的模擬器上用，裡面沒有任何人的資料
D=/tmp/nuonuo-trace
rm -rf "$D"; mkdir -p "$D"; chmod 777 "$D"; touch "$D/ready"
while true; do
  for job in "$D"/*.job; do
    [ -f "$job" ] || continue
    read -r tool name pid address < "$job"
    rm -f "$job"
    case "$tool" in
      heap)  sudo heap -s "$pid" > "$D/$name.txt" 2>&1 ;;
      vmmap) sudo vmmap -summary "$pid" > "$D/$name.txt" 2>&1 ;;
      leaks) sudo leaks --trace="0x$address" "$pid" > "$D/$name.txt" 2>&1 ;;
    esac
    [ $? = 0 ] && [ -s "$D/$name.txt" ] || echo "$name 沒成功 $(date +%T)" >> "$D/failed.log"
    touch "$D/$name.done"   # 沒成功也要讓測試往下走，不過 failed.log 會記著
  done
  sleep 0.2
done
