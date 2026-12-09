# 碰觸量測 — Project Commands

- 建置（Apple Silicon、macOS 13+；使用 Xcode 的 Swift 工具鏈）：`bash build.sh`，產物為 `build/BumpLab.app`。
- 啟動：在專案根目錄執行 `open build/BumpLab.app`。
- 第二台 Mac（建議）：`git clone https://github.com/woodengrass/Macintosh-giuu && cd Macintosh-giuu && bash build.sh && open build/BumpLab.app`（需已安裝 Xcode 或 Command Line Tools）。
- 複製至第二台 Mac（無 Xcode 時）：`ditto -c -k --keepParent build/BumpLab.app build/BumpLab.zip`，將 ZIP 傳到另一台 Mac、用 Finder 解壓，再開啟 `BumpLab.app`。
- Gatekeeper：若第二台 Mac 阻擋自己剛建置的 ad-hoc App，先嘗試開啟，再到「系統設定 → 隱私權與安全性」按該 App 的「強制打開 / Open Anyway」。
- 藍牙：兩台 Mac 都開啟藍牙並接受 App 的權限提示；若先前拒絕，到「系統設定 → 隱私權與安全性 → 藍牙」允許「碰觸量測」。
- 麥克風：在兩台 App 按「啟動麥克風」並允許；若先前拒絕，到「系統設定 → 隱私權與安全性 → 麥克風」允許 App，再重開。
- 輸入監控：若加速度計有權限提示，按「檢查權限／重試」，到「系統設定 → 隱私權與安全性 → 輸入監控」加入或啟用 `BumpLab.app`，再結束並重開 App。
- 就緒：兩台都顯示「掃描中／廣播中」，各自看到對方代碼、RSSI 和時鐘往返數值；各自的加速度計應顯示讀值或具體原因。
- 量測：使用內建麥克風與揚聲器、確認輸出未靜音並固定系統輸出音量及 App 增益，依序在接觸、約 20 cm 和約 1 m 各等約 20 秒並輪流發送（每次只由一台發送），接觸時一起輕碰以觀察校正後的時間差。
- 匯出：兩台各按「匯出 CSV…」保存當次工作階段數值；`utc_unix_s` 為本機牆鐘，跨機碰觸比對用單調時間與藍牙往返校正，`ble_rssi` 的 `detail` 區分廣播與連線讀值。
- 查看本機日誌：`/usr/bin/log show --last 10m --style compact --predicate 'subsystem == "local.macintosh-giuu.bumplab"'`。
- 結束：在「碰觸量測」按 ⌘Q，離開前匯出要保留的數值。

## giuu · 輕甩傳送（產品原型）

- 建置（兩台各自執行，Apple Silicon、macOS 13+、Xcode 或 Command Line Tools）：`bash build-giuu.sh`，產物為獨立的 `build/Giuu.app`。
- 重播實測手勢並驗證判定：`bash tests/replay-flick.sh`（加 `--verbose` 查看接近門檻的原因）。
- 啟動：`open build/Giuu.app`；關閉視窗後仍在選單列，按 `giuu` 重開；按「結束」離開。
- 兩台都開啟 Wi-Fi 和藍牙（不必加入同一網路），允許「輕甩傳送」的藍牙、區域網路、接收連入連線與下載項目權限；若被拒，至「系統設定 → 隱私權與安全性」開啟相應權限並重開 App。
- 傳送端按「檢查權限／重試」；若缺少動作資料，在「系統設定 → 隱私權與安全性 → 輸入監控」加入或啟用 `build/Giuu.app`，結束並重開；純接收端不需動作權限。
- 名片：先在「聯絡人」選自己的卡片並設為「我的名片」，在 giuu 按「我的名片」並允許聯絡人權限；曾拒絕請至「系統設定 → 隱私權與安全性 → 聯絡人」允許後重開。
- 練習：開啟「練習模式」，按「這是甩」或「這不是甩」標記接下來的整段動作；門檻越低越靈敏；退出前按「匯出動作紀錄…」儲存帶標記的原始加速度、角速度與判定數值。
- 傳送：關閉練習、拖入／選取檔案或名片，等最近訊號穩定後朝對方輕甩；兩台接近時接收端會顯示邀請，接受後存至 `~/Downloads`，名片另以「聯絡人」開啟。

## 左右揚聲器探針

- 建置（Apple Silicon、macOS 13+）：`bash build-stereo-probe.sh`，產物為 `build/stereo-probe`。
- 執行：單機 `build/stereo-probe both --mode sequential --band audible --volume 0.03 --pairs 10`；雙機先在接收端執行 `build/stereo-probe listen --mode sequential --band audible`，再在發送端執行 `build/stereo-probe play --mode sequential --band audible --volume 0.03 --pairs 10`；兩端可一同改成 `--band ultrasonic` 或 `--mode simultaneous`（每組含兩輪、交換頻段）；用 `build/stereo-probe devices` 查 `--input` 編號，接收端按 Ctrl-C 印出摘要。
