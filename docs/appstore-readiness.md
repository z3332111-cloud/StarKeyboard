# 糯糯鍵盤 App Store 準備（預覽分支）
基於 v0.19.0 / build-290，沒有合併正式版、沒有提交 Apple 審核，沒有發行。
## 本分支修改
- 全 iOS 目標 APP_STORE 旗標：商店版不見七天續簽、側載 IPA 引導及 GitHub 版本提醒，使用 App Store 更新。
- 隱私：編譯排除 MyMemory 外部翻譯，保留 iOS 本機翻譯。剪貼簿網址不在鍵盤中直接下載；使用者可先複製圖片本體。取消最近 80 次按鍵/選字的文字型診斷；版面、記憶體診斷仍可自行拷貝。保留選字學習機制。
- 完整取用說明改成選用；補數字/手寫畫面需系統切換鍵時的地球鍵。
- 高記憶體時保留學習資料、清理可重建的快取，不自行 exit(0) 結束程序。
- App 及 extension 內包 PrivacyInfo.xcprivacy，宣告目前原始碼可辨識的本機 UserDefaults、App 容器檔案時間、經過時間用途。CI 驗證兩個 bundle 中檔案存在。
- 獨立 CI 只編譯、測試、產出暫存 IPA；沒有 release 任務及寫入發版權限。
## 仍需完成
- 實機無網路/關閉完整取用/開啟完整取用測試，所有輸入法切換、候選、←送出、重開學習與停止程序的保存；比較 v0.19.0 避免記憶體回歸。
- App Group/資料搬家機制，切勿直接移除舊版，簽署身份不同時不能假設既有資料會保留。自願手動私密備份、匯入及亂序/損壞檔測試（詞彙、剪貼簿、設定、圖片）。
- 重新檢查所有網路路徑（Apple 線上語音需使用者明示、官方下載服務可能保留 IP）、App Privacy 標籤、第三方資料處理及素材授權。Manifest 為初版，不代表已通過審核，也不等於確認所有資料均無外傳。
- 鍵盤內不放打賞、付款或廣告。主 App Store 版先全功能免費，打賞可放獨立官網。
- 完成正式簽署、Apple Developer 會員、App Store Connect 套件、隱私/支援 URL、截圖、年齡分級、審查備註、TestFlight；正式上架之前需使用者確認。

官方 Apple 審查規範：https://developer.apple.com/app-store/review/guidelines/tw/ （4.4、4.4.1、3.1.1、5.1）
Required Reason API：https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api
