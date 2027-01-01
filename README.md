# 糯糯鍵盤 StarKeyboard

支援 iOS 15 以上的 iPhone 鍵盤：注音、手寫、英文、數字、特殊符號、表情符號、日式顏文字、自製表符／貼圖、剪貼簿紀錄、可愛主題（可放自己的照片當背景）。

七款新主題的設計稿、原畫與互動預覽收在[主題設計圖鑑](docs/previews/theme-gallery/README.md)。

## 功能

| 功能 | 說明 |
|---|---|
| 注音（大千） | 整段注音一起選字（詞頻＋動態規劃，和麥注音同一類做法）、點候選字一段一段選、聯想詞、會記住你常選的字。字典來自[小麥注音](https://github.com/openvanilla/McBopomofo)（MIT 授權），鍵盤打開時讀進記憶體 |
| 手寫 | 用 iPhone 內建的文字辨識（Vision），寫完停一下就辨識。**實驗功能** |
| 拼音 | 漢語拼音（馬來西亞、中國用），自動斷音節（xi'an 用 ' 分開）、整句選字、簡拼（nh → 你好）、預設輸出繁體字（可切簡體）；要在設定打開 |
| 韓文 | 兩排式，子音母音自動拼成字（要在設定打開） |
| 日文 | 打羅馬拼音變假名（sakura → さくら／サクラ），還沒有漢字轉換（要在設定打開） |
| 翻譯 | 工具列「譯」：先打中文再翻成英、日、韓、法、德、西、泰、越、印尼文等；iOS 26 以上用 iPhone 內建翻譯，不行就用網路翻譯 MyMemory |
| 打錯字修正 | 英文按空白自動修正（馬上按刪除可復原），打字時列出拼字建議；注音按到旁邊的鍵、聲調打錯也猜得到，模糊音（ㄣㄥ、ㄓㄗ、ㄔㄘ、ㄕㄙ）可在設定打開 |
| 英文 | QWERTY、自動大寫、兩下空白變句號、Shift 連按兩下鎖定大寫 |
| 數字／符號 | 注音 123 頁和 iPhone 一樣（。，、？！和「」）。`#+=` 的程式符號一律半形，中文標點維持全形 |
| 特殊符號 ※ | 常用、括號、標點、箭頭、數學、單位、圈圈數字、希臘、框線、日文假名、注音 |
| 表情符號 ☺ | 分類＋最近使用 |
| 顏文字 (•ᴗ•) | 開心、可愛、愛心、打招呼、難過、生氣傻眼、動物、貓咪、抱抱、害羞、加油慶祝、謝謝拜託、晚安、驚訝害怕、無奈、翻桌、吃喝、工作運動、得意偷看、其他 |
| 我的表符 ⭐ | 自己打一個、從剪貼簿加文字、把圖片做成貼圖（點一下複製，再貼上）；長按進入刪除模式 |
| 剪貼簿 📋 | 自動記錄（最多 50～500 筆）、釘選、左右滑動刪除／釘選、只看釘選 |
| 主題 ⚙️ | 8 種配色、11 種按鍵造型（圓角／果凍／貓耳／雲朵／兔兔／狗狗／布丁／水母／火焰／水滴／鴨鴨）、自訂背景照片、淡化、按鍵透明度（可以全透明，只看得到字和照片） |
| 大小 ⚙️ | 鍵盤高度（80%～130%）、字的大小、按鍵間距都能用滑桿調，邊拖邊看 |
| 按鍵聲 ⚙️ | iPhone 原本／叮叮（Android 另有泡泡、木琴、叮鈴、啵啵）；機械鍵盤聲（真實錄音）：紅軸、茶軸、青軸、黑軸、靜音軸、奶油軸、熊貓軸、靜電容、IBM 老鍵盤、羊駝軸、黑墨軸、湖水綠軸、BOX 海軍軸、藍色 Alps（要用時才下載）。大鍵用空白鍵的錄音、放開時有彈回聲、連打每一下有一點不同 |
| 其他 | 按住空白鍵左右滑移動游標、按鍵震動 |

## iOS 的限制（不是 bug）

- **剪貼簿**：iOS 不讓鍵盤在背景讀剪貼簿，所以是「鍵盤打開的時候」才記錄剛複製的東西（鍵盤開著時每秒檢查一次）。
- **允許完整取用**：剪貼簿、聲音、震動、貼圖、背景圖都需要在設定裡開啟。
- **密碼欄、電話撥號**：iOS 會強制換回系統鍵盤。
- **貼圖**：鍵盤沒辦法直接把圖片打進輸入框，所以是點一下複製，再到輸入框長按「貼上」。

## 怎麼裝到 iPhone（沒有 Mac 也可以）

1. 這個專案放在 GitHub 上，每次更新程式，GitHub 會用雲端 Mac 自動打包（`.github/workflows/build.yml`）。
2. 到 GitHub 專案的 **Releases** 下載最新的 `StarKeyboard.ipa`。
3. 在 Windows 安裝 [Sideloadly](https://sideloadly.io/)＋ iTunes（要從 Apple 官網下載的版本，不是 Microsoft Store 版）。
4. iPhone 用傳輸線接電腦，打開 Sideloadly，把 ipa 拖進去，輸入 Apple ID，按 Start。
5. iPhone：設定 › 一般 › VPN 與裝置管理 › 信任你的 Apple ID。iOS 16 以上還要打開：設定 › 隱私權與安全性 › 開發者模式。
6. 設定 › 一般 › 鍵盤 › 鍵盤 › 新增鍵盤 › 糯糯鍵盤，再點進去打開「允許完整取用」。

免費 Apple ID 裝的 App 每 7 天會過期，用 Sideloadly 再裝一次就好（設定和剪貼簿紀錄不會不見）。

## 專案結構

```
Core/        注音組字、選字引擎、剪貼簿、表符資料（純邏輯，有自動測試）
Keyboard/    鍵盤擴充功能（畫面、按鍵、面板、手寫）
App/         外殼 App（安裝說明、試打、挑照片）
tools/       build_dict.py：把小麥注音的字典轉成 SQLite
project.yml  XcodeGen 專案設定（雲端打包時產生 Xcode 專案）
```

## 授權

- 程式：自己寫的。
- 注音字典：小麥注音 McBopomofo，MIT 授權，打包時下載並附上授權文件。程式沒有另外內嵌一份字典；`tools/build_dict.py` 在打包時把 McBopomofo 的 `data.txt` 轉成 `zhuyin.sqlite`。鍵盤打開時整表建成記憶體索引，按鍵本身不再查資料庫。
- 表情符號是系統字型顯示；顏文字是常見的文字組合。
- 字體（打包時下載、只留常用字）：jf open 粉圓（justfont）、芫荽 Iansui（But Ko）、霞鶩文楷 TC（LXGW）、源泉圓體 TW（ButTaiwan）、內海字體（max32002）、俐方體11號 Cubic 11（ACh-K），都是 SIL Open Font License 1.1。
- 額外字體（`tools/extra_fonts.tsv`，`.github/workflows/font-pack.yml` 下載、只留常用字，放在 font-pack 發佈，鍵盤要用才下載）：大波浪圓體、苦累蛙圓體、何某手寫體、獅尾四季春加糖、正風毛筆、莫大毛筆（max32002）、清松手寫體 1～6（Jason Sung）、悠哉字體（LXGW）、辰宇落雁體（Chenyu）、中規中矩體（peihe07）、宇文天穹（MoonlitOwen）、道源符體（Losketch）、饅頭黑體（mant0u0）、貓啃什錦黑 TC（Skr-ZERO）、曉聲通秋茄體（jeffreyxuan）、精品點陣體 9×9（scott0107000）、源雲明體（ButTaiwan）、瀞ノグリッチ明朝（amazusa）、獅尾四季春（max32002）、未來熒黑 Glow Sans TC（welai）、香萃刻宋（Miiiller）、寒蟬德黑體（ChillType）、長坂點宋 16／人偶仿宋 16／秋葉圓體 16（yzdnn）、精品點陣體 7×7（scott0107000）、宙黑體與昭源環方（Chiron Fonts）、獅尾 XD 珍珠／獅尾 B2 黑體／獅尾麥克黑體／古馬路口 1 號（max32002）、寒蟬無機體與寒蟬活宋體（Warren2060・ChillType）、資源圓體 RHR-TW 0.990（CyanoHao），都是 SIL Open Font License 1.1；字體檔裡保留原作者的著作權與授權資訊。
- 網路用語詞表（`tools/slang_phrases.txt`，約 1500 詞）：取自[善解輸入法 BopoMola](https://github.com/Nanako0129/BopoMola) 整理的 `data/lexicon/slang-add.tsv`（Nanako Tsai 與貢獻者；來源為中英文維基百科、維基詞典、PTT 鄉民百科等），授權 CC BY-SA 4.0（https://creativecommons.org/licenses/by-sa/4.0/），本專案只改了讀音格式。
- 繁簡對照：OpenCC，Apache 2.0。
- 按鍵音：叮叮、泡泡、木琴、叮鈴、啵啵是 tools/make_sounds.js 用程式合成，原創。
- 機械鍵盤軸的錄音：[kbsim](https://github.com/tplai/kbsim)（Copyright (c) Thomas Lai，MIT 授權），用 tools/import_switch_sounds.py 轉檔、去雜音，放在 SoundPack/，發佈在 nuonuo-keyboard 的 sound-pack（鍵盤要用才下載）；授權全文附在 Keyboard/Resources/Sounds/kbsim-LICENSE.txt 和 Android 的 res/raw/kbsim_license.txt。
- 英文滑行輸入的字表：hermitdave/FrequencyWords（OpenSubtitles 2018），CC BY-SA 4.0，打包時下載。
- 表情符號的中文關鍵字（打「蛋糕」找 🍰、打完字推薦表情）：[Unicode CLDR](https://github.com/unicode-org/cldr) release-49 的繁體中文表符註解，Copyright © 1991-2026 Unicode, Inc.，Unicode License v3（https://www.unicode.org/license.txt）；`tools/build_emoji_keywords.py` 轉成 Keyboard/Resources/emoji_zh.txt 和 Android 的 res/raw/emoji_zh.txt，只留表情面板裡有的表情。
