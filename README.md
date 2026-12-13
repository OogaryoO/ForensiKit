# ForensiKit

[![CI](https://github.com/OogaryoO/ForensiKit/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/OogaryoO/ForensiKit/actions/workflows/ci.yml)

預先部署於 Windows 端點的數位鑑識保全工具：事發時由資訊室人員**一鍵匯出指定時段**的事件與執行紀錄，並附 SHA-256 雜湊與監管鏈紀錄，供資安廠商或檢調使用。

> 臺大資安課程期末 PoC（第二組）。僅支援 Windows 10/11，以 Windows 內建的 PowerShell 5.1 實作，不需安裝任何第三方程式。

## 解決什麼問題

醫院、學校、中小企業的主機疑似遭入侵時，資訊室人員通常不是鑑識專家，常見的狀況是：

- 不知道要收哪些紀錄，只好把整個 `winevt\Logs` 複製走，或乾脆重灌，證據就此消失。
- Security log 預設只有 20 MB，幾天就被覆寫；攻擊者也常用 `wevtutil cl Security` 清除紀錄。
- 收集過程沒有雜湊與監管鏈紀錄，證據交給廠商或檢調時無法證明沒被動過。

ForensiKit 在平時先把紀錄保全好，事發時用 3 個步驟匯出一份「只含指定時段、可驗證、已加密」的證據包。

## 功能

| 功能 | 說明 |
|---|---|
| 常駐保全 | 加大事件記錄上限；以 SYSTEM 排程每小時把事件記錄增量備份到受 ACL 保護的 vault，**log 被清除後仍能從 vault 取回** |
| 時段裁切 | 以 `wevtutil epl` 的 XPath 時間條件匯出指定時段，保留原生 EVTX 格式（live 與 vault 各一份） |
| Artifact 收集 | Prefetch、排程工作、服務、自啟項、行程、網路連線、DNS 快取共 7 種，可執行檔附 SHA-256 |
| 完整性與監管鏈 | `manifest.json` 列出每個檔案的 SHA-256；`action_log.jsonl` 記錄工具的每個動作；`chain_of_custody.txt` 供交接簽名 |
| 驗證工具 | `Test-FKPackage` 重算雜湊，指出被竄改、遺失或多出的檔案 |
| 加密打包 | AES-256-CBC ＋ PBKDF2-HMAC-SHA256（200,000 次）＋ HMAC-SHA256，串流加密，磁碟上不留未加密的暫存檔 |
| GUI ＋ CLI | WinForms 一鍵蒐證視窗（以台灣時間輸入、自動選隨身碟）；也可用 PowerShell 指令操作 |

## 運作流程

```
平時（部署一次）                          事發時（值班人員）
─────────────────────────                ─────────────────────────────────────────
Install-FKPreservation                    拔網路線、不關機
 ├ 加大 log 上限（Security 512 MB）        │
 ├ 建立 vault（SYSTEM 完全控制）            ▼
 └ 排程 \ForensiKit\VaultBackup ──每小時──▶ vault 中的 EVTX 備份
                                           │
                                           ▼
                        雙擊 gui\ForensiKit.cmd → 填案號／時段／密碼 → 開始匯出
                                           │
                                           ▼
            FK_<案號>_<電腦>_<時間>.fkpkg（加密證據包）＋ 畫面上的 manifest SHA-256
                                           │
                                           ▼
                    交付廠商或檢調 → Unprotect-FKPackage 解密 → Test-FKPackage 驗證
```

## 系統需求

- Windows 10 或 11（PowerShell 5.1 為內建）
- 系統管理員權限（保全與蒐證都需要；GUI 會自動以 UAC 要求提升）
- 建議預先安裝 [Sysmon](https://learn.microsoft.com/sysinternals/downloads/sysmon) 並開啟「程序建立含命令列」稽核，收集到的紀錄會更完整；沒有 Sysmon 時該 channel 會標示為 `Skipped`，不影響其他項目
- 只跑單元測試時另需 Pester 5 與 PSScriptAnalyzer（見[開發與測試](#開發與測試)）

> ⚠️ **請先在測試用 VM 中試用。** 安裝常駐保全會修改事件記錄上限並註冊 SYSTEM 排程。VM 建置步驟見 [`docs/VM_SETUP.md`](docs/VM_SETUP.md)。只想看介面，可以用不需要管理員權限的 [DEMO 模式](#demo-模式不蒐證)。

## 快速開始

### 1. 取得程式碼

```powershell
git clone https://github.com/OogaryoO/ForensiKit.git
cd ForensiKit
```

若是下載 zip，解壓縮後先解除封鎖，否則 PowerShell 會拒絕載入：

```powershell
Get-ChildItem -Recurse -File | Unblock-File
```

以下指令都在**以系統管理員身分執行**的 Windows PowerShell 中、repo 根目錄下執行：

```powershell
Set-ExecutionPolicy -Scope Process Bypass   # 只影響目前這個視窗
Import-Module .\src\ForensiKit -Force
```

### 2. 平時：部署常駐保全（每台端點做一次）

```powershell
Install-FKPreservation          # 加大 log 上限、建立 vault、註冊排程並立即備份一次
Get-FKPreservationStatus        # 確認排程已註冊、最後備份時間與 vault 大小
```

安裝內容：模組與設定複製到 `C:\ProgramData\ForensiKit\`，vault 位於 `C:\ProgramData\ForensiKit\vault\`，排程工作為 `\ForensiKit\VaultBackup`。可以重複執行。

### 3. 事發時：匯出證據包

**方法 A：GUI（給值班人員）**

雙擊 [`gui\ForensiKit.cmd`](gui/ForensiKit.cmd)，在視窗中：

1. 填入案號與操作者，確認時段（預設最近 7 天，以台灣時間輸入）與輸出位置（自動優先選隨身碟）。
2. 輸入並確認證據包密碼（不建議勾選「不加密」）。
3. 按「開始匯出」。完成後畫面會以大字顯示 manifest SHA-256，請抄寫到 `chain_of_custody.txt` 的紙本或交接紀錄上。

**方法 B：CLI**

```powershell
$end   = [datetime]::UtcNow
$start = $end.AddHours(-24)                      # 時間一律用 UTC
$pw    = Read-Host -AsSecureString '證據包密碼'

$r = Invoke-ForensiKit -CaseId '2026-001' -Operator '王小明' `
        -StartUtc $start -EndUtc $end -OutputRoot 'E:\' -Password $pw

$r.Status            # OK／Partial／Failed
$r.PackagePath       # E:\FK_2026-001_<電腦名稱>_<時間>.fkpkg
$r.ManifestSha256    # 抄寫到監管鏈表單
$r.Results | Format-Table   # 每個 channel 與 artifact 的結果
```

不加密時把 `-Password $pw` 換成 `-NoEncrypt`。單一項目失敗不會中斷流程，整體會標示 `Partial`，並照樣產出 manifest。

> 加密成功後，明文證據包資料夾 `FK_..._<時間>\` 仍會保留在輸出位置，請依單位規定決定是否刪除。密碼請用另一個管道交給接收方。

### 4. 接收方：解密並驗證

```powershell
Import-Module .\src\ForensiKit -Force
$pw  = Read-Host -AsSecureString '證據包密碼'
$pkg = Unprotect-FKPackage -Path 'E:\FK_2026-001_PC01_20261121T020304Z.fkpkg' -Password $pw -Destination 'D:\Cases'

Test-FKPackage -PackageRoot $pkg.PackageRoot
# IsValid = True 表示所有檔案的 SHA-256 都與 manifest 一致；
# 否則 Mismatched／Missing／Extra 會列出有問題的檔案
```

密碼錯誤或 `.fkpkg` 被竄改時，`Unprotect-FKPackage` 會先以 HMAC 偵測並報錯，不會輸出任何檔案。解密後的 `.evtx` 可直接用事件檢視器或 `Get-WinEvent -Path` 開啟。

### 5. 移除

```powershell
Uninstall-FKPreservation -KeepVault   # 移除排程與安裝目錄，保留 vault 中的備份
Uninstall-FKPreservation              # 連同 vault 一起刪除
```

為避免尚未匯出的事件被覆寫，移除時**不會**把 log 上限改回原值。

## DEMO 模式（不蒐證）

只想看 GUI 操作流程時，可以在任何電腦上用 DEMO 模式開啟。不需要管理員權限，也不會讀取或寫入任何紀錄，畫面上顯示的是假的結果（有紅色警示）：

```powershell
$env:FK_GUI_DEMO = '1'
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\gui\ForensiKit.Gui.ps1
```

## 證據包結構

```
FK_<CaseId>_<ComputerName>_<yyyyMMddTHHmmssZ>/
├─ manifest.json            # 所有檔案的 SHA-256、大小、來源與收集函式
├─ action_log.jsonl         # 工具自身每一個動作（含完整的 wevtutil 命令列）
├─ chain_of_custody.txt     # 監管鏈表單：案號、操作者、時段（UTC 與 +08:00）、manifest 雜湊、交接簽名欄
├─ evtx/
│  ├─ live/<Channel>.evtx              # 從現行 log 依時段匯出（channel 名稱中的 / 改為 %4）
│  └─ vault/<Channel>/<備份時間>.evtx  # 從 vault 依時段匯出（log 被清除時從這裡取回）
└─ artifacts/
   ├─ prefetch/*.pf
   ├─ scheduled_tasks.json
   ├─ services.json
   ├─ autoruns.json
   ├─ processes.json
   ├─ network_connections.json
   └─ dns_cache.json
```

加密後成為單一檔案 `FK_..._<時間>.fkpkg`。各檔案格式與 `.fkpkg` 的位元組結構見 [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) 第 4 節。

預設收集的 channel：`Security`、`System`、`Application`、Sysmon、PowerShell、TaskScheduler、TerminalServices-LocalSessionManager。可在 [`src/ForensiKit/config/default-profile.json`](src/ForensiKit/config/default-profile.json) 調整，或以 `Install-FKPreservation -ConfigPath <檔案>` 指定自己的設定。

## 安全設計

- **證據不被一般使用者竄改**：vault 只有 SYSTEM 可寫、Administrators 唯讀；安裝目錄只允許 SYSTEM 與 Administrators 寫入，避免有人改掉以 SYSTEM 執行的備份腳本。
- **可驗證的完整性**：每個檔案都有 SHA-256；manifest 自身的雜湊寫在 `chain_of_custody.txt`、顯示在 GUI 上供操作者抄寫到紙本。只改檔案或連 manifest 一起改，`Test-FKPackage` 都會發現；連表單也改的話，與紙本抄寫的雜湊比對即可發現。
- **加密**：PBKDF2-HMAC-SHA256（每次隨機 salt）推導金鑰，AES-256-CBC 加密，HMAC-SHA256 以固定時間比較、解密前先驗證（encrypt-then-MAC）。
- **解密不會寫到目的地以外**：拒絕含 `..`、絕對路徑、磁碟代號、NTFS 替代資料流等路徑，全部驗證成功才輸出。
- **不經 shell**：外部程式（`wevtutil` 等）一律以參數陣列直接呼叫，不經 `cmd.exe`，也不使用 `Invoke-Expression`；案號中的檔名不允許字元會被替換。
- **不留密碼**：密碼只以 `SecureString` 傳遞，轉成位元組後立即清除 BSTR；repo 中沒有任何金鑰或密碼。

## 指令一覽

| 指令 | 用途 |
|---|---|
| `Install-FKPreservation` / `Uninstall-FKPreservation` / `Get-FKPreservationStatus` | 部署、移除、查詢常駐保全 |
| `Invoke-ForensiKit` | 一鍵蒐證主流程（GUI 背後呼叫的也是它） |
| `Start-ForensiKitGui` | 開啟 GUI |
| `Export-FKEventLog` | 依時段匯出事件記錄（live 與 vault） |
| `Get-FKArtifact` | 收集 7 種 artifact |
| `New-FKManifest` / `Test-FKPackage` | 產生 manifest 與監管鏈表單／驗證證據包 |
| `Protect-FKPackage` / `Unprotect-FKPackage` | 加密／解密證據包 |
| `Get-FKConfig` / `Write-FKAction` | 讀取設定／寫入 action log |

每個指令都有說明與範例：`Get-Help Invoke-ForensiKit -Full`。參數與回傳格式的正式定義見 [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) 第 7 節。

## 開發與測試

```powershell
Install-Module Pester -RequiredVersion 5.7.1 -Scope CurrentUser -Force -SkipPublisherCheck
Install-Module PSScriptAnalyzer -Scope CurrentUser -Force

Invoke-Pester ./tests/unit                                         # 單元測試（以 Mock 取代系統呼叫）
Invoke-ScriptAnalyzer -Path ./src -Recurse -Severity Warning,Error   # 靜態檢查（CI 另外也檢查 ./gui）
```

GitHub Actions 會在每次 push 與 PR 時，於 `windows-latest` 的 Windows PowerShell 5.1 上執行以上兩項。

端到端測試（攻擊模擬 S1–S7 與預期事件）見 [`tests/e2e/README.md`](tests/e2e/README.md)。**這些腳本只能在測試 VM 中執行**，腳本會檢查 VM 標記檔，找不到就拒絕執行。

## 專案結構

```
ForensiKit/
├─ src/ForensiKit/
│  ├─ ForensiKit.psd1 / .psm1     # 模組
│  ├─ Public/                     # 公開指令，一個檔案一個函式
│  ├─ Private/                    # 內部函式（action log、vault 備份、GUI 表單…）
│  └─ config/default-profile.json # 預設設定
├─ gui/                           # ForensiKit.cmd（雙擊啟動）與 GUI 入口腳本
├─ tests/
│  ├─ unit/                       # Pester 單元測試
│  └─ e2e/                        # 攻擊模擬情境與預期事件
├─ scripts/vm/                    # 測試 VM 建置腳本
└─ docs/                          # 計畫、架構契約、測試計畫、市場分析
```

## 限制

- 只支援 Windows 10/11；不支援 Linux、macOS、Windows Server／AD 專屬紀錄。
- 適用於主機仍可開機的情境；不做記憶體擷取、全碟映像、`$MFT`／USN Journal。
- 常駐保全必須在事發**之前**安裝，vault 才會有被清除前的紀錄；未安裝時仍可匯出現行 log，但 vault 部分為 `Skipped`。
- Prefetch 只記錄最後執行時間，因此依 `LastWriteTimeUtc` 篩選；排程、服務、行程等 artifact 是收集當下的快照，不依時段篩選。
- 沒有數位簽章與 RFC 3161 可信時戳，完整性以 SHA-256 ＋ 監管鏈表單為準。

完整範圍與驗收標準見 [`docs/PROJECT_PLAN.md`](docs/PROJECT_PLAN.md)。

## 文件

| 文件 | 內容 |
|---|---|
| [`docs/PROJECT_PLAN.md`](docs/PROJECT_PLAN.md) | 目標、範圍、驗收標準、時程 |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | 介面契約與證據包格式 |
| [`docs/TEST_PLAN.md`](docs/TEST_PLAN.md) | VM 測試、攻擊模擬、驗收量測 |
| [`docs/VM_SETUP.md`](docs/VM_SETUP.md) | 測試 VM 建置步驟 |
| [`docs/MARKET.md`](docs/MARKET.md) | 市場規模、商業模式、與現有方案的定位 |
| [`docs/TASKS.md`](docs/TASKS.md) | 任務拆分、負責人、相依關係 |

## 成員

| 成員 | GitHub | 角色 |
|---|---|---|
| 蔡冠毅 | [@OogaryoO](https://github.com/OogaryoO) | PM ＋ 開發 |
| 郭宥真 | [@YuChenKUO](https://github.com/YuChenKUO) | 主力開發 |
| 王荏甲 | [@wangLJ1015](https://github.com/wangLJ1015) | 測試與 QA |

參與開發請先讀 [`CONTRIBUTING.md`](CONTRIBUTING.md) 與 [`docs/roles/`](docs/roles/) 中自己的角色檔；AI coding agent 請先讀 [`AGENTS.md`](AGENTS.md)（Claude Code 會經由 `CLAUDE.md` 自動載入）。

## 安全提醒

攻擊模擬與蒐證測試**只能在測試用 VM 中執行**。證據包可能含個資，請勿上傳到 repo 或任何雲端服務。
