<#
.SYNOPSIS
    ForensiKit 講師版 Demo：一支腳本依序跑完「事前部署 → 模擬入侵 → 清除 log → 一鍵匯出 → 接收方驗證」，
    每一步都在畫面上說明在做什麼。
.DESCRIPTION
    給錄製 Demo 影片用（TASKS.md T16、T19）。每一步依序顯示：
      1. 這一步做什麼、為什麼（中文說明）
      2. 實際執行的指令（原樣顯示，觀眾可以照著自己重做）
      3. 指令的輸出
    預設每一步結束後暫停，按 Enter 才繼續，方便錄影時講解；-NoPause 一路跑完（排練用）。

    章節：
      1 測試環境
      2 事前部署（平時）：加大 log 上限、vault 定時備份
      3 事發：模擬入侵（S7 → S1、S2、S4 → S6 清除 Security log）
      4 一鍵匯出（GUI；-NoGui 時改用 Invoke-ForensiKit）
      5 接收方檢視：解密、manifest、action log、監管鏈表單、從 vault 取回被清除的事件、時段裁切
      6 完整性驗證：Test-FKPackage、Windows 內建工具獨立重算、竄改測試
      7 限制與工具足跡
      8 結果摘要與收尾

    -Short 是 5 分鐘版（簡報 live demo 與備援影片，見 docs/DEMO.md），只留主線：
      1 事前部署 → 2 模擬入侵並清除 log → 3 一鍵匯出 → 4 從 vault 取回被清除的事件 → 5 完整性驗證 → 6 結果摘要
    省略測試環境、S7 時段外雜訊、證據包結構與 manifest 細節、時段裁切、.fkpkg 竄改、限制與收尾；
    時段起點取「目前這一分鐘」、終點取「下一分鐘」，不必等整分鐘（GUI 允許結束時間比現在晚 5 分鐘內）。

    安全（docs/TEST_PLAN.md 安全規則）：
      - 只能在 ForensiKit 測試 VM（C:\FK-TEST-VM.marker）內以系統管理員身分執行，否則立刻拒絕、不做任何事。
      - 第 3 章的 S6 會清除 Security log。跑完務必把 VM 還原到 clean-baseline。
      - 證據包與 EVTX 只留在 VM 內（docs/VM_SETUP.md）。
.PARAMETER CaseId
    Demo 用的案號。
.PARAMETER Operator
    -NoGui 時寫入證據包的操作者姓名（用 GUI 時在視窗裡填）。
.PARAMETER WorkRoot
    Demo 的工作目錄。底下建立 out（證據包輸出）、recv（接收方解密）、tamper（竄改測試）。
.PARAMETER NoGui
    第 4 章不開 GUI，改在主控台直接呼叫 Invoke-ForensiKit（排練或 GUI 有問題時用）。
.PARAMETER IncludeAllScenarios
    第 3 章另外執行 S3（可疑 PowerShell）與 S5（偵察與 DNS 查詢）。預設只跑 S1、S2、S4，讓影片短一點。
.PARAMETER NoPause
    每一步結束後不暫停（GUI 那一步仍會等你按 Enter）。
.PARAMETER NoCleanup
    結束時不移除情境建立的 fk_ 帳號、排程與 Run 機碼。
.PARAMETER Short
    5 分鐘版（簡報 live demo／備援影片）。不能與 -IncludeAllScenarios 一起用；一律不做收尾（之後直接還原快照）。
.EXAMPLE
    # 簡報 live demo／備援影片（5 分鐘版，步驟見 docs/DEMO.md）
    .\scripts\demo\Start-FKDemo.ps1 -Short
.EXAMPLE
    # VM 還原到 clean-baseline 後，以系統管理員開 Windows PowerShell（字型放大，視窗最大化）
    Set-ExecutionPolicy -Scope Process Bypass
    .\scripts\demo\Start-FKDemo.ps1
.EXAMPLE
    # 排練：不開 GUI、不暫停、跑全部情境
    .\scripts\demo\Start-FKDemo.ps1 -NoGui -NoPause -IncludeAllScenarios
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = '互動式 Demo 腳本，說明文字必須直接顯示在主控台')]
[CmdletBinding()]
param(
    [string]$CaseId = 'DEMO-2026-001',
    [string]$Operator = 'ForensiKit Demo',
    [string]$WorkRoot = 'C:\FK-Demo',
    [switch]$NoGui,
    [switch]$IncludeAllScenarios,
    [switch]$NoPause,
    [switch]$NoCleanup,
    [switch]$Short
)

$ErrorActionPreference = 'Stop'

# ---- 安全護欄：不在測試 VM、不是系統管理員就立刻拒絕（在做任何事之前） ----
$RepoRoot = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
. (Join-Path -Path $RepoRoot -ChildPath 'tests\e2e\lib\FKScenario.Common.ps1')
Assert-FKTestVM
Set-StrictMode -Version 2.0

# ---------------------------------------------------------------------------
# 顯示用輔助函式
# ---------------------------------------------------------------------------

function Format-FKDemoCode {
    <# 把 scriptblock 的原始碼去掉前後空行與共同縮排，供畫面顯示。 #>
    param([Parameter(Mandatory = $true)][scriptblock]$Script)
    $lines = @($Script.ToString() -split "`r?`n")
    $first = 0
    while ($first -lt $lines.Count -and $lines[$first].Trim() -eq '') { $first++ }
    $last = $lines.Count - 1
    while ($last -ge $first -and $lines[$last].Trim() -eq '') { $last-- }
    if ($first -gt $last) { return @() }
    $body = @($lines[$first..$last])
    $indent = (@($body | Where-Object { $_.Trim() -ne '' } | ForEach-Object { $_.Length - $_.TrimStart().Length }) | Measure-Object -Minimum).Minimum
    return @($body | ForEach-Object { if ($_.Length -ge $indent) { $_.Substring($indent) } else { $_.TrimStart() } })
}

function Wait-FKDemoKey {
    <# 暫停到按 Enter；-NoPause 時略過，-Force 時一定等。 #>
    param([string]$Prompt = '（按 Enter 繼續）', [switch]$Force)
    if ($demo.NoPause -and -not $Force) { return }
    Write-Host ''
    $null = Read-Host -Prompt $Prompt
}

function Show-FKDemoChapter {
    <# 章節標題；章號自動遞增（-Short 省略章節時編號仍連續），-Unnumbered 不編號。 #>
    param([Parameter(Mandatory = $true)][string]$Title, [string[]]$Explain = @(), [switch]$Unnumbered)
    if (-not $Unnumbered) {
        $demo.ChapterNo++
        $Title = '{0}. {1}' -f $demo.ChapterNo, $Title
    }
    $bar = '=' * 78
    Write-Host ''
    Write-Host $bar -ForegroundColor Green
    Write-Host ('  {0}' -f $Title) -ForegroundColor Green
    Write-Host $bar -ForegroundColor Green
    foreach ($l in $Explain) { Write-Host ('  {0}' -f $l) -ForegroundColor White }
}

function Invoke-FKDemoStep {
    <#
    .SYNOPSIS
        顯示「說明 → 指令 → 輸出」，然後暫停。
    .DESCRIPTION
        指令以 dot-source 在本函式的範圍執行；需要留給後面步驟的值一律存到 $demo（腳本範圍的 hashtable）。
        輸出經 Out-Host 立即顯示，避免與 Write-Host 的說明文字順序錯亂（PS 5.1 的格式化延遲）。
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [string[]]$Explain = @(),
        [Parameter(Mandatory = $true)][scriptblock]$Script
    )
    Write-Host ''
    Write-Host ('>> {0}' -f $Title) -ForegroundColor Yellow
    foreach ($l in $Explain) { Write-Host ('   {0}' -f $l) -ForegroundColor White }
    Write-Host ''
    Write-Host '   執行的指令：' -ForegroundColor DarkGray
    foreach ($l in (Format-FKDemoCode -Script $Script)) { Write-Host ('     {0}' -f $l) -ForegroundColor Cyan }
    Write-Host ''
    . $Script | Out-Host
    Wait-FKDemoKey
}

# ---------------------------------------------------------------------------
# Demo 指令會呼叫的輔助函式（名稱即用途，畫面上看得懂）
# ---------------------------------------------------------------------------

function ConvertTo-FKDemoUtc {
    <# ISO 8601 字串（…Z）或 [datetime] → Kind = Utc 的 [datetime]。 #>
    param([Parameter(Mandatory = $true)]$Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    return [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, $styles)
}

function Wait-FKDemoNextMinute {
    <# 等到下一個整分鐘，回傳該時刻（本機時間＝台灣時間）。GUI 的時段只到「分」。 #>
    $now = Get-Date
    $target = $now.Date.AddHours($now.Hour).AddMinutes($now.Minute + 1)
    while ((Get-Date) -lt $target) {
        $left = [int][Math]::Ceiling(($target - (Get-Date)).TotalSeconds)
        Write-Host -NoNewline ("`r     等到下一個整分鐘：剩 {0,2} 秒 " -f $left) -ForegroundColor DarkGray
        Start-Sleep -Milliseconds 250
    }
    Write-Host ''
    return $target
}

function Get-FKDemoMinute {
    <# 目前這一分鐘的起點（本機時間＝台灣時間，秒數歸零）；-Next 取下一分鐘。-Short 用，不必等待。 #>
    param([switch]$Next)
    $now = Get-Date
    $m = $now.Date.AddHours($now.Hour).AddMinutes($now.Minute)
    if ($Next) { $m = $m.AddMinutes(1) }
    return $m
}

function Read-FKDemoSharedLine {
    <# 讀取可能正被 SYSTEM 排程寫入的文字檔；不存在或讀不到時回傳空陣列。 #>
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try {
        $fs = New-Object -TypeName System.IO.FileStream -ArgumentList $Path, ([IO.FileMode]::Open), ([IO.FileAccess]::Read), ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try {
            $sr = New-Object -TypeName System.IO.StreamReader -ArgumentList $fs, ([Text.Encoding]::UTF8)
            $text = $sr.ReadToEnd()
        }
        finally { $fs.Dispose() }
    }
    catch { return @() }
    return @($text -split "`r?`n")
}

function Wait-FKDemoVaultBackup {
    <#
        等「SinceUtc 之後開始」的那次 vault 備份處理完所有 channel：
        vault\action_log.jsonl 中，每個設定的 channel 都有 timeUtc ≥ SinceUtc 的 VaultBackup 紀錄。
        不用 Get-ScheduledTask：VM 實測時它一次要 20 秒，還曾卡住（見 tests/e2e/Invoke-E2E.ps1）。
    #>
    param([Parameter(Mandatory = $true)][datetime]$SinceUtc, [int]$TimeoutSec = 900)
    $since = $SinceUtc.ToUniversalTime()
    $since = New-Object -TypeName DateTime -ArgumentList ($since.Ticks - ($since.Ticks % [TimeSpan]::TicksPerSecond)), ([DateTimeKind]::Utc)
    $log = Join-Path -Path $demo.VaultRoot -ChildPath 'action_log.jsonl'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($l in @(Read-FKDemoSharedLine -Path $log)) {
            if ([string]::IsNullOrWhiteSpace($l)) { continue }
            try { $o = ConvertFrom-Json -InputObject $l -ErrorAction Stop } catch { continue }
            if (-not $o.PSObject.Properties['action'] -or [string]$o.action -ne 'VaultBackup') { continue }
            if (-not $o.PSObject.Properties['timeUtc'] -or -not $o.PSObject.Properties['target']) { continue }
            try { $t = ConvertTo-FKDemoUtc -Value $o.timeUtc } catch { continue }
            if ($t -ge $since) { $null = $seen.Add([string]$o.target) }
        }
        $done = @($demo.Channels | Where-Object { $seen.Contains($_) }).Count
        Write-Host -NoNewline ("`r     等待 vault 備份完成：{0}/{1} 個 channel，已等 {2:N0} 秒 " -f $done, @($demo.Channels).Count, $sw.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        if ($done -ge @($demo.Channels).Count) { break }
        if ($sw.Elapsed.TotalSeconds -ge $TimeoutSec) {
            Write-Host ''
            throw ('等了 {0} 秒，vault 備份仍未完成。請檢查排程 \ForensiKit\VaultBackup 與 {1}。' -f $TimeoutSec, $log)
        }
        Start-Sleep -Seconds 3
    }
    Write-Host ''
    Write-Host '     vault 備份完成。' -ForegroundColor DarkGreen
}

function Get-FKDemoEventField {
    <# 取事件 EventData 中第一個有值的欄位（例如 TargetUserName、TaskName）。 #>
    param([Parameter(Mandatory = $true)]$Record, [Parameter(Mandatory = $true)][string[]]$Name)
    $xml = [xml]$Record.ToXml()
    foreach ($n in $Name) {
        $node = $xml.SelectSingleNode(("//*[local-name()='Data'][@Name='{0}']" -f $n))
        if ($null -ne $node -and $node.InnerText) { return $node.InnerText }
    }
    return ''
}

function Get-FKDemoAttackEvent {
    <# 從 .evtx 檔讀出攻擊相關的 Security 事件（4625 登入失敗、4720 建帳號、4732 加入群組、4698 建排程）。 #>
    param([Parameter(Mandatory = $true)][string[]]$Path)
    $xpath = '*[System[(EventID=4625 or EventID=4720 or EventID=4732 or EventID=4698)]]'
    foreach ($p in $Path) {
        Get-WinEvent -Path $p -FilterXPath $xpath -ErrorAction SilentlyContinue
    }
}

function Find-FKDemoPackage {
    <# 找出 Since 之後在 Path 產生的最新 .fkpkg。 #>
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][datetime]$Since)
    $f = @(Get-ChildItem -LiteralPath $Path -Filter '*.fkpkg' -File -ErrorAction SilentlyContinue |
           Where-Object { $_.LastWriteTime -ge $Since } | Sort-Object LastWriteTime)
    if ($f.Count -eq 0) {
        throw ('在 {0} 找不到這次產生的 .fkpkg。請確認 GUI 的輸出位置是 {0}、有設定密碼（沒有勾「不加密」），而且匯出已完成。' -f $Path)
    }
    return $f[-1].FullName
}

function Invoke-FKDemoByteFlip {
    <# 把檔案中指定位置的 1 個位元組做 XOR 0xFF（竄改測試），回傳該位置。 #>
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][long]$Offset)
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        if ($Offset -lt 0) { $Offset = $fs.Length + $Offset }
        $null = $fs.Seek($Offset, [IO.SeekOrigin]::Begin)
        $b = $fs.ReadByte()
        $null = $fs.Seek($Offset, [IO.SeekOrigin]::Begin)
        $fs.WriteByte([byte]($b -bxor 0xFF))
    }
    finally { $fs.Dispose() }
    return $Offset
}

# ---------------------------------------------------------------------------
# 準備（不屬於 Demo 內容）
# ---------------------------------------------------------------------------

Import-Module (Join-Path -Path $RepoRoot -ChildPath 'src\ForensiKit\ForensiKit.psd1') -Force
$fkModule = Get-Module -Name ForensiKit

# 後面步驟共用的值都放在這裡
$demo = @{
    CaseId        = $CaseId
    Operator      = $Operator
    NoPause       = [bool]$NoPause
    Short         = [bool]$Short
    ChapterNo     = 0
    VaultRoot     = [string](& $fkModule { (Get-FKPreservationConfig).preservation.vaultRoot })
    Channels      = @(& $fkModule { @((Get-FKPreservationConfig).channels) | ForEach-Object { [string]$_ } })
    OutDir        = Join-Path -Path $WorkRoot -ChildPath 'out'
    RecvDir       = Join-Path -Path $WorkRoot -ChildPath 'recv'
    TamperDir     = Join-Path -Path $WorkRoot -ChildPath 'tamper'
    ScenarioDir   = Join-Path -Path $RepoRoot -ChildPath 'tests\e2e\scenarios'
    Start         = $null
    End           = $null
    Fkpkg         = $null
    Password      = $null
    Root          = $null
    Manifest      = $null
    Actions       = @()
    LiveAfterClear = $null
    VaultEvents   = @()
    OutOfRange    = @()
    Verify        = $null
    HashCheck     = $null
    TamperResult  = $null
    FkpkgTamperRejected = $null
}
foreach ($d in @($demo.OutDir, $demo.RecvDir, $demo.TamperDir)) { $null = New-Item -ItemType Directory -Path $d -Force }

if ($Short -and $IncludeAllScenarios) { throw '-Short 與 -IncludeAllScenarios 不能一起用（5 分鐘版只跑 S1、S2、S4）。' }
if ($Short) { $NoCleanup = [switch]$true }

$scenarios = @('S1-BruteForceLogon', 'S2-BackdoorAccount', 'S4-Persistence')
if ($IncludeAllScenarios) { $scenarios = @('S1-BruteForceLogon', 'S2-BackdoorAccount', 'S3-SuspiciousPowerShell', 'S4-Persistence', 'S5-ReconAndDns') }

$scenarioInfo = @{
    'S1-BruteForceLogon'      = @('暴力破解登入', '建立本機帳號 fk_victim，用錯誤密碼連線 6 次、最後一次用正確密碼成功。', '預期：Security 4625（登入失敗）×6、4624（LogonType 3）。')
    'S2-BackdoorAccount'      = @('建立後門帳號', '新增帳號 fk_backdoor 並加入 Administrators 群組。', '預期：Security 4720（建立帳號）、4732（加入安全性群組）。')
    'S3-SuspiciousPowerShell' = @('可疑 PowerShell', '用 powershell -EncodedCommand 執行編碼過的指令（內容只是無害的 whoami）。', '預期：Security 4688（含命令列）、PowerShell 4104、Sysmon 1。')
    'S4-Persistence'          = @('持久化', '建立每分鐘執行的排程工作 fk_updater，並寫入 HKCU Run 自啟機碼。', '預期：Security 4698（建立排程）、TaskScheduler 106、Sysmon 13；artifact 中出現 fk_updater。')
    'S5-ReconAndDns'          = @('偵察與 DNS 查詢', '執行 whoami /all、net user、ipconfig /all、Resolve-DnsName example.com。', '預期：Sysmon 1、Sysmon 22；dns_cache.json 含 example.com。')
}

Push-Location -LiteralPath $demo.ScenarioDir
try {

# ===========================================================================
if ($Short) {
Show-FKDemoChapter -Unnumbered -Title 'ForensiKit Demo：log 被清除之後，仍能交出可驗證的證據包' -Explain @(
    '全程在測試 VM 內執行；攻擊只用 Windows 內建指令模擬，帳號一律以 fk_ 開頭。'
    '黃色是步驟、白色是說明、青色是實際執行的指令，之後是指令的輸出。'
    ''
    '  1 事前部署   2 模擬入侵並清除 log   3 一鍵匯出   4 從 vault 取回   5 完整性驗證   6 結果摘要'
)
}
else {
Show-FKDemoChapter -Unnumbered -Title 'ForensiKit Demo：事件發生後，10 分鐘內交出可驗證的證據包' -Explain @(
    '情境：一台 Windows 端點疑似遭入侵，仍可開機、尚未修復。第一時間在現場的是資訊室人員，'
    '不是鑑識人員。ForensiKit 預先部署在端點上，事發時一鍵匯出「指定時段」的事件與執行紀錄，'
    '附上 SHA-256 與監管鏈紀錄，交給資安廠商或檢調。它不取代鑑識，而是把交付前的保全做好。'
    ''
    '本 Demo 全程在測試 VM 內執行；攻擊只用 Windows 內建指令模擬，帳號一律以 fk_ 開頭。'
    '畫面上黃色是步驟、白色是說明、青色是實際執行的指令，之後是指令的輸出。'
    ''
    '  1 測試環境      2 事前部署（平時）   3 模擬入侵並清除 log   4 一鍵匯出'
    '  5 接收方檢視    6 完整性驗證         7 限制與工具足跡       8 結果摘要'
)
}
Wait-FKDemoKey -Prompt '（按 Enter 開始）'

# ===========================================================================
if (-not $Short) {
Show-FKDemoChapter -Title '測試環境'

Invoke-FKDemoStep -Title '確認這是 ForensiKit 測試 VM' -Explain @(
    '標記檔由 VM 建置腳本產生，記錄 OS、時區、Sysmon 版本與設定檔雜湊，讓結果可以重現。'
    '攻擊模擬腳本找不到這個檔案就拒絕執行，避免誤在實體電腦上跑。'
) -Script {
    Get-Content -LiteralPath 'C:\FK-TEST-VM.marker' -Raw -Encoding UTF8 | ConvertFrom-Json | Format-List
    (Get-CimInstance -ClassName Win32_OperatingSystem).Caption
    Get-TimeZone | Format-List Id, BaseUtcOffset
    'PowerShell ' + $PSVersionTable.PSVersion.ToString() + '（Windows 內建，不需另外安裝）'
}
}

# ===========================================================================
Show-FKDemoChapter -Title '事前部署（平時就做好）' -Explain @(
    '問題：Security log 預設上限只有 20 MB，忙碌的主機可能幾小時就把舊事件覆寫掉；'
    '攻擊者也常用 wevtutil cl 直接清除。等到發現入侵，關鍵紀錄往往已經不在了。'
)

if ($Short) {
Invoke-FKDemoStep -Title '安裝常駐保全（一行指令）' -Explain @(
    '(1) 加大事件記錄上限（下表 PreviousMB → TargetMB）'
    '(2) 建立只有 SYSTEM 能寫入的 vault   (3) 註冊 SYSTEM 排程，每小時把 log 增量備份到 vault'
) -Script {
    $demo.InstallSinceUtc = [datetime]::UtcNow
    $r = Install-FKPreservation
    $r.LogSizesApplied | Format-Table Channel, PreviousMB, TargetMB, Status -AutoSize
    'vault：{0}　排程已註冊：{1}　結果：{2}' -f $r.VaultRoot, $r.TaskRegistered, $r.Status
    Wait-FKDemoVaultBackup -SinceUtc $demo.InstallSinceUtc
}
}
else {
Invoke-FKDemoStep -Title '安裝常駐保全' -Explain @(
    'Install-FKPreservation 做三件事：'
    '  (1) 加大各事件記錄的上限（Security 512 MB，其他 128 MB；只加大不縮小）'
    '  (2) 建立 vault：只有 SYSTEM 能寫入，Administrators 唯讀'
    '  (3) 註冊 SYSTEM 排程，每小時把事件記錄「增量」備份到 vault，安裝完成時先備份一次'
) -Script {
    $demo.InstallSinceUtc = [datetime]::UtcNow
    Install-FKPreservation | Format-List
    Wait-FKDemoVaultBackup -SinceUtc $demo.InstallSinceUtc
}

Invoke-FKDemoStep -Title '確認 log 上限、vault 內容與權限' -Explain @(
    '左欄是 channel，MaxMB 是目前上限。vault 中每個 channel 一個資料夾，檔名是備份開始的 UTC 時間。'
) -Script {
    Get-WinEvent -ListLog (Get-FKConfig).channels -ErrorAction SilentlyContinue |
        Format-Table LogName, @{ n = 'MaxMB'; e = { $_.MaximumSizeInBytes / 1MB } }, RecordCount -AutoSize

    Get-ChildItem -LiteralPath $demo.VaultRoot -Recurse -Filter '*.evtx' |
        Format-Table @{ n = 'vault 備份檔'; e = { $_.FullName.Substring($demo.VaultRoot.Length + 1) } }, Length -AutoSize

    (Get-Acl -LiteralPath $demo.VaultRoot).Access |
        Format-Table IdentityReference, FileSystemRights, AccessControlType -AutoSize

    schtasks.exe /query /tn '\ForensiKit\VaultBackup' /fo LIST
}
}

# ===========================================================================
Show-FKDemoChapter -Title '事發：模擬入侵，最後清除 Security log' -Explain @(
    '情境腳本位於 tests\e2e\scenarios，只用 Windows 內建指令產生「看起來像攻擊」的紀錄。'
)

if ($Short) {
Invoke-FKDemoStep -Title '訂下蒐證時段的起點' -Explain @(
    '取「目前這一分鐘」當起點（GUI 的時段只到「分」）。內部一律用 UTC，畫面上顯示台灣時間。'
) -Script {
    $demo.Start = Get-FKDemoMinute
    '蒐證時段起點：{0:yyyy-MM-dd HH:mm}（台灣時間）＝ {1:yyyy-MM-dd HH:mm}Z（UTC）' -f $demo.Start, $demo.Start.ToUniversalTime()
}

Invoke-FKDemoStep -Title 'S1、S2、S4：暴力破解 → 後門帳號 → 持久化' -Explain @(
    'S1 對 fk_victim 用錯誤密碼連線 6 次、最後成功（4625×6、4624）——約 40 秒'
    'S2 新增 fk_backdoor 並加入 Administrators（4720、4732）'
    'S4 建立排程 fk_updater 與 HKCU Run 自啟機碼（4698）'
) -Script {
    .\S1-BruteForceLogon.ps1
    .\S2-BackdoorAccount.ps1
    .\S4-Persistence.ps1
}
}
else {
Invoke-FKDemoStep -Title 'S7：時段開始之前的雜訊' -Explain @(
    '在蒐證時段開始「之前」先跑一次可疑 PowerShell。這些事件不應該出現在證據包裡，'
    '用來驗證 ForensiKit 只匯出指定時段。'
) -Script {
    .\S7-OutOfWindowNoise.ps1
}

Invoke-FKDemoStep -Title '訂下蒐證時段的起點' -Explain @(
    'GUI 的時段只到「分」，所以等到下一個整分鐘當起點，確保 S7 的事件落在時段之外。'
    'ForensiKit 內部一律以 UTC 處理與儲存，只在畫面上顯示台灣時間（+08:00）。'
) -Script {
    $demo.Start = Wait-FKDemoNextMinute
    '蒐證時段起點：{0:yyyy-MM-dd HH:mm}（台灣時間）＝ {1:yyyy-MM-dd HH:mm}Z（UTC）' -f $demo.Start, $demo.Start.ToUniversalTime()
}

foreach ($s in $scenarios) {
    $info = $scenarioInfo[$s]
    $file = '.\{0}.ps1' -f $s
    Invoke-FKDemoStep -Title ('{0}：{1}' -f $s.Substring(0, 2), $info[0]) -Explain @($info[1], $info[2]) -Script ([scriptblock]::Create("& '$file'"))
}
}

Invoke-FKDemoStep -Title '清除之前：攻擊事件確實在 Security log 裡' -Explain @(
    '4625 登入失敗、4720 建立帳號、4732 加入群組、4698 建立排程。'
) -Script {
    Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4625, 4720, 4732, 4698; StartTime = $demo.Start } -ErrorAction SilentlyContinue |
        Sort-Object TimeCreated |
        Format-Table TimeCreated, Id, RecordId, @{ n = '帳號／排程'; e = { Get-FKDemoEventField -Record $_ -Name 'TargetUserName', 'TaskName' } } -AutoSize
}

$backupNote = '換句話說：「最後一次備份之後、log 被清除之前」發生的事件，仍然救不回來（見第 7 章）。'
if ($Short) { $backupNote = '換句話說：「最後一次備份之後、log 被清除之前」發生的事件，仍然救不回來（已知限制）。' }
Invoke-FKDemoStep -Title '觸發一次 vault 備份' -Explain @(
    '實際部署時排程每小時自動備份；Demo 為了節省時間，在清除之前手動觸發一次。'
    $backupNote
) -Script {
    $demo.BackupSinceUtc = [datetime]::UtcNow
    schtasks.exe /run /tn '\ForensiKit\VaultBackup'
    Wait-FKDemoVaultBackup -SinceUtc $demo.BackupSinceUtc
    Get-ChildItem -LiteralPath (Join-Path -Path $demo.VaultRoot -ChildPath 'Security') -Filter '*.evtx' |
        Format-Table Name, Length, LastWriteTime -AutoSize
}

Invoke-FKDemoStep -Title 'S6：攻擊者清除 Security log（反鑑識）' -Explain @(
    '執行 wevtutil cl Security。清除後 Security log 只剩一筆 1102（稽核記錄已清除）'
    '與之後新產生的事件，前面的攻擊事件從現行 log 消失了。'
) -Script {
    .\S6-ClearSecurityLog.ps1 -Confirm:$false

    Get-WinEvent -LogName Security -MaxEvents 10 | Sort-Object RecordId |
        Format-Table TimeCreated, Id, RecordId, @{ n = '摘要'; e = { ($_.Message -split "`r?`n")[0] } } -AutoSize

    $demo.LiveAfterClear = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4625, 4720, 4732, 4698 } -ErrorAction SilentlyContinue).Count
    '現行 Security log 中剩下的攻擊事件：{0} 筆' -f $demo.LiveAfterClear
}

if ($Short) {
Invoke-FKDemoStep -Title '訂下蒐證時段的終點' -Explain @(
    '取「下一分鐘」，確保 S6 的事件都在時段之內（GUI 允許結束時間比現在晚 5 分鐘以內）。'
) -Script {
    $demo.End = Get-FKDemoMinute -Next
    '蒐證時段終點：{0:yyyy-MM-dd HH:mm}（台灣時間）＝ {1:yyyy-MM-dd HH:mm}Z（UTC）' -f $demo.End, $demo.End.ToUniversalTime()
}
}
else {
Invoke-FKDemoStep -Title '訂下蒐證時段的終點' -Explain @(
    '同樣等到下一個整分鐘，確保 S6 的事件都在時段之內。'
) -Script {
    $demo.End = Wait-FKDemoNextMinute
    '蒐證時段終點：{0:yyyy-MM-dd HH:mm}（台灣時間）＝ {1:yyyy-MM-dd HH:mm}Z（UTC）' -f $demo.End, $demo.End.ToUniversalTime()
}
}

# ===========================================================================
Show-FKDemoChapter -Title '一鍵匯出' -Explain @(
    '這是資訊室人員事發時唯一要做的事：選時段、設密碼、按一個按鈕。'
    '匯出內容：7 個事件記錄 channel 的指定時段（現行 log ＋ vault 備份）、Prefetch、排程、服務、'
    '自啟項、行程、網路連線、DNS 快取，以及 manifest（SHA-256）、action log、監管鏈表單。'
)

if ($NoGui) {
    Invoke-FKDemoStep -Title '用指令匯出（Invoke-ForensiKit）' -Explain @(
        'GUI 背後呼叫的就是這個指令。證據包會加密成單一 .fkpkg 檔，密碼請另行交給接收方。'
    ) -Script {
        $demo.Password = Read-Host -AsSecureString -Prompt '設定證據包密碼'
        $r = Invoke-ForensiKit -CaseId $demo.CaseId -Operator $demo.Operator `
            -StartUtc $demo.Start.ToUniversalTime() -EndUtc $demo.End.ToUniversalTime() `
            -OutputRoot $demo.OutDir -Password $demo.Password
        $r | Format-List Status, DurationSec, PackagePath, ManifestSha256
        $demo.Fkpkg = $r.PackagePath
    }
}
else {
    Invoke-FKDemoStep -Title '開啟 ForensiKit GUI' -Explain @(
        '請在視窗中填入：'
        ('  案號      {0}' -f $CaseId)
        '  操作者    你的名字'
        ('  起        {0:yyyy-MM-dd HH:mm}（台灣時間）' -f $demo.Start)
        ('  迄        {0:yyyy-MM-dd HH:mm}（台灣時間）' -f $demo.End)
        ('  輸出位置  {0}（VM 裡沒有隨身碟；實務上會選隨身碟）' -f $demo.OutDir)
        '  密碼      自訂，輸入兩次'
        '（GUI 的開始時間預設是 7 天前、結束時間預設是開窗當下這一分鐘，兩個都要改成上面的值）'
        '按「開始匯出」。完成後畫面會以大字顯示 manifest SHA-256，實務上要抄寫到紙本監管鏈表單。'
    ) -Script {
        $demo.GuiLaunched = Get-Date
        Start-Process -FilePath (Join-Path -Path $RepoRoot -ChildPath 'gui\ForensiKit.cmd')
    }
    Wait-FKDemoKey -Force -Prompt '（GUI 顯示「匯出完成」與 manifest SHA-256 之後，回到這裡按 Enter）'

    Invoke-FKDemoStep -Title '找到產生的加密證據包' -Explain @(
        '證據包是單一 .fkpkg 檔，接收方需要剛才設定的密碼才能打開。'
    ) -Script {
        $demo.Fkpkg = Find-FKDemoPackage -Path $demo.OutDir -Since $demo.GuiLaunched
        Get-Item -LiteralPath $demo.Fkpkg | Format-Table Name, Length, LastWriteTime -AutoSize
        $demo.Password = Read-Host -AsSecureString -Prompt '輸入剛才在 GUI 設定的證據包密碼（接收方解密用）'
    }
}

# ===========================================================================
if ($Short) { Show-FKDemoChapter -Title '接收方：從 vault 取回被清除的事件' }
else { Show-FKDemoChapter -Title '接收方檢視（資安廠商或檢調收到證據包之後）' }

Invoke-FKDemoStep -Title '記錄 .fkpkg 的雜湊並解密' -Explain @(
    '.fkpkg 格式：Deflate 壓縮 → AES-256-CBC 加密，金鑰由密碼經 PBKDF2-HMAC-SHA256（200,000 次）推導，'
    '整個檔案再以 HMAC-SHA256 保護。解密時先驗證 HMAC：密碼錯誤或檔案被改過一律拒絕，'
    '而且不會產生任何檔案。磁碟上從頭到尾不會出現未加密的暫存副本。'
) -Script {
    Get-FileHash -LiteralPath $demo.Fkpkg -Algorithm SHA256 | Format-List Algorithm, Hash
    $demo.Root = (Unprotect-FKPackage -Path $demo.Fkpkg -Password $demo.Password -Destination $demo.RecvDir).PackageRoot
    '解密到：' + $demo.Root
}

if ($Short) {
    # 接收方檢查 manifest 與時段裁切要用到，畫面上不展開（5 分鐘版省略 manifest 細節）
    $demo.Manifest = Get-Content -LiteralPath (Join-Path -Path $demo.Root -ChildPath 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $demo.Actions = @(Get-Content -LiteralPath (Join-Path -Path $demo.Root -ChildPath 'action_log.jsonl') -Encoding UTF8 |
        Where-Object { $_.Trim() } | ForEach-Object { ConvertFrom-Json -InputObject $_ })
}
else {
Invoke-FKDemoStep -Title '證據包結構' -Explain @(
    'evtx\live：現行 log 依時段匯出；evtx\vault：vault 備份依時段匯出；artifacts：其他執行痕跡。'
) -Script {
    Get-ChildItem -LiteralPath $demo.Root -Recurse -File |
        Group-Object { $_.DirectoryName.Substring($demo.Root.Length).TrimStart('\') } |
        Sort-Object Name |
        Format-Table @{ n = '資料夾'; e = { if ($_.Name) { $_.Name } else { '（根目錄）' } } }, Count,
                     @{ n = '檔案（最多列 4 個）'; e = { ($_.Group | Select-Object -First 4 -ExpandProperty Name) -join ', ' } } -AutoSize
}

Invoke-FKDemoStep -Title 'manifest.json：案件、主機、時段與每個檔案的 SHA-256' -Explain @(
    '證據包內每個檔案都列在 manifest，附 SHA-256、大小、來源與收集它的函式。'
    'manifest 本身的 SHA-256 寫在監管鏈表單上（並顯示在 GUI）。下表省略 Prefetch，雜湊只顯示前 16 碼。'
) -Script {
    $demo.Manifest = Get-Content -LiteralPath (Join-Path -Path $demo.Root -ChildPath 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $demo.Manifest.case | Format-List
    $demo.Manifest.host | Format-List
    $demo.Manifest.timeRange | Format-List
    '共 {0} 個檔案' -f @($demo.Manifest.files).Count
    $demo.Manifest.files | Where-Object { $_.path -notlike 'artifacts/prefetch/*' } |
        Format-Table path, size, @{ n = 'sha256'; e = { if ($_.sha256) { $_.sha256.Substring(0, 16) + '…' } else { '（無）' } } }, collector -AutoSize
}

Invoke-FKDemoStep -Title 'action_log.jsonl：工具做過的每一個動作' -Explain @(
    '每一筆是 UTC 時間、動作、對象、實際執行的指令或說明、結果。這是監管鏈的一部分，'
    '說明證據是怎麼取得的；它本身也列在 manifest 裡，事後無法悄悄修改。'
) -Script {
    $demo.Actions = @(Get-Content -LiteralPath (Join-Path -Path $demo.Root -ChildPath 'action_log.jsonl') -Encoding UTF8 |
        Where-Object { $_.Trim() } | ForEach-Object { ConvertFrom-Json -InputObject $_ })
    $demo.Actions | Format-Table timeUtc, action, target, status,
        @{ n = 'detail'; e = { $d = [string]$_.detail; if ($d.Length -gt 60) { $d.Substring(0, 60) + '…' } else { $d } } } -AutoSize
}

Invoke-FKDemoStep -Title 'chain_of_custody.txt：監管鏈表單' -Explain @(
    '案號、操作者、時段、manifest SHA-256，以及每次移交時要填寫的空白欄位（列印後簽名）。'
) -Script {
    Get-Content -LiteralPath (Join-Path -Path $demo.Root -ChildPath 'chain_of_custody.txt') -Encoding UTF8
}
}

Invoke-FKDemoStep -Title '現行 log 匯出：攻擊事件已經被清掉' -Explain @(
    'evtx\live\Security.evtx 是從「現在的」Security log 依時段匯出的，只看得到清除之後的事件。'
) -Script {
    Get-WinEvent -Path (Join-Path -Path $demo.Root -ChildPath 'evtx\live\Security.evtx') -ErrorAction SilentlyContinue |
        Group-Object Id | Sort-Object { [int]$_.Name } | Format-Table @{ n = 'EventId'; e = { $_.Name } }, Count -AutoSize
}

Invoke-FKDemoStep -Title '從 vault 取回被清除的攻擊事件（本 Demo 的重點）' -Explain @(
    'evtx\vault\Security 是清除之前的 vault 備份中、同一時段的事件。'
    '暴力破解（4625）、後門帳號（4720、4732）、持久化排程（4698）都還在。'
    '相鄰兩份備份有 5 分鐘重疊，所以用 RecordId 去重。'
) -Script {
    $files = @(Get-ChildItem -LiteralPath (Join-Path -Path $demo.Root -ChildPath 'evtx\vault\Security') -Filter '*.evtx' | ForEach-Object { $_.FullName })
    $demo.VaultEvents = @(Get-FKDemoAttackEvent -Path $files | Sort-Object RecordId -Unique | Sort-Object TimeCreated)
    $demo.VaultEvents |
        Format-Table TimeCreated, Id, RecordId, @{ n = '帳號／排程'; e = { Get-FKDemoEventField -Record $_ -Name 'TargetUserName', 'TaskName' } } -AutoSize
    '從 vault 取回的攻擊事件：{0} 筆（現行 Security log 中：{1} 筆）' -f $demo.VaultEvents.Count, $demo.LiveAfterClear
}

if (-not $Short) {
Invoke-FKDemoStep -Title '時段裁切：每一筆事件都在指定時段內' -Explain @(
    '逐筆檢查證據包中所有 .evtx 的事件時間。S7 的雜訊發生在時段起點之前，不應該出現。'
) -Script {
    $from = ConvertTo-FKDemoUtc -Value $demo.Manifest.timeRange.startUtc
    $to   = ConvertTo-FKDemoUtc -Value $demo.Manifest.timeRange.endUtc
    $demo.OutOfRange = foreach ($part in 'live', 'vault') {
        $ev = @(Get-ChildItem -LiteralPath (Join-Path -Path $demo.Root -ChildPath "evtx\$part") -Recurse -Filter '*.evtx' |
                ForEach-Object { Get-WinEvent -Path $_.FullName -ErrorAction SilentlyContinue })
        $out = @($ev | Where-Object { $t = $_.TimeCreated.ToUniversalTime(); $t -lt $from -or $t -gt $to })
        [pscustomobject]@{ 來源 = "evtx\$part"; 事件數 = $ev.Count; 時段外 = $out.Count }
    }
    $demo.OutOfRange | Format-Table -AutoSize
    $s7 = Get-Content -LiteralPath (Join-Path -Path $RepoRoot -ChildPath 'tests\e2e\run\S7.time.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    'S7 雜訊發生於 {0} ～ {1}（UTC），在時段起點 {2:yyyy-MM-ddTHH:mm:ssZ} 之前' -f $s7.startUtc, $s7.endUtc, $from
}

Invoke-FKDemoStep -Title 'artifact：持久化的痕跡也被收進來' -Explain @(
    '事件以外，排程清單與自啟項清單中也找得到 S4 建立的 fk_updater。'
) -Script {
    Select-String -Path (Join-Path -Path $demo.Root -ChildPath 'artifacts\scheduled_tasks.json'),
                        (Join-Path -Path $demo.Root -ChildPath 'artifacts\autoruns.json') -Pattern 'fk_updater' -SimpleMatch |
        Select-Object -First 6 | Format-Table Filename, LineNumber, @{ n = '內容'; e = { $_.Line.Trim() } } -AutoSize
}
}

# ===========================================================================
Show-FKDemoChapter -Title '完整性驗證' -Explain @(
    '接收方要能確認：證據包內容與現場匯出時完全相同，而且不必信任 ForensiKit 本身。'
)

Invoke-FKDemoStep -Title '用 ForensiKit 的驗證工具' -Explain @(
    'Test-FKPackage 依 manifest 重算每個檔案的 SHA-256，回報不一致、遺失與多出的檔案；'
    '也比對監管鏈表單上的 manifest 雜湊（防止「檔案與 manifest 一起被改」）。'
) -Script {
    $demo.Verify = Test-FKPackage -PackageRoot $demo.Root
    $demo.Verify | Format-List IsValid, Mismatched, Missing, Extra
}

Invoke-FKDemoStep -Title '不經過 ForensiKit，用 Windows 內建工具獨立重算' -Explain @(
    '用 Get-FileHash 逐一重算 manifest 中所有檔案；再用 certutil 算 manifest.json 本身，'
    '與監管鏈表單（以及 GUI 顯示）上的值比對。'
) -Script {
    $rows = foreach ($f in $demo.Manifest.files) {
        $h = (Get-FileHash -LiteralPath (Join-Path -Path $demo.Root -ChildPath $f.path) -Algorithm SHA256).Hash
        [pscustomobject]@{ path = $f.path; 一致 = ($h -eq $f.sha256) }
    }
    $demo.HashCheck = $rows
    '重算 {0} 個檔案：一致 {1}、不一致 {2}' -f @($rows).Count, @($rows | Where-Object { $_.一致 }).Count, @($rows | Where-Object { -not $_.一致 }).Count

    certutil.exe -hashfile (Join-Path -Path $demo.Root -ChildPath 'manifest.json') SHA256
    Select-String -Path (Join-Path -Path $demo.Root -ChildPath 'chain_of_custody.txt') -Pattern '[0-9a-fA-F]{64}' |
        ForEach-Object { '監管鏈表單上的值：' + $_.Matches[0].Value }
}

Invoke-FKDemoStep -Title '竄改測試：把證據包複本中 Security.evtx 的 1 個位元組改掉' -Explain @(
    '在複本上操作，原本的證據包不動。驗證工具應該只指出被改的那一個檔案。'
) -Script {
    $copy = Join-Path -Path $demo.TamperDir -ChildPath (Split-Path -Path $demo.Root -Leaf)
    Copy-Item -LiteralPath $demo.Root -Destination $copy -Recurse
    $target = Join-Path -Path $copy -ChildPath 'evtx\live\Security.evtx'
    $offset = Invoke-FKDemoByteFlip -Path $target -Offset -100
    '已修改 evtx\live\Security.evtx 第 {0} 個位元組' -f $offset
    $demo.TamperResult = Test-FKPackage -PackageRoot $copy
    $demo.TamperResult | Format-List IsValid, Mismatched, Missing, Extra
}

if (-not $Short) {
Invoke-FKDemoStep -Title '竄改測試：加密檔 .fkpkg 被改 1 個位元組' -Explain @(
    '解密前先驗證 HMAC，被改過的加密檔會被拒絕，而且不會在目的地產生任何檔案。'
) -Script {
    $bad = Join-Path -Path $demo.TamperDir -ChildPath ('tampered-' + (Split-Path -Path $demo.Fkpkg -Leaf))
    Copy-Item -LiteralPath $demo.Fkpkg -Destination $bad
    $null = Invoke-FKDemoByteFlip -Path $bad -Offset 200
    $dest = Join-Path -Path $demo.TamperDir -ChildPath 'should-not-exist'
    try {
        $null = Unprotect-FKPackage -Path $bad -Password $demo.Password -Destination $dest
        $demo.FkpkgTamperRejected = $false
        '（未預期）竄改過的 .fkpkg 竟然解密成功'
    }
    catch {
        $demo.FkpkgTamperRejected = $true
        '解密被拒絕：' + $_.Exception.Message
    }
    '目的地是否產生了檔案：' + (Test-Path -LiteralPath $dest)
}
}

# ===========================================================================
if (-not $Short) {
Show-FKDemoChapter -Title '限制與工具足跡' -Explain @(
    '目前做不到的事：'
    '  - 不擷取記憶體、$MFT／USN Journal、被鎖定的登錄 hive，也不做全碟映像。'
    '  - 雜湊沒有數位簽章與 RFC 3161 可信時戳；完整性證明依賴 SHA-256 與紙本監管鏈表單。'
    '  - vault 在本機：攻擊者取得系統權限後也能刪除 vault。'
    '  - 最後一次 vault 備份之後、log 被清除之前發生的事件仍會遺失（預設每小時備份一次）。'
    '  - 工具在被調查的主機上執行，本身會留下痕跡（如下），這些動作都記錄在 action log。'
)

Invoke-FKDemoStep -Title 'ForensiKit 在主機上留下了什麼' -Explain @(
    '安裝目錄（模組、設定、備份腳本、vault）與一個 SYSTEM 排程工作；匯出時另會產生行程與事件記錄。'
) -Script {
    Get-ChildItem -LiteralPath (Split-Path -Path $demo.VaultRoot -Parent) | Format-Table Mode, Name, LastWriteTime -AutoSize
    schtasks.exe /query /tn '\ForensiKit\VaultBackup' /fo LIST
}
}

# ===========================================================================
Show-FKDemoChapter -Title '結果摘要'

if ($Short) {
Invoke-FKDemoStep -Title '這次 Demo 的結果' -Script {
    $t = @($demo.Actions | ForEach-Object { ConvertTo-FKDemoUtc -Value $_.timeUtc } | Sort-Object)
    $sec = if ($t.Count -ge 2) { [int]($t[-1] - $t[0]).TotalSeconds } else { $null }
    @(
        [pscustomobject]@{ 項目 = '匯出耗時（action log 首尾）'; 結果 = ('{0} 秒' -f $sec) }
        [pscustomobject]@{ 項目 = '清除後，現行 Security log 中的攻擊事件'; 結果 = ('{0} 筆' -f $demo.LiveAfterClear) }
        [pscustomobject]@{ 項目 = '從 vault 取回的攻擊事件'; 結果 = ('{0} 筆' -f @($demo.VaultEvents).Count) }
        [pscustomobject]@{ 項目 = 'Test-FKPackage（原始證據包）'; 結果 = $(if ($demo.Verify.IsValid) { '通過' } else { '失敗' }) }
        [pscustomobject]@{ 項目 = '獨立重算 SHA-256'; 結果 = ('{0}/{1} 一致' -f @($demo.HashCheck | Where-Object { $_.一致 }).Count, @($demo.HashCheck).Count) }
        [pscustomobject]@{ 項目 = '竄改 1 個位元組'; 結果 = ('偵測到：{0}' -f (@($demo.TamperResult.Mismatched) -join ', ')) }
    ) | Format-Table -AutoSize -Wrap
}
}
else {
Invoke-FKDemoStep -Title '這次 Demo 的結果' -Script {
    $t = @($demo.Actions | ForEach-Object { ConvertTo-FKDemoUtc -Value $_.timeUtc } | Sort-Object)
    $sec = if ($t.Count -ge 2) { [int]($t[-1] - $t[0]).TotalSeconds } else { $null }
    @(
        [pscustomobject]@{ 項目 = '匯出耗時（action log 首尾）'; 結果 = ('{0} 秒' -f $sec) }
        [pscustomobject]@{ 項目 = '清除後，現行 Security log 中的攻擊事件'; 結果 = ('{0} 筆' -f $demo.LiveAfterClear) }
        [pscustomobject]@{ 項目 = '從 vault 取回的攻擊事件'; 結果 = ('{0} 筆' -f @($demo.VaultEvents).Count) }
        [pscustomobject]@{ 項目 = '落在指定時段外的事件'; 結果 = ('{0} 筆' -f (@($demo.OutOfRange) | Measure-Object -Property 時段外 -Sum).Sum) }
        [pscustomobject]@{ 項目 = 'Test-FKPackage（原始證據包）'; 結果 = $(if ($demo.Verify.IsValid) { '通過' } else { '失敗' }) }
        [pscustomobject]@{ 項目 = '獨立重算 SHA-256'; 結果 = ('{0}/{1} 一致' -f @($demo.HashCheck | Where-Object { $_.一致 }).Count, @($demo.HashCheck).Count) }
        [pscustomobject]@{ 項目 = '竄改 1 個位元組（證據包檔案）'; 結果 = ('偵測到：{0}' -f (@($demo.TamperResult.Mismatched) -join ', ')) }
        [pscustomobject]@{ 項目 = '竄改 1 個位元組（.fkpkg）'; 結果 = $(if ($demo.FkpkgTamperRejected) { '解密被拒絕' } else { '未被拒絕' }) }
    ) | Format-Table -AutoSize -Wrap
}
}

if (-not $NoCleanup) {
    Invoke-FKDemoStep -Title '收尾：移除情境建立的帳號、排程與機碼' -Explain @(
        'fk_victim、fk_backdoor、排程 fk_updater、HKCU Run 機碼與 fk_updater.cmd。'
    ) -Script {
        .\S1-BruteForceLogon.ps1 -Cleanup
        .\S2-BackdoorAccount.ps1 -Cleanup
        .\S4-Persistence.ps1 -Cleanup
    }
}

Write-Host ''
Write-Host '  Demo 結束。Security log 已被清除：請把 VM 還原到乾淨的快照（clean-baseline-20261208 或 demo-ready）。' -ForegroundColor Red
Write-Host ('  證據包與解密結果在 {0}，只能留在 VM 內。' -f $WorkRoot) -ForegroundColor Red
Write-Host ''

}
catch {
    Write-Host ''
    Write-Host ('Demo 中斷：{0}' -f $_.Exception.Message) -ForegroundColor Red
    Write-Host '請把 VM 還原到乾淨的快照（clean-baseline-20261208 或 demo-ready）後再重跑。' -ForegroundColor Red
    throw
}
finally {
    Pop-Location
}
