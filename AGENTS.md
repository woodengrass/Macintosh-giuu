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
