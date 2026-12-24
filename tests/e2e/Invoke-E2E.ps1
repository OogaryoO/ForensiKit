#Requires -Version 5.1
<#
.SYNOPSIS
    T12 端到端測試與驗收量測：安裝保全 → 跑攻擊模擬情境 → 一鍵蒐證 → 解密 → 驗證 → 比對預期事件 → 輸出 AC1–AC6 結果表。

.DESCRIPTION
    在還原到 clean-baseline 的測試 VM 中，以系統管理員身分執行（docs/TEST_PLAN.md 第 5 節）：

      0. 安全護欄：C:\FK-TEST-VM.marker 必須存在、必須是系統管理員，否則拒絕執行。
      1. Install-FKPreservation（除非 -SkipInstall），等第一次 vault 備份完成。
      2. S7（時段外雜訊）→ 之後才訂定匯出時段起點 StartUtc（AC2：S7 的事件不得出現在 evtx/live）。
      3. S1–S5 依序執行。
      4. 若要跑 S6：先手動觸發一次 vault 備份並等它完成（把 S1–S4 的事件存進 vault），再清除 Security log。
      5. 訂定匯出時段終點 EndUtc；量測整檔複製的大小（AC3 基準）。
      6. Invoke-ForensiKit（加密，密碼隨機產生、只存在記憶體）。
      7. Unprotect-FKPackage 解密 → Test-FKPackage（明文與解密後都驗）→ 竄改測試（AC6）。
      8. 讀解密後證據包中的事件：AC2 時段、AC4 預期事件命中率、AC5 vault 取回；artifacts.json 字串檢查。
      9. 輸出結果表到主控台，並寫 e2e-result.json／e2e-result.md 到 tests\e2e\run\e2e-<時間>\。
     10. 清理情境建立的帳號、排程與 Run 機碼（除非 -NoCleanup）。跑過 S6 時請還原 VM 快照。

    AC1 只能自動量測 DurationSec（≤ 600 秒）；「≤ 3 步」需依 SOP 以 GUI 人工量測，所以 AC1 通過時標為 MANUAL。
    AC7、AC8 不在本腳本範圍（T17、T19）。

.PARAMETER Scenario
    要跑的情境：All（預設，等同 S1–S7）或其中幾個，例如 -Scenario S1,S2,S6。
    不論輸入順序，一律依「S7 → S1…S5 → S6」執行。

.PARAMETER SkipInstall
    不執行 Install-FKPreservation（常駐保全已經裝好時使用）。跑 S6 時 vault 仍必須存在。

.PARAMETER NoCleanup
    結束後不清理情境建立的帳號、排程與 Run 機碼（方便手動檢查）。

.PARAMETER OutputRoot
    這次執行的工作目錄（證據包、解密結果、結果表）。預設 tests\e2e\run\e2e-<yyyyMMddTHHmmssZ>（已 gitignore）。

.PARAMETER VaultTimeoutSec
    等待 vault 備份排程完成的上限秒數，預設 1800。
    VM 實測（2026-12-08）時，SYSTEM 啟動 PowerShell 並載入模組就要 3–6 分鐘，S6 前的增量備份全程 23 分鐘，
    所以上限不能太短；逾時的話不會執行 S6（避免清掉唯一的紀錄），AC5 會判定失敗。

.PARAMETER Commit
    寫進結果表的 commit。以 git archive 的 zip 把 repo 放進 VM 時沒有 .git，可由呼叫端傳入；
    沒有傳入時嘗試 git rev-parse，失敗則為 unknown。

.EXAMPLE
    Set-ExecutionPolicy -Scope Process Bypass
    .\tests\e2e\Invoke-E2E.ps1 -Scenario All

.EXAMPLE
    .\tests\e2e\Invoke-E2E.ps1 -Scenario S1,S2,S3 -NoCleanup

.OUTPUTS
    [pscustomobject] 結果物件（Overall、AcResults、Expectations、Artifacts、Scenarios、Collection…）。
    全部自動量測項目通過時 exit code 0，否則 1。

.NOTES
    只在測試 VM 內執行（TEST_PLAN.md 安全規則第 1、2 條）。S6 會清除 Security log，跑完務必還原快照 clean-baseline。
    證據包與結果都放在 tests\e2e\run\ 下（已 gitignore），不得 commit（安全規則第 5 條）。
#>
[CmdletBinding()]
param(
    [ValidateSet('All', 'S1', 'S2', 'S3', 'S4', 'S5', 'S6', 'S7')]
    [string[]]$Scenario = @('All'),

    [switch]$SkipInstall,

    [switch]$NoCleanup,

    [string]$OutputRoot,

    [ValidateRange(30, 3600)]
    [int]$VaultTimeoutSec = 1800,

    [string]$Commit
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path -Path $PSScriptRoot -ChildPath 'lib\FKScenario.Common.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'lib\FKE2E.Common.ps1')

# ---- 0. 安全護欄 ----
Assert-FKTestVM

$repoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..\..')).ProviderPath
$scenarioDir = Join-Path -Path $PSScriptRoot -ChildPath 'scenarios'
$expectedDir = Join-Path -Path $PSScriptRoot -ChildPath 'expected'
$inv = [Globalization.CultureInfo]::InvariantCulture

# 情境腳本以 Sx- 開頭；依固定順序執行
$allScenarios = @('S7', 'S1', 'S2', 'S3', 'S4', 'S5', 'S6')
if ($Scenario -contains 'All') { $selected = $allScenarios }
else { $selected = @($allScenarios | Where-Object { $Scenario -contains $_ }) }

# 時間邊界：time.json 只到秒（捨去），事件 TimeCreated 精度 100 奈秒；比對情境事件時前後各放寬一點
$scenarioMarginBefore = [TimeSpan]::FromSeconds(2)
$scenarioMarginAfter = [TimeSpan]::FromSeconds(5)

function Get-FKE2EScenarioScript {
    param([Parameter(Mandatory = $true)][string]$Id)
    $f = @(Get-ChildItem -LiteralPath $scenarioDir -Filter ('{0}-*.ps1' -f $Id) -File)
    if ($f.Count -ne 1) { throw "找不到情境腳本 $Id（$scenarioDir）。" }
    return $f[0].FullName
}

function Get-FKE2EWholeSecond {
    <# 把 UTC 時間進位（-Up）或捨去到整秒，讓匯出時段邊界沒有小數秒。 #>
    param([Parameter(Mandatory = $true)][datetime]$Utc, [switch]$Up)
    $floor = New-Object -TypeName DateTime -ArgumentList ($Utc.Ticks - ($Utc.Ticks % [TimeSpan]::TicksPerSecond)), ([DateTimeKind]::Utc)
    if ($Up -and $floor -lt $Utc) { return $floor.AddSeconds(1) }
    return $floor
}

function Wait-FKE2EUntil {
    <# 等到 UTC 時間超過指定時刻（用來確保時段邊界前後的事件不會落在同一秒）。 #>
    param([Parameter(Mandatory = $true)][datetime]$Utc)
    while ([datetime]::UtcNow -le $Utc) { Start-Sleep -Milliseconds 200 }
}

function Get-FKE2EVaultRoot {
    <# 常駐保全實際使用的 vault 位置（契約第 5 節：一律透過 Get-FKPreservationConfig）。 #>
    $module = Get-Module -Name ForensiKit
    return (& $module { (Get-FKPreservationConfig).preservation.vaultRoot })
}

function Get-FKE2EVaultChannel {
    <# 常駐保全實際備份的 channel 清單（與 Invoke-FKVaultBackup 相同來源）。 #>
    $module = Get-Module -Name ForensiKit
    return @(& $module { @((Get-FKPreservationConfig).channels) | ForEach-Object { [string]$_ } })
}

function Get-FKE2ENewestVaultBackupUtc {
    <# vault\Security 中最新一份備份檔名的時間（備份開始的 UTC）；沒有時回傳 $null。 #>
    param([Parameter(Mandatory = $true)][string]$VaultRoot)
    $dir = Join-Path -Path $VaultRoot -ChildPath 'Security'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $newest = $null
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.evtx' -File -ErrorAction SilentlyContinue)) {
        $t = [datetime]::MinValue
        $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
        if ([datetime]::TryParseExact($f.BaseName, "yyyyMMdd'T'HHmmss'Z'", $inv, $styles, [ref]$t)) {
            if ($null -eq $newest -or $t -gt $newest) { $newest = $t }
        }
    }
    return $newest
}

function Write-FKE2EProgress {
    <#
        主控台輸出，同時附加一行「UTC 時間＋訊息」到 <OutputRoot>\progress.log（不經緩衝，立即寫檔）。
        Start-Transcript 在 PS 5.1 會緩衝，VM 實測時從主機看不出卡在哪一步，所以另外寫這個檔。
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message, [ConsoleColor]$Color = [ConsoleColor]::Gray)
    Write-FKScenarioLine $Message -Color $Color
    if ($script:FKE2EProgressLog) {
        $line = '{0}  {1}{2}' -f [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $inv), $Message, [Environment]::NewLine
        try { [IO.File]::AppendAllText($script:FKE2EProgressLog, $line, (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false)) } catch { Write-Verbose $_.Exception.Message }
    }
}

function Invoke-FKE2ENative {
    <#
        執行外部程式並限制時間（逾時就結束該程式），回傳 { ExitCode, Output, TimedOut }。
        用來呼叫 schtasks.exe，避免任何一個呼叫把整個 E2E 卡住。
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$ArgumentList,
        [int]$TimeoutSec = 60
    )
    $psi = New-Object -TypeName System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (@($ArgumentList | ForEach-Object { if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ } }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEndAsync()
    $stderr = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch { Write-Verbose $_.Exception.Message }
        return [pscustomobject]@{ ExitCode = $null; Output = ''; TimedOut = $true }
    }
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = ($stdout.Result + $stderr.Result).Trim(); TimedOut = $false }
}

function Read-FKE2ESharedLine {
    <# 讀取可能正被其他行程（SYSTEM 的備份排程）寫入的文字檔；檔案不存在時回傳空陣列。 #>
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

function Wait-FKE2EVaultBackup {
    <#
        等「SinceUtc 之後開始」的那次 vault 備份處理完所有 channel。判斷依據（都不經過 Get-ScheduledTask）：
          1. vault\Security 有檔名時間 ≥ SinceUtc 的備份（備份確實是在 SinceUtc 之後才開始）；
          2. vault\action_log.jsonl 中，設定的每個 channel 都有 timeUtc ≥ SinceUtc 的 VaultBackup 紀錄（Test-FKE2EVaultBackupComplete）。
        VM 實測時 Get-ScheduledTask 一次要 20 秒，E2E 還曾在這一步卡住超過 50 分鐘，所以改用檔案判斷。
        -Trigger：先以 schtasks.exe /run 觸發一次（限時 60 秒）。
        回傳 { Completed, Failed, Missing, NewestBackupUtc, WaitedSec, TriggerExitCode }。
    #>
    param(
        [Parameter(Mandatory = $true)][string]$VaultRoot,
        [Parameter(Mandatory = $true)][string[]]$Channel,
        [Parameter(Mandatory = $true)][datetime]$SinceUtc,
        [Parameter(Mandatory = $true)][int]$TimeoutSec,
        [switch]$Trigger
    )
    $since = Get-FKE2EWholeSecond -Utc $SinceUtc
    $triggerExit = $null
    if ($Trigger) {
        $schtasks = Join-Path -Path $env:SystemRoot -ChildPath 'System32\schtasks.exe'
        $r = Invoke-FKE2ENative -FilePath $schtasks -ArgumentList @('/run', '/tn', '\ForensiKit\VaultBackup') -TimeoutSec 60
        $triggerExit = $(if ($r.TimedOut) { 'timeout' } else { $r.ExitCode })
        Write-FKE2EProgress ('    schtasks /run → {0}' -f $triggerExit)
    }
    $logPath = Join-Path -Path $VaultRoot -ChildPath 'action_log.jsonl'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $nextReport = 60
    $newest = $null
    $st = $null
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        Start-Sleep -Seconds 5
        $newest = Get-FKE2ENewestVaultBackupUtc -VaultRoot $VaultRoot
        $st = Test-FKE2EVaultBackupComplete -Line @(Read-FKE2ESharedLine -Path $logPath) -SinceUtc $since -Channel $Channel
        if ($null -ne $newest -and $newest -ge $since -and $st.Complete) {
            return [pscustomobject]@{ Completed = $true; Failed = $st.Failed; Missing = @(); NewestBackupUtc = $newest; WaitedSec = [math]::Round($sw.Elapsed.TotalSeconds); TriggerExitCode = $triggerExit }
        }
        if ($sw.Elapsed.TotalSeconds -ge $nextReport) {
            Write-FKE2EProgress ('    …等了 {0:N0} 秒；已完成 {1}/{2} 個 channel；vault\Security 最新備份 {3}' -f $sw.Elapsed.TotalSeconds, @($st.Seen).Count, $Channel.Count, (Format-FKE2EUtc -Value $newest)) -Color DarkGray
            $nextReport += 60
        }
    }
    $missing = @()
    $failed = @()
    if ($st) { $missing = $st.Missing; $failed = $st.Failed }
    return [pscustomobject]@{ Completed = $false; Failed = $failed; Missing = $missing; NewestBackupUtc = $newest; WaitedSec = [math]::Round($sw.Elapsed.TotalSeconds); TriggerExitCode = $triggerExit }
}

function New-FKE2ERandomSecureString {
    <# 隨機產生只存在記憶體的 SecureString（證據包密碼、錯誤密碼測試用），不留明文轉換。 #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = '只產生記憶體中的物件，不改變系統狀態')]
    [CmdletBinding()]
    param([int]$Length = 24)
    $s = New-Object -TypeName System.Security.SecureString
    foreach ($ch in (New-FKScenarioPassword -Length $Length).ToCharArray()) { $s.AppendChar($ch) }
    $s.MakeReadOnly()
    return $s
}

function Invoke-FKE2EByteFlip {
    <# 把檔案中某個位元組做 XOR 0xFF（竄改測試）。回傳被改的 offset。 #>
    param([Parameter(Mandatory = $true)][string]$Path, [long]$Offset = -1)
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        if ($fs.Length -eq 0) { throw "無法竄改空檔案：$Path" }
        if ($Offset -lt 0) { $Offset = [long](Get-Random -Minimum 0 -Maximum $fs.Length) }
        $null = $fs.Seek($Offset, [IO.SeekOrigin]::Begin)
        $b = $fs.ReadByte()
        $null = $fs.Seek($Offset, [IO.SeekOrigin]::Begin)
        $fs.WriteByte([byte]($b -bxor 0xFF))
    }
    finally { $fs.Dispose() }
    return $Offset
}

function Get-FKE2ESha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# ---------------------------------------------------------------------------

$runAt = [datetime]::UtcNow
$stamp = $runAt.ToString("yyyyMMdd'T'HHmmss'Z'", $inv)
if (-not $OutputRoot) { $OutputRoot = Join-Path -Path (Get-FKRunDir) -ChildPath ('e2e-{0}' -f $stamp) }
$packageDir = Join-Path -Path $OutputRoot -ChildPath 'package'
$decryptDir = Join-Path -Path $OutputRoot -ChildPath 'decrypted'
$tamperDir = Join-Path -Path $OutputRoot -ChildPath 'tamper'
foreach ($d in @($packageDir, $decryptDir, $tamperDir)) { $null = New-Item -ItemType Directory -Path $d -Force }
$script:FKE2EProgressLog = Join-Path -Path $OutputRoot -ChildPath 'progress.log'

$notes = New-Object 'System.Collections.Generic.List[string]'
$scenarioRuns = New-Object 'System.Collections.Generic.List[object]'
$acResults = New-Object 'System.Collections.Generic.List[object]'
$expectationRows = @()
$artifactRows = @()
$collection = $null
$windowStart = $null
$windowEnd = $null

Write-FKScenarioLine ''
Write-FKScenarioLine '##### ForensiKit E2E（T12）#####' -Color Cyan
Write-FKScenarioLine ('情境：{0}' -f ($selected -join ', ')) -Color Cyan
Write-FKScenarioLine ('工作目錄：{0}' -f $OutputRoot) -Color DarkGray
if ($selected -contains 'S6') {
    Write-FKScenarioLine '注意：S6 會清除 Security log，跑完請把 VM 還原到快照 clean-baseline。' -Color Yellow
}

# ---- 環境資訊 ----
Import-Module (Join-Path -Path $repoRoot -ChildPath 'src\ForensiKit\ForensiKit.psd1') -Force
$commitId = 'unknown'
if ($Commit) { $commitId = $Commit }
elseif (Test-Path -LiteralPath (Join-Path -Path $repoRoot -ChildPath '.git')) {
    try {
        $git = Get-Command -Name git -ErrorAction SilentlyContinue
        if ($git) {
            $c = (& git -C $repoRoot rev-parse --short HEAD 2>$null)
            if ($LASTEXITCODE -eq 0 -and $c) { $commitId = [string]$c }
        }
    }
    catch { $commitId = 'unknown' }
}
$sysmonLog = Get-WinEvent -ListLog 'Microsoft-Windows-Sysmon/Operational' -ErrorAction SilentlyContinue
$os = Get-CimInstance -ClassName Win32_OperatingSystem
$environment = [pscustomobject]@{
    ComputerName = $env:COMPUTERNAME
    OsVersion    = ('{0} ({1})' -f $os.Caption, $os.Version)
    PSVersion    = $PSVersionTable.PSVersion.ToString()
    Commit       = $commitId
    Sysmon       = $(if ($sysmonLog) { '已安裝' } else { '未安裝（S3–S5 的 Sysmon 事件將無法命中）' })
    RunAtUtc     = (Format-FKE2EUtc -Value $runAt)
}

# 清掉上次留下的 time.json，避免誤用舊時間
foreach ($id in $selected) {
    $old = Join-Path -Path (Get-FKRunDir) -ChildPath ('{0}.time.json' -f $id)
    if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force }
}

$password = $null
$exitCode = 1
try {
    # ---- 1. 常駐保全 ----
    $installSince = [datetime]::UtcNow
    if (-not $SkipInstall) {
        Write-FKE2EProgress ''
        Write-FKE2EProgress '[1] 安裝常駐保全（Install-FKPreservation）…' -Color Cyan
        $install = Install-FKPreservation
        Write-FKE2EProgress ('    Status={0}；VaultRoot={1}；TaskRegistered={2}' -f $install.Status, $install.VaultRoot, $install.TaskRegistered)
        if ($install.Status -eq 'Failed') { throw 'Install-FKPreservation 失敗，無法繼續。' }
    }
    $vaultRoot = Get-FKE2EVaultRoot
    $vaultChannels = Get-FKE2EVaultChannel
    $schtasksExe = Join-Path -Path $env:SystemRoot -ChildPath 'System32\schtasks.exe'
    $q = Invoke-FKE2ENative -FilePath $schtasksExe -ArgumentList @('/query', '/tn', '\ForensiKit\VaultBackup') -TimeoutSec 60
    $vaultTaskExists = (-not $q.TimedOut -and $q.ExitCode -eq 0)
    if ($vaultTaskExists -and -not $SkipInstall) {
        Write-FKE2EProgress '    等待安裝時觸發的第一次 vault 備份完成…'
        $w = Wait-FKE2EVaultBackup -VaultRoot $vaultRoot -Channel $vaultChannels -SinceUtc $installSince -TimeoutSec $VaultTimeoutSec
        Write-FKE2EProgress ('    Completed={0}；Failed={1}；Missing={2}；最新備份={3}；等了 {4} 秒' -f $w.Completed, (@($w.Failed) -join ','), (@($w.Missing) -join ','), (Format-FKE2EUtc -Value $w.NewestBackupUtc), $w.WaitedSec)
        if (-not $w.Completed) { $notes.Add(('安裝後的第一次 vault 備份未在 {0} 秒內完成（尚未完成的 channel：{1}）。' -f $VaultTimeoutSec, (@($w.Missing) -join ', '))) }
    }
    elseif (-not $vaultTaskExists -and $selected -contains 'S6') {
        throw '跑 S6 需要常駐保全（vault 備份排程），但找不到 \ForensiKit\VaultBackup。請拿掉 -SkipInstall。'
    }

    # ---- 2. S7（時段外）→ 訂定 StartUtc ----
    if ($selected -contains 'S7') {
        Write-FKScenarioLine ''
        Write-FKE2EProgress '[2] S7：時段外雜訊' -Color Cyan
        $t0 = [datetime]::UtcNow
        try {
            $null = & (Get-FKE2EScenarioScript -Id 'S7')
            $scenarioRuns.Add([pscustomobject]@{ Scenario = 'S7'; Status = 'OK'; StartUtc = $null; EndUtc = $null; Detail = '' })
        }
        catch {
            $scenarioRuns.Add([pscustomobject]@{ Scenario = 'S7'; Status = 'Failed'; StartUtc = (Format-FKE2EUtc -Value $t0); EndUtc = $null; Detail = $_.Exception.Message })
            Write-Warning ('S7 失敗：{0}' -f $_.Exception.Message)
        }
        # 留 2 秒間隔，讓 S7 的事件明確落在時段之外
        Start-Sleep -Seconds 2
    }
    $windowStart = Get-FKE2EWholeSecond -Utc ([datetime]::UtcNow) -Up
    Wait-FKE2EUntil -Utc $windowStart
    Write-FKE2EProgress ('    匯出時段起點 StartUtc = {0}' -f (Format-FKE2EUtc -Value $windowStart)) -Color DarkCyan

    # ---- 3. S1–S5 ----
    Write-FKScenarioLine ''
    Write-FKE2EProgress '[3] 攻擊模擬情境' -Color Cyan
    foreach ($id in @('S1', 'S2', 'S3', 'S4', 'S5')) {
        if ($selected -notcontains $id) { continue }
        Write-FKE2EProgress ('    開始 {0}' -f $id) -Color DarkGray
        $t0 = [datetime]::UtcNow
        try {
            $null = & (Get-FKE2EScenarioScript -Id $id)
            $scenarioRuns.Add([pscustomobject]@{ Scenario = $id; Status = 'OK'; StartUtc = $null; EndUtc = $null; Detail = '' })
        }
        catch {
            $scenarioRuns.Add([pscustomobject]@{ Scenario = $id; Status = 'Failed'; StartUtc = (Format-FKE2EUtc -Value $t0); EndUtc = $null; Detail = $_.Exception.Message })
            Write-Warning ('{0} 失敗：{1}' -f $id, $_.Exception.Message)
        }
    }

    # ---- 4. vault 備份 → S6 ----
    if ($selected -contains 'S6') {
        Write-FKScenarioLine ''
        Write-FKE2EProgress '[4] 觸發 vault 備份（把 S1–S4 的事件存進 vault），再執行 S6' -Color Cyan
        $w = Wait-FKE2EVaultBackup -VaultRoot $vaultRoot -Channel $vaultChannels -SinceUtc ([datetime]::UtcNow) -TimeoutSec $VaultTimeoutSec -Trigger
        Write-FKE2EProgress ('    Completed={0}；Failed={1}；Missing={2}；最新備份={3}；等了 {4} 秒' -f $w.Completed, (@($w.Failed) -join ','), (@($w.Missing) -join ','), (Format-FKE2EUtc -Value $w.NewestBackupUtc), $w.WaitedSec)
        if (-not $w.Completed) {
            $notes.Add(('S6 前的 vault 備份未在 {0} 秒內完成（schtasks /run → {1}；尚未完成的 channel：{2}），為避免清掉唯一的紀錄，S6 未執行。' -f $VaultTimeoutSec, $w.TriggerExitCode, (@($w.Missing) -join ', ')))
            $scenarioRuns.Add([pscustomobject]@{ Scenario = 'S6'; Status = 'Skipped'; StartUtc = $null; EndUtc = $null; Detail = 'vault 備份未完成' })
        }
        else {
            $t0 = [datetime]::UtcNow
            try {
                $null = & (Get-FKE2EScenarioScript -Id 'S6') -Confirm:$false
                $scenarioRuns.Add([pscustomobject]@{ Scenario = 'S6'; Status = 'OK'; StartUtc = $null; EndUtc = $null; Detail = '' })
            }
            catch {
                $scenarioRuns.Add([pscustomobject]@{ Scenario = 'S6'; Status = 'Failed'; StartUtc = (Format-FKE2EUtc -Value $t0); EndUtc = $null; Detail = $_.Exception.Message })
                Write-Warning ('S6 失敗：{0}' -f $_.Exception.Message)
            }
        }
    }

    # ---- 5. EndUtc、AC3 基準 ----
    Start-Sleep -Seconds 2
    $windowEnd = Get-FKE2EWholeSecond -Utc ([datetime]::UtcNow) -Up
    Wait-FKE2EUntil -Utc $windowEnd
    Write-FKE2EProgress ('    匯出時段終點 EndUtc = {0}' -f (Format-FKE2EUtc -Value $windowEnd)) -Color DarkCyan

    # 補上各情境 time.json 的起訖
    foreach ($s in $scenarioRuns) {
        $tf = Join-Path -Path (Get-FKRunDir) -ChildPath ('{0}.time.json' -f $s.Scenario)
        if (Test-Path -LiteralPath $tf) {
            $tj = Get-Content -LiteralPath $tf -Raw -Encoding UTF8 | ConvertFrom-Json
            $s.StartUtc = [string]$tj.startUtc
            $s.EndUtc = [string]$tj.endUtc
        }
        elseif ($s.Status -eq 'OK') {
            $s.Status = 'NoTimeRecord'
            $s.Detail = '找不到 run\{0}.time.json（情境可能已取消）' -f $s.Scenario
        }
    }

    $channels = @((Get-FKConfig).channels)
    $fullSizes = @(Get-FKE2EFullLogSize -Channel $channels)

    # ---- 6. 一鍵蒐證 ----
    Write-FKScenarioLine ''
    Write-FKE2EProgress '[5] Invoke-ForensiKit（加密）' -Color Cyan
    $password = New-FKE2ERandomSecureString
    $collection = Invoke-ForensiKit -CaseId ('E2E-{0}' -f $stamp) -Operator 'E2E harness' -StartUtc $windowStart -EndUtc $windowEnd -OutputRoot $packageDir -Password $password
    Write-FKE2EProgress ('    Status={0}；DurationSec={1}；PackagePath={2}' -f $collection.Status, $collection.DurationSec, $collection.PackagePath) -Color Gray

    # ---- 7. 解密與完整性（AC6） ----
    Write-FKScenarioLine ''
    Write-FKE2EProgress '[6] 解密、驗證、竄改測試' -Color Cyan
    $ac6 = New-Object 'System.Collections.Generic.List[string]'
    $ac6Fail = New-Object 'System.Collections.Generic.List[string]'

    $plainCheck = Test-FKPackage -PackageRoot $collection.PackageRoot
    if ($plainCheck.IsValid) { $ac6.Add('明文證據包驗證通過') } else { $ac6Fail.Add(('明文證據包驗證失敗（Mismatched={0}；Missing={1}；Extra={2}）' -f ($plainCheck.Mismatched -join ','), ($plainCheck.Missing -join ','), ($plainCheck.Extra -join ','))) }

    $analysisRoot = $collection.PackageRoot
    if ($collection.PackagePath) {
        $dec = Unprotect-FKPackage -Path $collection.PackagePath -Password $password -Destination $decryptDir
        $analysisRoot = $dec.PackageRoot
        $decCheck = Test-FKPackage -PackageRoot $dec.PackageRoot
        if ($decCheck.IsValid) { $ac6.Add('解密後證據包驗證通過') } else { $ac6Fail.Add(('解密後證據包驗證失敗（Mismatched={0}；Missing={1}；Extra={2}）' -f ($decCheck.Mismatched -join ','), ($decCheck.Missing -join ','), ($decCheck.Extra -join ','))) }

        $decManifestSha = Get-FKE2ESha256 -Path (Join-Path -Path $dec.PackageRoot -ChildPath 'manifest.json')
        if ($decManifestSha -eq ([string]$collection.ManifestSha256).ToLowerInvariant()) { $ac6.Add('解密後 manifest SHA-256 與回傳值一致') }
        else { $ac6Fail.Add('解密後 manifest SHA-256 與 Invoke-ForensiKit 回傳值不一致') }

        # 錯誤密碼：必須 throw，且不得在目的地建立任何檔案
        $wrongDest = Join-Path -Path $tamperDir -ChildPath 'wrong-password'
        $null = New-Item -ItemType Directory -Path $wrongDest -Force
        $wrongPw = New-FKE2ERandomSecureString
        $rejected = $false
        try { $null = Unprotect-FKPackage -Path $collection.PackagePath -Password $wrongPw -Destination $wrongDest } catch { $rejected = $true }
        if ($rejected -and @(Get-ChildItem -LiteralPath $wrongDest -Force).Count -eq 0) { $ac6.Add('錯誤密碼被拒絕且未輸出檔案') }
        else { $ac6Fail.Add('錯誤密碼未被拒絕，或仍輸出了檔案') }

        # 竄改 .fkpkg 的 1 個位元組（密文區）：HMAC 必須擋下
        $pkgCopy = Join-Path -Path $tamperDir -ChildPath 'tampered.fkpkg'
        Copy-Item -LiteralPath $collection.PackagePath -Destination $pkgCopy
        $pkgLen = (Get-Item -LiteralPath $pkgCopy).Length
        $off = Invoke-FKE2EByteFlip -Path $pkgCopy -Offset ([long](75 + [math]::Floor(($pkgLen - 75) / 2)))
        $pkgDest = Join-Path -Path $tamperDir -ChildPath 'tampered-fkpkg-out'
        $null = New-Item -ItemType Directory -Path $pkgDest -Force
        $rejected = $false
        try { $null = Unprotect-FKPackage -Path $pkgCopy -Password $password -Destination $pkgDest } catch { $rejected = $true }
        if ($rejected -and @(Get-ChildItem -LiteralPath $pkgDest -Force).Count -eq 0) { $ac6.Add(('竄改 .fkpkg（offset {0}）被拒絕' -f $off)) }
        else { $ac6Fail.Add('竄改後的 .fkpkg 仍被解密') }
    }
    else {
        $notes.Add('沒有產生 .fkpkg（加密失敗），AC6 只驗明文證據包。')
    }

    # 竄改證據包中的 1 個檔案的 1 個位元組：Test-FKPackage 必須正確指出該檔
    $tamperRoot = Join-Path -Path $tamperDir -ChildPath 'package'
    Copy-Item -LiteralPath $analysisRoot -Destination $tamperRoot -Recurse
    $manifest = Get-Content -LiteralPath (Join-Path -Path $tamperRoot -ChildPath 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $candidates = @($manifest.files | Where-Object { [long]$_.size -gt 0 })
    if ($candidates.Count -gt 0) {
        $victim = $candidates | Get-Random
        $victimPath = Join-Path -Path $tamperRoot -ChildPath (([string]$victim.path).Replace('/', '\'))
        $off = Invoke-FKE2EByteFlip -Path $victimPath
        $tCheck = Test-FKPackage -PackageRoot $tamperRoot
        $onlyVictim = (-not $tCheck.IsValid) -and (@($tCheck.Mismatched).Count -eq 1) -and ($tCheck.Mismatched[0] -eq [string]$victim.path) -and (@($tCheck.Missing).Count -eq 0) -and (@($tCheck.Extra).Count -eq 0)
        if ($onlyVictim) { $ac6.Add(('竄改 {0}（offset {1}）被正確指出' -f $victim.path, $off)) }
        else { $ac6Fail.Add(('竄改 {0} 後驗證結果不正確（IsValid={1}；Mismatched={2}）' -f $victim.path, $tCheck.IsValid, ($tCheck.Mismatched -join ','))) }
    }
    else { $ac6Fail.Add('manifest 沒有可竄改的檔案') }

    $fileCount = @($manifest.files).Count
    if ($ac6Fail.Count -eq 0) {
        $acResults.Add((New-FKE2EAcResult -Id 'AC6' -Name '完整性' -Status 'PASS' -Measured ('{0} 個檔案雜湊一致；竄改可被指出' -f $fileCount) -Threshold '100% 一致；竄改時能指出' -Detail ($ac6 -join '；')))
    }
    else {
        $acResults.Add((New-FKE2EAcResult -Id 'AC6' -Name '完整性' -Status 'FAIL' -Measured ('{0} 項失敗' -f $ac6Fail.Count) -Threshold '100% 一致；竄改時能指出' -Detail ((@($ac6Fail) + @($ac6)) -join '；')))
    }

    # ---- 8. 讀取事件（以交付給接收方的解密版本為準） ----
    Write-FKScenarioLine ''
    Write-FKE2EProgress '[7] 讀取證據包事件、比對預期' -Color Cyan
    $events = @(Get-FKE2EPackageEvent -PackageRoot $analysisRoot)
    $liveEvents = @($events | Where-Object { $_.Source -eq 'Live' })
    $vaultEvents = @($events | Where-Object { $_.Source -eq 'Vault' })
    $uniqueEvents = @(Select-FKE2EUniqueEvent -EventRecord (@($liveEvents) + @($vaultEvents)))
    Write-FKE2EProgress ('    live {0} 筆、vault {1} 筆（去重後合計 {2} 筆）' -f $liveEvents.Count, $vaultEvents.Count, $uniqueEvents.Count) -Color Gray

    # AC1：自動部分只量 DurationSec
    $dur = [double]$collection.DurationSec
    if ($dur -le 600) {
        $acResults.Insert(0, (New-FKE2EAcResult -Id 'AC1' -Name '一鍵操作' -Status 'MANUAL' -Measured ('DurationSec = {0} 秒' -f $dur) -Threshold '≤ 3 步、≤ 600 秒' -Detail '耗時通過；步驟數需依 SOP 用 GUI 人工量測（TEST_PLAN.md 第 5 節第 4 步）'))
    }
    else {
        $acResults.Insert(0, (New-FKE2EAcResult -Id 'AC1' -Name '一鍵操作' -Status 'FAIL' -Measured ('DurationSec = {0} 秒' -f $dur) -Threshold '≤ 3 步、≤ 600 秒' -Detail '匯出耗時超過 10 分鐘'))
    }

    # AC2：live 事件 100% 落在時段內；S7 的事件不得出現
    $tw = Test-FKE2ETimeWindow -EventRecord $liveEvents -StartUtc $windowStart -EndUtc $windowEnd
    $s7Leak = 0
    $s7Run = @($scenarioRuns | Where-Object { $_.Scenario -eq 'S7' -and $_.StartUtc })
    if ($s7Run.Count -gt 0) {
        $s7Start = (ConvertTo-FKE2EUtc -Value $s7Run[0].StartUtc) - $scenarioMarginBefore
        $s7End = (ConvertTo-FKE2EUtc -Value $s7Run[0].EndUtc) + $scenarioMarginAfter
        if ($s7End -ge $windowStart) { $s7End = $windowStart.AddTicks(-1) }
        $s7Leak = @($liveEvents | Where-Object { $_.TimeUtc -ge $s7Start -and $_.TimeUtc -le $s7End }).Count
    }
    $ac2Detail = ('live 事件 {0} 筆；最早 {1}；最晚 {2}' -f $tw.Total, (Format-FKE2EUtc -Value $tw.EarliestUtc), (Format-FKE2EUtc -Value $tw.LatestUtc))
    if ($s7Run.Count -gt 0) { $ac2Detail += ('；S7 時段內的事件 {0} 筆' -f $s7Leak) }
    if ($tw.OutOfWindow -gt 0) { $ac2Detail += ('；時段外範例：' + (($tw.Samples | ForEach-Object { '{0}/{1}@{2}' -f $_.Channel, $_.EventId, $_.TimeUtc }) -join ', ')) }
    if ($tw.Total -eq 0) {
        $acResults.Add((New-FKE2EAcResult -Id 'AC2' -Name '時間裁切' -Status 'FAIL' -Measured 'live 沒有任何事件' -Threshold '100% 落在時段內' -Detail '時段內應至少有情境事件；請檢查 Export-FKEventLog'))
    }
    else {
        $pct = [math]::Round(100.0 * $tw.InWindow / $tw.Total, 2)
        $ok = ($tw.OutOfWindow -eq 0 -and $s7Leak -eq 0)
        $acResults.Add((New-FKE2EAcResult -Id 'AC2' -Name '時間裁切' -Status $(if ($ok) { 'PASS' } else { 'FAIL' }) -Measured ('{0}%（{1}/{2}）' -f $pct, $tw.InWindow, $tw.Total) -Threshold '100% 落在時段內' -Detail $ac2Detail))
    }

    # AC3：evtx/live 與整檔複製同一組 channel 的大小比較（只算有匯出的 channel）
    $liveDir = Join-Path -Path $analysisRoot -ChildPath 'evtx\live'
    $liveFiles = @(Get-ChildItem -LiteralPath $liveDir -Filter '*.evtx' -File -ErrorAction SilentlyContinue)
    $liveBytes = [long](($liveFiles | Measure-Object -Property Length -Sum).Sum)
    $exported = @($liveFiles | ForEach-Object { ConvertFrom-FKE2EChannelFileName -Name $_.BaseName })
    $fullBytes = [long](($fullSizes | Where-Object { $exported -contains $_.Channel -and $null -ne $_.Bytes } | Measure-Object -Property Bytes -Sum).Sum)
    $size = Measure-FKE2ESizeReduction -PackageBytes $liveBytes -FullCopyBytes $fullBytes
    $ac3Detail = ('evtx/live {0:N0} bytes vs 整檔複製 {1:N0} bytes（{2} 個 channel）；時段長度 {3:N0} 秒' -f $size.PackageBytes, $size.FullCopyBytes, $exported.Count, ($windowEnd - $windowStart).TotalSeconds)
    # 各 channel 明細（live / 原檔，KB），方便判斷是哪個 channel 拉大了證據包
    $perChannel = foreach ($lf in $liveFiles) {
        $ch = ConvertFrom-FKE2EChannelFileName -Name $lf.BaseName
        $full = @($fullSizes | Where-Object { $_.Channel -eq $ch })
        $fullKb = '?'
        if ($full.Count -gt 0 -and $null -ne $full[0].Bytes) { $fullKb = [math]::Round($full[0].Bytes / 1KB) }
        '{0} {1}/{2} KB' -f $ch, [math]::Round($lf.Length / 1KB), $fullKb
    }
    $ac3Detail += '；' + (@($perChannel) -join '，')
    if ($null -eq $size.ReductionPct) {
        $acResults.Add((New-FKE2EAcResult -Id 'AC3' -Name '體積' -Status 'SKIP' -Measured '無法取得原始 log 大小' -Threshold '縮小 ≥ 50%' -Detail $ac3Detail))
    }
    else {
        $acResults.Add((New-FKE2EAcResult -Id 'AC3' -Name '體積' -Status $(if ($size.ReductionPct -ge 50) { 'PASS' } else { 'FAIL' }) -Measured ('縮小 {0}%' -f $size.ReductionPct) -Threshold '縮小 ≥ 50%' -Detail $ac3Detail))
    }

    # AC4：每個成功執行的情境，依 expected/Sx.json 比對該情境時段內的事件
    $rows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($s in $scenarioRuns) {
        if ($s.Scenario -eq 'S7') { continue }
        $expFile = Join-Path -Path $expectedDir -ChildPath ('{0}.json' -f $s.Scenario)
        if (-not (Test-Path -LiteralPath $expFile)) { continue }
        $exp = @(Read-FKE2EJsonArray -Path $expFile)
        if (-not $s.StartUtc -or -not $s.EndUtc) {
            # 情境失敗或沒有時間紀錄：所有預期都算未命中
            foreach ($x in $exp) {
                $rows.Add([pscustomobject]@{ Scenario = $s.Scenario; Channel = [string]$x.channel; EventId = [int]$x.eventId; Match = [string]$x.match; MinCount = [int]$x.minCount; Found = 0; LiveFound = 0; VaultFound = 0; Hit = $false; Note = ('情境狀態 {0}' -f $s.Status) })
            }
            continue
        }
        $ws = (ConvertTo-FKE2EUtc -Value $s.StartUtc) - $scenarioMarginBefore
        $we = (ConvertTo-FKE2EUtc -Value $s.EndUtc) + $scenarioMarginAfter
        foreach ($r in @(Measure-FKE2EExpectation -Scenario $s.Scenario -Expectation $exp -EventRecord $uniqueEvents -WindowStartUtc $ws -WindowEndUtc $we)) { $rows.Add($r) }
    }
    $expectationRows = $rows.ToArray()
    $hits = @($expectationRows | Where-Object { $_.Hit }).Count
    if ($expectationRows.Count -eq 0) {
        $acResults.Add((New-FKE2EAcResult -Id 'AC4' -Name '證據召回' -Status 'SKIP' -Measured '沒有可比對的情境' -Threshold '≥ 90%'))
    }
    else {
        $rate = [math]::Round(100.0 * $hits / $expectationRows.Count, 1)
        $missed = @($expectationRows | Where-Object { -not $_.Hit } | ForEach-Object { '{0} {1}/{2}' -f $_.Scenario, $_.Channel, $_.EventId })
        $detail = '依 expected/Sx.json，只計各情境時段內的事件（live＋vault 去重）'
        if ($missed.Count -gt 0) { $detail += ('；未命中：' + ($missed -join ', ')) }
        $acResults.Add((New-FKE2EAcResult -Id 'AC4' -Name '證據召回' -Status $(if ($rate -ge 90) { 'PASS' } else { 'FAIL' }) -Measured ('{0}%（{1}/{2}）' -f $rate, $hits, $expectationRows.Count) -Threshold '≥ 90%' -Detail $detail))
    }

    # artifact 層級的檢查（S4、S5）
    $artExp = Get-Content -LiteralPath (Join-Path -Path $expectedDir -ChildPath 'artifacts.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $artRows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($s in $scenarioRuns) {
        if ($s.Status -ne 'OK') { continue }
        $prop = $artExp.scenarios.PSObject.Properties[$s.Scenario]
        if (-not $prop) { continue }
        foreach ($r in @(Measure-FKE2EArtifactExpectation -ArtifactsRoot (Join-Path -Path $analysisRoot -ChildPath 'artifacts') -Scenario $s.Scenario -Entry @($prop.Value))) { $artRows.Add($r) }
    }
    $artifactRows = $artRows.ToArray()
    if ($artifactRows.Count -gt 0) {
        $artMiss = @($artifactRows | Where-Object { -not $_.Found })
        if ($artMiss.Count -gt 0) {
            $notes.Add(('Artifact 檢查未命中：{0}' -f (($artMiss | ForEach-Object { '{0} {1} 應含 {2}' -f $_.Scenario, $_.Artifact, $_.Contains }) -join '；')))
        }
    }

    # AC5：S6 清除 Security 後，vault 仍能取回 S1（4625）與 S2（4720）的事件
    $s6 = @($scenarioRuns | Where-Object { $_.Scenario -eq 'S6' })
    if ($s6.Count -eq 0 -or $s6[0].Status -ne 'OK') {
        $why = '本次未執行 S6'
        if ($s6.Count -gt 0) { $why = ('S6 狀態 {0}：{1}' -f $s6[0].Status, $s6[0].Detail) }
        $acResults.Add((New-FKE2EAcResult -Id 'AC5' -Name '抗清除' -Status $(if ($s6.Count -gt 0) { 'FAIL' } else { 'SKIP' }) -Measured '' -Threshold '清除後仍可從 vault 取回' -Detail $why))
    }
    else {
        $checks = @(
            [pscustomobject]@{ Scenario = 'S1'; EventId = 4625; Match = 'TargetUserName=fk_victim' },
            [pscustomobject]@{ Scenario = 'S2'; EventId = 4720; Match = 'TargetUserName=fk_backdoor' }
        )
        $parts = New-Object 'System.Collections.Generic.List[string]'
        $ac5Ok = $true
        $counted = 0
        foreach ($c in $checks) {
            $run = @($scenarioRuns | Where-Object { $_.Scenario -eq $c.Scenario -and $_.StartUtc -and $_.EndUtc })
            if ($run.Count -eq 0) { continue }
            $counted++
            $exp = @([pscustomobject]@{ channel = 'Security'; eventId = $c.EventId; minCount = 1; match = $c.Match })
            $ws = (ConvertTo-FKE2EUtc -Value $run[0].StartUtc) - $scenarioMarginBefore
            $we = (ConvertTo-FKE2EUtc -Value $run[0].EndUtc) + $scenarioMarginAfter
            $vaultRow = @(Measure-FKE2EExpectation -Scenario $c.Scenario -Expectation $exp -EventRecord $vaultEvents -WindowStartUtc $ws -WindowEndUtc $we)[0]
            $liveRow = @(Measure-FKE2EExpectation -Scenario $c.Scenario -Expectation $exp -EventRecord $liveEvents -WindowStartUtc $ws -WindowEndUtc $we)[0]
            $parts.Add(('{0} {1}：vault {2} 筆、live {3} 筆' -f $c.Scenario, $c.EventId, $vaultRow.Found, $liveRow.Found))
            if ($vaultRow.Found -lt 1) { $ac5Ok = $false }
        }
        $cleared = @($liveEvents | Where-Object { $_.Channel -eq 'Security' -and $_.EventId -eq 1102 }).Count
        $parts.Add(('live Security 1102（清除紀錄）{0} 筆' -f $cleared))
        if ($counted -eq 0) {
            $acResults.Add((New-FKE2EAcResult -Id 'AC5' -Name '抗清除' -Status 'SKIP' -Measured '' -Threshold '清除後仍可從 vault 取回' -Detail '本次未執行 S1／S2，沒有可取回的目標事件'))
        }
        else {
            $acResults.Add((New-FKE2EAcResult -Id 'AC5' -Name '抗清除' -Status $(if ($ac5Ok) { 'PASS' } else { 'FAIL' }) -Measured $(if ($ac5Ok) { '可取回' } else { '無法取回' }) -Threshold '清除後仍可從 vault 取回' -Detail ($parts -join '；')))
        }
    }

    # 依 AC 編號排序
    $sorted = @($acResults | Sort-Object -Property Id)
    $acResults.Clear()
    foreach ($r in $sorted) { $acResults.Add($r) }
}
catch {
    $notes.Add(('E2E 中斷：{0}' -f $_.Exception.Message))
    Write-Warning ('E2E 中斷：{0}' -f $_.Exception.Message)
    Write-Warning $_.ScriptStackTrace
    $acResults.Add((New-FKE2EAcResult -Id 'E2E' -Name '執行' -Status 'FAIL' -Measured '中斷' -Threshold '完整跑完' -Detail $_.Exception.Message))
}
finally {
    $password = $null

    # ---- 10. 清理 ----
    if (-not $NoCleanup) {
        Write-FKScenarioLine ''
        Write-FKE2EProgress '[8] 清理情境建立的項目' -Color Cyan
        foreach ($id in @('S1', 'S2', 'S4')) {
            if ($selected -notcontains $id) { continue }
            try { $null = & (Get-FKE2EScenarioScript -Id $id) -Cleanup }
            catch { Write-Warning ('{0} -Cleanup 失敗：{1}' -f $id, $_.Exception.Message) }
        }
    }
    else {
        $notes.Add('使用 -NoCleanup：fk_ 測試帳號、排程與 Run 機碼仍留在 VM 中。')
    }
    if (@($scenarioRuns | Where-Object { $_.Scenario -eq 'S6' -and $_.Status -ne 'Skipped' }).Count -gt 0) {
        $notes.Add('本次執行了 S6（已清除 Security log），請把 VM 還原到乾淨的快照再跑下一次。')
    }
    elseif (-not $SkipInstall) {
        $notes.Add('本次安裝了常駐保全（排程與 vault），請把 VM 還原到乾淨的快照再跑下一次。')
    }
}

# ---- 9. 結果 ----
$report = [pscustomobject]@{
    Overall      = (Get-FKE2EOverallStatus -AcResult $acResults.ToArray())
    Environment  = $environment
    Window       = [pscustomobject]@{ StartUtc = (Format-FKE2EUtc -Value $windowStart); EndUtc = (Format-FKE2EUtc -Value $windowEnd) }
    Scenarios    = $scenarioRuns.ToArray()
    AcResults    = $acResults.ToArray()
    Expectations = $expectationRows
    Artifacts    = $artifactRows
    Collection   = $(if ($collection) {
            [pscustomobject]@{
                Status         = $collection.Status
                DurationSec    = $collection.DurationSec
                ManifestSha256 = $collection.ManifestSha256
                PackageRoot    = $collection.PackageRoot
                PackagePath    = $collection.PackagePath
                Results        = @($collection.Results | ForEach-Object {
                        $o = $_
                        [pscustomobject]@{
                            Name   = $(if ($o.PSObject.Properties['Name']) { $o.Name } else { $null })
                            Channel = $(if ($o.PSObject.Properties['Channel']) { $o.Channel } else { $null })
                            Source = $(if ($o.PSObject.Properties['Source']) { $o.Source } else { $null })
                            Count  = $(if ($o.PSObject.Properties['EventCount']) { $o.EventCount } elseif ($o.PSObject.Properties['ItemCount']) { $o.ItemCount } else { $null })
                            Status = $o.Status
                        }
                    })
            }
        } else { $null })
    Notes        = $notes.ToArray()
    OutputRoot   = $OutputRoot
}

$jsonPath = Join-Path -Path $OutputRoot -ChildPath 'e2e-result.json'
$mdPath = Join-Path -Path $OutputRoot -ChildPath 'e2e-result.md'
$utf8NoBom = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false
[IO.File]::WriteAllText($jsonPath, ($report | ConvertTo-Json -Depth 6), $utf8NoBom)
[IO.File]::WriteAllText($mdPath, (ConvertTo-FKE2EMarkdown -Report $report), $utf8NoBom)

Write-FKScenarioLine ''
Write-FKScenarioLine '##### 結果 #####' -Color Cyan
Write-FKScenarioLine -Message ($report.AcResults | Format-Table -Property Id, Name, Status, Measured, Threshold -AutoSize | Out-String -Width 200)
foreach ($n in $report.Notes) { Write-FKScenarioLine ('  * {0}' -f $n) -Color Yellow }
$color = [ConsoleColor]::Green
if ($report.Overall -ne 'PASS') { $color = [ConsoleColor]::Red }
Write-FKScenarioLine ('整體結果：{0}' -f $report.Overall) -Color $color
Write-FKScenarioLine ('結果表（貼到 T13 Issue）：{0}' -f $mdPath) -Color Cyan
Write-FKScenarioLine ('完整結果：{0}' -f $jsonPath) -Color DarkGray

$report
if ($report.Overall -eq 'PASS') { $exitCode = 0 }
exit $exitCode
