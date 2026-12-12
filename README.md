# GlobalEagle YX-1 無線高速下載器（iOS 原生 SwiftUI App）

專為 **全球鷹 GlobalEagle YX-1**（AIT 曜鵬方案，IP `192.72.1.1`）設計的 iOS 影片管理與高速下載工具。

## P0 已實作功能

- **純唯讀安全連線**：先以 `GET /cgi-bin/Config.cgi?action=get&property=App.TimeOut` 檢查主機連線，不修改任何主機設定、不刪除記憶卡檔案。
- **分頁清單與正則解析**：支援分頁呼叫 `action=dir`、解析純文字或 HTML 包裝回應，不以 `BAD` 欄位誤判損毀，真實解析日期時間。
- **前後鏡頭配對驗證**：自動推導後鏡頭路徑並以 `HEAD` 實測檔案存在與精確 `Content-Length`。
- **日期與跨日時間篩選**：內建一鍵套用 `2026/12/12 00:00:00 ～ 02:00:00` 預設篩選，並支援「包含重疊區間」。
- **串流寫檔與並行控制**：採用 `URLSessionDownloadTask` 串流寫入 `Documents/YX-1/<日期>/<Front|Rear>/`（可直接在 iPhone「檔案」App 查看），支援 1/2/3/4/6/8 並行數切換、暫停/繼續/取消/重試與位元組完整性驗證。
- **P1 基礎探測**：內建 `Range: bytes=0-1023`（HTTP 206）探測按鈕。

---

## 透過 GitHub Actions 雲端編譯 `.ipa`（免 Mac、免付費開發者帳號）

1. 在 GitHub 建立一個新的 Repository（例如 `yx1-downloader-ios`）。
2. 將本資料夾內容推送到 GitHub：
   ```bash
   cd yx1-downloader-ios
   git init
   git add .
   git commit -m "Initial YX1Downloader iOS P0"
   git branch -M main
   git remote add origin <你的 GitHub Repo URL>
   git push -u origin main
   ```
3. 到 GitHub Repository 的 **Actions** 分頁，等待 `Build iOS IPA` workflow 在 `macos-latest` 跑完（會自動執行 XcodeGen、Unit Tests 並打包 `YX1Downloader.ipa`）。
4. 在完成的 Workflow 頁面底部 **Artifacts** 下載 `YX1Downloader-unsigned-ipa`。
5. 在 Windows 上透過 **Sideloadly** 或 **AltStore / SideStore** 使用免費 Apple ID 將 `.ipa` 簽署安裝至 iPhone 16 Pro。

---

## 首次使用與 2026/12/12 下載任務步驟

1. iPhone 連上 Wi-Fi：`GlobalEagle YX-1_XXXX`（若提示無網際網路，選擇「維持連線」；建議暫時關閉 4G/5G 行動數據）。
2. 開啟 **YX-1 下載器** → 點擊「連線並重新整理影片清單」。
3. 點擊「套用 2026/12/12 00:00~02:00 篩選」→ 自動跳轉到「影片瀏覽」確認 44 組時段。
4. 點擊「下載篩選全部」，系統會先自動以 `HEAD` 驗證後鏡頭檔案存在與大小，再開始批次高速下載。
