# ForensiKit 5 分鐘 Demo（簡報 live demo／備援影片）

> T16 交付物。期末報告以 **live demo** 為主，現場出狀況時改播**備援影片**；兩者走同一套流程，影片**最長 5 分鐘**。
> 給調查局講師的完整版（8 章、約 15–20 分鐘）是 `Start-FKDemo.ps1` 不加參數；本文件用 `-Short`。

## 1. 這支 Demo 要讓觀眾看到什麼

一條主線、四個重點，其他（市場、架構、限制、AC7 比較表）放簡報投影片：

1. **事前部署**：一行指令加大 log 上限、建立 vault、排程備份。
2. **攻擊者清掉 Security log** 之後，現行 log 裡的攻擊事件歸零。
3. **一鍵匯出**：資訊室人員只要在 GUI 選時段、設密碼、按一個按鈕。
4. **證據還在、而且可驗證**：從 vault 取回被清除的攻擊事件；SHA-256 全部一致，竄改 1 個位元組就被指出。

與講師版的差異（`-Short` 省略的部分）：測試環境說明、log 上限／vault 權限細節、S7 時段外雜訊、證據包結構／manifest／action log／監管鏈表單內容、時段裁切檢查、artifact、`.fkpkg` 竄改、限制與工具足跡、收尾清理。時段起點取「目前這一分鐘」、終點取「下一分鐘」，不必等整分鐘。

## 2. 時間預算

依 T12 在 VM 上的實測（安裝後首次備份 15 秒、S1 約 38 秒、手動備份 10 秒、匯出 27 秒）估算：

| # | 段落 | 實際耗時 | 影片中（剪輯後） |
|---|---|---|---|
| 0 | 開場：輸入指令、標題畫面 | 15 秒 | 15 秒 |
| 1 | 事前部署：安裝常駐保全（含等首次備份） | 30 秒 | 20 秒（備份等待 ×2） |
| 2 | 時段起點 → S1、S2、S4 | 50 秒 | 15 秒（S1 等待 ×4） |
| 3 | 清除前的攻擊事件 → 觸發備份 → S6 清除 → 時段終點 | 50 秒 | 40 秒（備份等待 ×2） |
| 4 | GUI 一鍵匯出（填表 ＋ 匯出） | 80 秒 | 45 秒（填表 ×2、匯出 ×3） |
| 5 | 接收方：輸入密碼、解密、現行 log vs vault 取回 | 55 秒 | 50 秒 |
| 6 | 完整性驗證：Test-FKPackage、獨立重算、竄改測試 | 40 秒 | 40 秒 |
| 7 | 結果摘要 | 15 秒 | 15 秒 |
|   | **合計** | **約 5 分 35 秒** | **約 4 分 20 秒** |

- **影片**：只加速「等待中」的片段（畫面上標「×2」「×4」），結果畫面與輸出不剪、不改，總長控制在 4:30 左右，留 30 秒餘裕。
- **live demo**：實際耗時會超過 5 分鐘。等待中的時間拿來講解（腳本每一步都會停下來等 Enter）；若主持人限時 5 分鐘，現場改成「第 1 段事前部署在上台前先跑完」（見第 6 節），可省約 30 秒。

## 3. 錄影前準備（每一次錄影都做）

### 3.1 主機端

1. 確認 Windows hypervisor 已關閉：`bcdedit` 中 `hypervisorlaunchtype` 為 `off`（否則 VM 開不起來，見 `docs/VM_SETUP.md`）。
2. 電源模式設為「最佳效能」，錄影時 VM 視窗保持在前景（VM 被排到 E-core 會變很慢）。
3. 關掉通知（Windows「勿擾」），關掉會跳視窗的程式（通訊軟體、雲端硬碟同步）。
4. 還原快照並開機（`demo-ready` 是存檔狀態，開機會直接回到已開好的系統管理員 PowerShell）：
   ```powershell
   & "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe" snapshot FK-Win11 restore demo-ready
   & "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe" startvm FK-Win11
   ```
5. **把有 `-Short` 的 `Start-FKDemo.ps1` 複製進 VM。** `demo-ready` 裡的是 commit b1b07d9 的版本，還沒有 `-Short`。
   VM 開好後在主機執行（會覆蓋 VM 裡的舊檔；快照本身不受影響，所以每次還原後都要再複製一次）：
   ```powershell
   & "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe" guestcontrol FK-Win11 copyto `
       --username analyst --passwordfile C:\FK-VM\pw.txt `
       --target-directory 'C:\FK\ForensiKit\scripts\demo\' `
       "<repo>\scripts\demo\Start-FKDemo.ps1"
   ```
   流程定案後，可以重拍一次 `demo-ready`（內含新版腳本），之後就不必每次複製（見第 6 節）。

### 3.2 VM 內（還沒開始錄）

1. 對時：`Get-Date` 與主機時鐘比對；還原快照後 VM 時鐘可能落後，差超過 1 分鐘就執行 `w32tm /resync /force`。
2. 確認目前位置是 `C:\FK\ForensiKit`，而且視窗標題有「系統管理員」。
3. `Clear-Host`，讓畫面乾淨。
4. 先想好證據包密碼（至少 8 個字元，例如 `Demo@2026`），錄影時要輸入三次（GUI 兩次、主控台一次）。

### 3.3 錄影軟體

- 只錄 VM 視窗（OBS「視窗擷取」或 Xbox Game Bar `Win`+`Alt`+`R`），1920×1080、30 fps。
- VM 視窗最大化，PowerShell 字型已在 `demo-ready` 放大；GUI 開啟後也在同一個 VM 畫面內。
- **建議不錄聲音**：live demo 失敗改播影片時，講者照第 4 節的口白現場配音，影片和 live demo 講法一致。需要有聲版本時，剪輯時再錄旁白。

## 4. 錄影：逐步操作與口白

每一步跑完，畫面下方會出現「（按 Enter 繼續）」，講完再按 Enter。

| # | 畫面上做什麼 | 口白（約略，自己的話講） |
|---|---|---|
| 0 | 開始錄影。輸入 `.\scripts\demo\Start-FKDemo.ps1 -Short`，Enter。出現標題與 6 個章節。 | 「這是一台 Windows 11 測試 VM。等一下會模擬入侵、讓攻擊者把 Security log 清掉，再看 ForensiKit 能不能把證據救回來。」 |
| 1 | Enter →「1. 事前部署」，執行 `Install-FKPreservation`，表格顯示各 log 上限 PreviousMB → TargetMB，等 vault 首次備份完成。 | 「平時先部署好。Security log 預設只有 20 MB，這裡加大到 512 MB；另外建立只有 SYSTEM 能寫入的 vault，排程每小時把 log 備份進去。」 |
| 2 | Enter →「2. 事發」，顯示時段起點。Enter → 執行 S1、S2、S4（S1 約 40 秒）。 | 「現在入侵開始：先暴力破解登入，失敗 6 次後成功；接著建立後門帳號 fk_backdoor 加入 Administrators；再建排程 fk_updater 做持久化。全部只用 Windows 內建指令模擬。」 |
| 3 | Enter → 表格列出 4625、4720、4732、4698。 | 「此時 Security log 裡看得到這些攻擊事件：登入失敗、建帳號、加群組、建排程。」 |
| 4 | Enter → 觸發一次 vault 備份，等完成。 | 「實際部署是每小時自動備份；為了 Demo，這裡手動觸發一次。」 |
| 5 | Enter → S6 執行 `wevtutil cl Security`，表格只剩 1102，最後一行「剩下的攻擊事件：0 筆」。 | 「攻擊者最後把 Security log 清掉。現在的 log 只剩一筆『稽核記錄已清除』，攻擊事件一筆都不剩。」 |
| 6 | Enter → 顯示時段終點。 | （不用講，直接 Enter） |
| 7 | Enter →「3. 一鍵匯出」，GUI 開啟。依主控台上列出的值填：案號 `DEMO-2026-001`、操作者、**開始時間**（預設是 7 天前，改成主控台上的起點）、**結束時間**（改成主控台上的終點）、輸出位置 `C:\FK-Demo\out`、密碼兩次 → 按「開始匯出」。約 30 秒後顯示「匯出完成」與大字 manifest SHA-256。 | 「資訊室人員事發時只做這件事：填案號、選時段、設密碼，按一個按鈕。」完成後：「這串 SHA-256 要抄到紙本監管鏈表單上，之後用來驗證證據沒被改過。」 |
| 8 | 關掉 GUI（或移到旁邊），回主控台按 Enter → 列出 `.fkpkg`，輸入密碼。 | 「證據包是加密的單一檔案，密碼另外交給接收方。」 |
| 9 | Enter →「4. 接收方」，顯示 `.fkpkg` 雜湊並解密。 | 「現在換成資安廠商或檢調的角度：收到檔案、用密碼解開；檔案被改過或密碼錯就會被拒絕。」 |
| 10 | Enter → 現行 log 匯出的 Security.evtx：只有 1102 等清除後的事件。 | 「從現行 log 匯出的 Security，攻擊事件已經不見了。」 |
| 11 | Enter → **vault 取回的攻擊事件表**：4625×6、4720、4732、4698，最後一行比較「vault：N 筆／現行 log：0 筆」。 | **（重點，停 3 秒）**「但 vault 備份裡，同一時段的暴力破解、後門帳號、持久化排程全部都在。log 被清掉，證據沒有消失。」 |
| 12 | Enter →「5. 完整性驗證」，`Test-FKPackage` 顯示 `IsValid : True`。 | 「接收方要能確認內容和現場匯出時一模一樣。依 manifest 重算每個檔案的 SHA-256，全部一致。」 |
| 13 | Enter → 用 `Get-FileHash` 與 `certutil` 獨立重算，manifest 雜湊與監管鏈表單上的值相同。 | 「不必相信我們的工具：用 Windows 內建的 certutil 算出來的值，跟剛才 GUI 顯示、表單上寫的一樣。」 |
| 14 | Enter → 竄改複本中 Security.evtx 的 1 個位元組，`IsValid : False`、`Mismatched : evtx/live/Security.evtx`。 | 「如果有人改了 1 個位元組，驗證會直接指出是哪一個檔案。」 |
| 15 | Enter →「6. 結果摘要」表格。 | 「總結：匯出不到 1 分鐘；log 清除後現行 log 0 筆、vault 取回 N 筆；雜湊全部一致，竄改可被指出。」 |
| 16 | Enter → 紅字「Demo 結束」。停止錄影。 | — |

**注意**

- 第 7 步 GUI 的結束時間**一定要改**：GUI 預設是開窗當下這一分鐘，S6 若發生在同一分鐘就會被排除在時段外。主控台列的終點是「下一分鐘」，GUI 允許比現在晚 5 分鐘以內。
- 輸出位置一定要是 `C:\FK-Demo\out`（GUI 預設是桌面），否則第 8 步找不到證據包。
- 口白中的 N 以畫面上的數字為準（S2 建帳號時 4732 可能不只一筆）。

## 5. 剪輯

1. 只加速等待片段：vault 備份等待（第 1、4 步）、S1（第 2 步）、GUI 填表與匯出進度（第 7 步）。加速處畫面角落標「×2」「×4」。
2. 不剪掉、不改動任何結果畫面（表格、雜湊、`IsValid`、竄改結果）；這是蒐證工具的 Demo，影片本身也要經得起「有沒有動過手腳」的質疑。
3. 第 11 步（vault 取回）與第 14 步（竄改）可以加放大框或字卡標重點。
4. 輸出 1080p MP4，確認總長 ≤ 5:00。
5. 影片**不放 repo**：上傳雲端硬碟，連結貼在 T16 Issue（TASKS.md T16）。簡報裡嵌入本機檔案，不要依賴網路串流。

## 6. 錄完之後與 live demo 當天

- **錄完**：Security log 已被清除、建了 fk_ 帳號，必須還原快照才能重錄：
  ```powershell
  & "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe" controlvm FK-Win11 poweroff
  & "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe" snapshot FK-Win11 restore demo-ready
  ```
  重錄就從第 3 節第 4 步再來（包括重新複製腳本）。
- **證據包只留在 VM 內**（`C:\FK-Demo`），不要複製到主機或 commit（AGENTS.md 硬性規則 6）。
- **live demo 當天**：流程與影片完全相同。建議在定案後重拍 `demo-ready`，讓快照內就有新版腳本，現場少一個步驟。上台前：還原快照 → 開機 → 對時 → `Clear-Host`，停在第 4 節第 0 步。
  - 限時很緊時：上台前先在 VM 跑 `Install-FKPreservation`，等 `C:\ProgramData\ForensiKit\vault\Security` 出現 `.evtx` 後再上台；Demo 時第 1 步照樣執行（重複安裝只會再確認一次設定與備份），講解「這是平時就做好的」並快速帶過。
  - 現場任何一步出錯：不要現場除錯，直接切換播放備援影片。

## 7. 出狀況時

| 症狀 | 處理 |
|---|---|
| 「等待 vault 備份完成」一直不動（超過 2 分鐘） | VM 在背景跑 Windows Update 或被排到 E-core。停止錄影，關機、還原 `demo-ready`，VM 視窗放前景再來。 |
| GUI 按「開始匯出」跳出錯誤訊息 | 依訊息改：時段（開始要早於結束、結束不能晚於現在 5 分鐘以上）、輸出位置不存在、密碼少於 8 字或兩次不一致。 |
| 第 8 步「找不到這次產生的 .fkpkg」 | GUI 的輸出位置不是 `C:\FK-Demo\out`，或勾了「不加密」。還原快照重錄。 |
| 主控台與 GUI 時間對不上 | 錄影前沒對時。還原快照，先 `w32tm /resync /force` 再錄。 |
| 腳本顯示「Demo 中斷」 | 記下紅字訊息，還原快照重錄；訊息看不懂就截圖貼到 T16 Issue。 |
