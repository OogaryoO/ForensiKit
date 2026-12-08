# tests/e2e — 攻擊模擬情境與預期結果（T03）

這個資料夾是 QA（wangLJ1015）為 ForensiKit 準備的端到端測試素材。T12 的 `Invoke-E2E.ps1`
會以這裡的情境腳本產生事件、呼叫 `Invoke-ForensiKit` 匯出證據包，再用 `expected/` 的清單
算出 AC2／AC4／AC5 等驗收指標。

> **安全規則（務必遵守，見 `docs/TEST_PLAN.md` 第 1 節）**
> 這些腳本只能在 ForensiKit 測試 VM 內、以系統管理員身分執行。每支腳本開頭都會檢查
> `C:\FK-TEST-VM.marker`，找不到就拒絕執行。請勿在實體電腦上手動建立該標記檔。

## 目錄結構

```
tests/e2e/
├─ Invoke-E2E.ps1               T12：一鍵跑完整 E2E 並輸出 AC1–AC6 結果表
├─ lib/FKScenario.Common.ps1   共用輔助函式（情境腳本以 dot-source 載入）
├─ lib/FKE2E.Common.ps1        T12 的判定與計算函式（事件比對、AC 計算、Markdown 報表；有單元測試）
├─ scenarios/S1..S7-*.ps1       七個攻擊模擬情境（只用 Windows 內建指令）
├─ expected/S1..S6.json         每個情境的「預期事件」清單（AC4 命中率用）
├─ expected/artifacts.json      artifact 層級的預期（S4／S5）
└─ run/                         執行時產生的時間紀錄與暫存輸出（已 gitignore，不 commit）
```

## 一鍵跑完整 E2E：`Invoke-E2E.ps1`（T12）

在**還原到 `clean-baseline` 的測試 VM** 中，以系統管理員身分開 Windows PowerShell：

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\tests\e2e\Invoke-E2E.ps1 -Scenario All
```

### 流程

| 步驟 | 做什麼 | 為什麼 |
|---|---|---|
| 0 | 檢查 `C:\FK-TEST-VM.marker` 與管理員權限 | 安全護欄：不在 VM 就立刻拒絕，什麼都不做 |
| 1 | `Install-FKPreservation`，等第一次 vault 備份完成 | 常駐保全是 AC5 的前提 |
| 2 | 先跑 **S7**，之後才訂匯出時段起點 `StartUtc`（整秒） | S7 的事件刻意落在時段外，用來驗 AC2 |
| 3 | 依序跑 S1–S5 | 產生要被找到的事件 |
| 4 | 以 `schtasks /run` 觸發一次 vault 備份並等它完成，再跑 **S6** 清除 Security log | 讓 vault 先存到 S1–S4 的事件，才能驗 AC5 |
| 5 | 訂時段終點 `EndUtc`；記錄 `winevt\Logs` 中同一組 channel 的原始大小 | AC3 的「整檔複製」基準 |
| 6 | `Invoke-ForensiKit`（加密；密碼隨機產生、只在記憶體） | 受測主流程 |
| 7 | `Unprotect-FKPackage` 解密 → `Test-FKPackage` → 竄改測試 | AC6 |
| 8 | 讀**解密後**證據包的事件，比對 `expected/` | AC2、AC4、AC5，以接收方實際拿到的內容為準 |
| 9 | 輸出結果表 | 貼到 T13 Issue |
| 10 | 執行 S1、S2、S4 的 `-Cleanup` | 移除 fk_ 帳號、排程、Run 機碼 |

**怎麼判斷 vault 備份「完成」**：不用 `Get-ScheduledTask`（VM 實測時一次要 20 秒，E2E 還曾卡在這一步超過 50 分鐘），
而是看檔案：`vault\Security` 出現檔名時間在觸發之後的備份，**而且** `vault\action_log.jsonl` 中設定的每個 channel
都有觸發之後的 `VaultBackup` 紀錄（`Test-FKE2EVaultBackupComplete`）。等待時每分鐘寫一行進度到 `progress.log`。

> **跑之前**：VM 剛開機時 Defender、Windows Update、OneDrive 安裝會佔滿資源，以 SYSTEM 啟動的備份排程可能慢到
> 半小時以上。建議登入後等工作管理員的 CPU 降下來再執行；主機也要留足夠的記憶體（VM 本身要 4 GB）。
情境之間的順序固定為 **S7 → S1…S5 → S6**，與 `-Scenario` 的輸入順序無關。單一情境失敗不會中斷整體流程，
會在結果表中標示，而且該情境的預期事件全部算未命中。

### 參數

| 參數 | 說明 |
|---|---|
| `-Scenario` | `All`（預設）或其中幾個，例如 `-Scenario S1,S2,S6` |
| `-SkipInstall` | 常駐保全已經裝好時不再安裝（跑 S6 時排程仍必須存在） |
| `-NoCleanup` | 結束後保留情境建立的帳號、排程與機碼，方便手動檢查 |
| `-OutputRoot` | 工作目錄，預設 `tests\e2e\run\e2e-<yyyyMMddTHHmmssZ>` |
| `-VaultTimeoutSec` | 等 vault 備份排程完成的上限秒數，預設 1800（VM 實測時 S6 前的增量備份全程約 23 分鐘；逾時就不跑 S6，AC5 判定失敗） |
| `-Commit` | 寫進結果表的 commit；用 `git archive` 的 zip 放進 VM 時沒有 `.git`，可由呼叫端傳入 |

### 各 AC 怎麼判定

| AC | 判定方式 | 結果 |
|---|---|---|
| AC1 | `Invoke-ForensiKit` 的 `DurationSec` ≤ 600 秒 | 通過時標為 **MANUAL**：「≤ 3 步」要依 SOP 用 GUI 人工量測（`TEST_PLAN.md` 第 5 節第 4 步） |
| AC2 | `evtx/live` 每個事件的 `TimeCreated` 都在 `[StartUtc, EndUtc]`（含兩端，差 1 tick 也算失敗）；且 S7 執行期間的事件 0 筆 | live 一筆事件都沒有也算失敗 |
| AC3 | `evtx/live` 總大小 vs `winevt\Logs` 中**有匯出的同一組 channel** 的原始 `.evtx` 總大小，縮小 ≥ 50% | 原始大小在匯出前一刻量測 |
| AC4 | 對每個成功的情境，以 `expected/Sx.json` 比對「該情境起訖前 2 秒到後 5 秒」內的事件（live＋vault，以 Channel＋RecordId＋時間＋EventId 去重）；命中條件數 ÷ 全部條件數 ≥ 90% | 另外列出 `expected/artifacts.json` 的檢查結果（不計入命中率） |
| AC5 | 跑了 S6 時：vault 中找得到 S1 的 4625（fk_victim）與 S2 的 4720（fk_backdoor） | 同時列出 live 中的筆數（清除後應為 0）與 live 的 1102 筆數 |
| AC6 | 明文與解密後的證據包 `Test-FKPackage` 都通過；解密後 manifest 雜湊等於回傳值；錯誤密碼被拒絕且不輸出檔案；竄改 `.fkpkg` 密文 1 個位元組會被 HMAC 擋下；竄改證據包中隨機 1 個檔案的 1 個位元組，`Test-FKPackage` **只**指出該檔 | 任一項失敗即 FAIL |

`match` 的比對規則：每個「欄位=值」都要在事件的 System 子元素、`EventData/Data[@Name]` 或 `UserData` 的葉節點中
找到**同名欄位**，且欄位值包含該值（不分大小寫）。找不到同名欄位就算不符合，不會退而搜尋整份 XML。

### 輸出

```
tests/e2e/run/e2e-<時間>/
├─ package/        Invoke-ForensiKit 的明文證據包與 .fkpkg
├─ decrypted/      解密後的證據包（AC2／AC4／AC5 以此為準）
├─ tamper/         竄改測試用的複本
├─ progress.log    每一步的 UTC 時間（不經緩衝，從 VM 外也看得到跑到哪）
├─ e2e-result.md   結果表（直接貼到 T13 Issue）
└─ e2e-result.json 完整結果
```

主控台也會印出 AC 結果表。整體結果：任何一項 FAIL 就是 FAIL；否則為 PASS（AC1 的步驟數仍需人工補上）。
全部自動量測項目通過時 exit code 為 0，否則為 1。

> 跑過 S6 之後 Security log 已被清除，**務必把 VM 還原到 `clean-baseline`**。
> `run/` 底下的證據包含 VM 的事件記錄，不得 commit（安全規則第 5 條）。

### 不需要 VM 的部分

判定邏輯在 `lib/FKE2E.Common.ps1`，單元測試是 `tests/unit/E2E.Harness.Tests.ps1`（用假事件與 Mock，不執行任何情境），
CI 會跑。其中一項測試會確認在沒有標記檔的電腦上執行 `Invoke-E2E.ps1` 會立刻被拒絕。

## 情境總覽

| 情境 | 腳本 | 動作（只用內建指令） | 主要預期事件 |
|---|---|---|---|
| S1 | `S1-BruteForceLogon.ps1` | 對 `fk_victim` 連續錯誤密碼、最後一次成功 | Security 4625 ×N、4624（LogonType 3） |
| S2 | `S2-BackdoorAccount.ps1` | 新增 `fk_backdoor` 並加入 Administrators | Security 4720、4732 |
| S3 | `S3-SuspiciousPowerShell.ps1` | `powershell -EncodedCommand`（內容為無害的 whoami） | Security 4688、PowerShell 4104、Sysmon 1 |
| S4 | `S4-Persistence.ps1` | 每分鐘排程工作 ＋ HKCU Run 機碼 | Security 4698、TaskScheduler 106、Sysmon 13 |
| S5 | `S5-ReconAndDns.ps1` | `whoami /all`、`net user`、`ipconfig /all`、`Resolve-DnsName example.com` | Sysmon 1、Sysmon 22 |
| S6 | `S6-ClearSecurityLog.ps1` | `wevtutil cl Security`（破壞性） | Security 1102；vault 仍可取回 → AC5 |
| S7 | `S7-OutOfWindowNoise.ps1` | 時段「開始前」先跑一次 S3 的動作 | 這些事件**不得**出現在 live 匯出 → AC2 |

## 共同介面

每支情境腳本都是：

```powershell
.\scenarios\Sx-Name.ps1            # 執行情境，並把 UTC 起訖寫到 run\Sx.time.json
.\scenarios\Sx-Name.ps1 -Cleanup   # 還原該情境建立的帳號／排程／機碼（無副作用的情境則為 no-op）
```

- **S6** 另有 `-Force`（略過「vault 必須已有 Security 備份」檢查）與標準的 `-Confirm`／`-WhatIf`
  （`SupportsShouldProcess`，`ConfirmImpact = High`），因為清除 log 無法還原。跑完 S6 一定要把 VM
  還原到 `clean-baseline`：VirtualBox 是快照、Hyper-V 是檢查點、Azure 是 OS 磁碟快照，做法見 `docs/VM_SETUP.md`。
- 測試帳號一律以 `fk_` 開頭，密碼在執行時隨機產生、只存在記憶體，**不會**寫入 repo 或主控台。

## `run/<情境>.time.json`

每次執行產生，供 E2E 決定匯出時段：

```json
{
  "scenario": "S1",
  "title": "暴力破解登入",
  "host": "WIN11-TEST",
  "startUtc": "2026-11-20T03:15:02Z",
  "endUtc": "2026-11-20T03:15:48Z",
  "steps": ["建立本機帳號 fk_victim", "以錯誤密碼嘗試 6 次…", "以正確密碼成功登入一次…"],
  "note": "…"
}
```

## 預期事件清單 `expected/Sx.json`

格式為陣列，每筆是一個「至少要出現」的事件條件（沿用 `docs/TASKS.md` 約定，另加 `note`）：

```json
[
  { "channel": "Security", "eventId": 4625, "minCount": 5, "match": "TargetUserName=fk_victim", "note": "…" }
]
```

- `channel`：事件通道名稱。
- `eventId`：事件 ID。
- `minCount`：此條件在匯出時段內至少要命中的事件數。
- `match`：以 `;` 分隔的 `欄位=值` 條件，**全部**都要在事件的 XML／EventData 中（不分大小寫、子字串）找到；
  空字串表示只看數量、不比對欄位。例如 `TargetUserName=fk_victim;LogonType=3` 代表兩個條件都要成立。
  用 SID（如 `TargetSid=S-1-5-32-544`）比對可避免中英文版群組名稱差異。

**AC4 命中率** ＝（命中的條件數 ÷ 全部條件數）。門檻 ≥ 90%（`docs/TEST_PLAN.md` 第 4 節）。

### 為什麼 S7 沒有 `expected/S7.json`
S7 驗證的是 **AC2（時段裁切）**：匯出的每個 live 事件的 `TimeCreated` 都要落在 `[StartUtc, EndUtc]` 內。
這是純時間檢查，不需要「預期要出現的事件」清單——相反地，S7 刻意在時段外製造事件，E2E 只要確認
它們**沒有**出現在 `evtx/live` 即可。因此 S7 只產生 `run/S7.time.json`，不配對 expected 檔。

## artifact 層級預期 `expected/artifacts.json`
事件以外，S4／S5 還要檢查證據包 `artifacts/` 下的 JSON 是否含特定字串（如 `scheduled_tasks.json`
含 `fk_updater`、`dns_cache.json` 含 `example.com`）。schema 見該檔內的 `note`。

## 編碼
`.ps1` 為 UTF-8 with BOM、CRLF（PS 5.1 讀中文需要 BOM）。`.json` 為 UTF-8（無 BOM）；
讀取時請用 `Get-Content -Raw -Encoding UTF8 | ConvertFrom-Json`。
