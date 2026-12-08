#Requires -Version 5.1
<#
.SYNOPSIS
    T12 E2E 驗收量測的共用函式：讀取證據包中的事件、比對預期事件、計算 AC1–AC6、輸出報表。

.DESCRIPTION
    由 tests/e2e/Invoke-E2E.ps1 以 dot-source 載入；單元測試（tests/unit/E2E.Harness.Tests.ps1）也會載入它，
    所以本檔只放「判定與計算」邏輯，不執行任何攻擊模擬，也不改變系統狀態。
    需要讀系統的部分（Get-WinEvent、Get-ScheduledTaskInfo）都包在獨立函式裡，方便單元測試 Mock。

      讀取
        Read-FKE2EEvtx                  讀一個 .evtx，轉成事件記錄物件（Channel、EventId、TimeUtc、RecordId、Xml…）
        Get-FKE2EPackageEvent           讀證據包 evtx/live 與 evtx/vault 下的所有事件
        Select-FKE2EUniqueEvent         以 Channel＋RecordId＋時間＋EventId 去重（vault 相鄰備份重疊 5 分鐘）
      比對
        Read-FKE2EJsonArray             讀 expected/Sx.json 並逐筆輸出（避開 PS 5.1 ConvertFrom-Json 的陣列包裝）
        ConvertFrom-FKE2EMatch          把 expected 的 match 字串（"A=x;B=y"）拆成條件
        Get-FKE2EEventField             取出事件 XML 中的 System、EventData、UserData 欄位
        Test-FKE2EEventMatch            事件是否符合全部條件
        Measure-FKE2EExpectation        AC4：逐條計算 expected/Sx.json 的命中數
        Measure-FKE2EArtifactExpectation  expected/artifacts.json 的字串檢查
      量測
        Test-FKE2ETimeWindow            AC2：事件是否 100% 落在 [StartUtc, EndUtc]
        Measure-FKE2ESizeReduction      AC3：證據包 live EVTX 比整檔複製小多少
        Test-FKE2EVaultBackupComplete   依 vault 的 action_log.jsonl 判斷一次備份是否已處理完所有 channel
        New-FKE2EAcResult               一列 AC 結果
        ConvertTo-FKE2EMarkdown         把整份結果轉成可貼到 Issue 的 Markdown

.NOTES
    時間一律以 UTC 處理（ARCHITECTURE.md 第 3 節）。本檔不需要系統管理員權限。
#>

Set-StrictMode -Version 2.0

$script:FKE2EIsoFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"

function ConvertTo-FKE2EUtc {
    <#
    .SYNOPSIS
        把 [datetime] 或 ISO 8601 字串（time.json 的 "2026-11-20T03:15:02Z"）轉成 Kind = Utc 的 [datetime]。
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory = $true)][AllowNull()][object]$Value)

    if ($null -eq $Value) { throw 'ConvertTo-FKE2EUtc：時間不得為 $null。' }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc)
    }
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    return [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, $styles)
}

function Format-FKE2EUtc {
    <# 以 ISO 8601（…Z）格式輸出 UTC 時間；$null 回傳空字串。 #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    return (ConvertTo-FKE2EUtc -Value $Value).ToString($script:FKE2EIsoFormat, [Globalization.CultureInfo]::InvariantCulture)
}

function Read-FKE2EJsonArray {
    <#
    .SYNOPSIS
        讀取 JSON 陣列檔（例如 expected/Sx.json），逐筆輸出陣列中的元素。
    .DESCRIPTION
        PowerShell 5.1 的 ConvertFrom-Json 會把 JSON 陣列當成「一個」物件輸出到管線，
        直接寫 @(Get-Content … | ConvertFrom-Json) 會得到「只有一個元素、而那個元素是整個陣列」的結果
        （VM 實測時 AC4 因此當掉）。本函式先存進變數再展開，呼叫端用 @(Read-FKE2EJsonArray …) 即可。
        檔案內容是單一物件時，輸出該物件一次。
    .PARAMETER Path
        JSON 檔路徑（UTF-8，可有 BOM）。
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    $parsed = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($item in @($parsed)) { $item }
}

function ConvertFrom-FKE2EChannelFileName {
    <# 把證據包檔名中的 channel 安全名稱（/ → %4）還原成 channel 名稱。 #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][string]$Name)
    return $Name.Replace('%4', '/')
}

# ---------------------------------------------------------------------------
# 讀取
# ---------------------------------------------------------------------------

function Read-FKE2EEvtx {
    <#
    .SYNOPSIS
        讀一個 .evtx 檔，回傳事件記錄物件陣列。檔案中沒有事件時回傳空陣列，不 throw。
    .PARAMETER Path
        .evtx 檔完整路徑。
    .PARAMETER Source
        'Live' 或 'Vault'，原樣放進每筆記錄。
    .PARAMETER FallbackChannel
        事件本身沒有 LogName 時使用的 channel 名稱（通常由檔名推得）。
    .OUTPUTS
        [pscustomobject] @{ Channel; EventId; TimeUtc; RecordId; Source; File; Xml }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet('Live', 'Vault')][string]$Source,
        [string]$FallbackChannel = ''
    )

    try {
        $events = @(Get-WinEvent -Path $Path -ErrorAction Stop)
    }
    catch {
        # 空的 .evtx（例如時段內沒有事件）會丟出 NoMatchingEventsFound，視為 0 筆
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { return @() }
        throw
    }

    foreach ($e in $events) {
        $channel = $e.LogName
        if ([string]::IsNullOrEmpty($channel)) { $channel = $FallbackChannel }
        [pscustomobject]@{
            Channel  = $channel
            EventId  = [int]$e.Id
            TimeUtc  = $e.TimeCreated.ToUniversalTime()
            RecordId = $e.RecordId
            Source   = $Source
            File     = $Path
            Xml      = $e.ToXml()
        }
    }
}

function Get-FKE2EPackageEvent {
    <#
    .SYNOPSIS
        讀取證據包中所有 EVTX 的事件：evtx/live/*.evtx（Source = Live）與 evtx/vault/<Channel>/*.evtx（Source = Vault）。
    .PARAMETER PackageRoot
        證據包根目錄（明文或解密後的目錄）。
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$PackageRoot)

    $liveDir = Join-Path -Path $PackageRoot -ChildPath 'evtx\live'
    if (Test-Path -LiteralPath $liveDir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $liveDir -Filter '*.evtx' -File)) {
            Read-FKE2EEvtx -Path $f.FullName -Source 'Live' -FallbackChannel (ConvertFrom-FKE2EChannelFileName -Name $f.BaseName)
        }
    }

    $vaultDir = Join-Path -Path $PackageRoot -ChildPath 'evtx\vault'
    if (Test-Path -LiteralPath $vaultDir) {
        foreach ($d in @(Get-ChildItem -LiteralPath $vaultDir -Directory)) {
            foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.evtx' -File)) {
                Read-FKE2EEvtx -Path $f.FullName -Source 'Vault' -FallbackChannel (ConvertFrom-FKE2EChannelFileName -Name $d.Name)
            }
        }
    }
}

function Select-FKE2EUniqueEvent {
    <#
    .SYNOPSIS
        去除重複事件。vault 相鄰兩份備份會重疊 5 分鐘（ARCHITECTURE.md 第 5 節），live 與 vault 也可能有同一筆事件。
    .DESCRIPTION
        以 Channel＋RecordId＋TimeUtc＋EventId 當作同一筆事件的鍵；保留第一次出現的那筆（呼叫端可先排 Live 再排 Vault）。
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$EventRecord)

    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($e in $EventRecord) {
        $key = '{0}|{1}|{2}|{3}' -f $e.Channel, $e.RecordId, ([datetime]$e.TimeUtc).Ticks, $e.EventId
        if ($seen.Add($key)) { $e }
    }
}

# ---------------------------------------------------------------------------
# 比對
# ---------------------------------------------------------------------------

function ConvertFrom-FKE2EMatch {
    <#
    .SYNOPSIS
        把 expected 清單的 match 字串拆成條件陣列。
    .DESCRIPTION
        格式為以 ; 分隔的「欄位=值」（tests/e2e/README.md）。空字串或只有空白表示沒有條件。
        值可以包含 =（只以第一個 = 切開）。沒有 = 的片段視為格式錯誤並 throw。
    .OUTPUTS
        [pscustomobject] @{ Field; Value }
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Match)

    if ([string]::IsNullOrWhiteSpace($Match)) { return }
    foreach ($part in $Match.Split(';')) {
        $p = $part.Trim()
        if ($p.Length -eq 0) { continue }
        $idx = $p.IndexOf('=')
        if ($idx -lt 1) { throw "match 條件格式錯誤（應為 欄位=值）：'$p'" }
        [pscustomobject]@{
            Field = $p.Substring(0, $idx).Trim()
            Value = $p.Substring($idx + 1).Trim()
        }
    }
}

function Get-FKE2EEventField {
    <#
    .SYNOPSIS
        從事件 XML 取出可比對的欄位（名稱／值）。
    .DESCRIPTION
        - System 底下的每個子元素：名稱 = 元素名稱（例如 EventID、Computer），值 = 內文。
        - EventData/Data：名稱 = Name 屬性（例如 TargetUserName）；沒有 Name 的 Data 以 "Data" 為名稱。
        - UserData：所有「沒有子元素」的元素，名稱 = 元素名稱，值 = 內文（例如 TaskScheduler 的 TaskName）。
        其他區段（RenderingInfo 等）不列入。
    .OUTPUTS
        [pscustomobject] @{ Name; Value }
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Xml)

    $doc = New-Object -TypeName System.Xml.XmlDocument
    $doc.LoadXml($Xml)

    foreach ($section in $doc.DocumentElement.ChildNodes) {
        if ($section.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
        switch ($section.LocalName) {
            'System' {
                foreach ($n in $section.ChildNodes) {
                    if ($n.NodeType -eq [System.Xml.XmlNodeType]::Element) {
                        [pscustomobject]@{ Name = $n.LocalName; Value = $n.InnerText }
                    }
                }
            }
            'EventData' {
                foreach ($n in $section.ChildNodes) {
                    if ($n.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
                    $name = $n.GetAttribute('Name')
                    if ([string]::IsNullOrEmpty($name)) { $name = $n.LocalName }
                    [pscustomobject]@{ Name = $name; Value = $n.InnerText }
                }
            }
            'UserData' {
                $stack = New-Object 'System.Collections.Generic.Stack[System.Xml.XmlNode]'
                foreach ($n in $section.ChildNodes) { $stack.Push($n) }
                while ($stack.Count -gt 0) {
                    $n = $stack.Pop()
                    if ($n.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
                    $childElements = @($n.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
                    if ($childElements.Count -eq 0) {
                        [pscustomobject]@{ Name = $n.LocalName; Value = $n.InnerText }
                    }
                    else {
                        foreach ($c in $childElements) { $stack.Push($c) }
                    }
                }
            }
        }
    }
}

function Test-FKE2EEventMatch {
    <#
    .SYNOPSIS
        事件是否符合全部條件：每個條件都要有同名欄位（不分大小寫），且欄位值包含條件值（不分大小寫、子字串）。
    .PARAMETER Field
        Get-FKE2EEventField 的輸出。
    .PARAMETER Condition
        ConvertFrom-FKE2EMatch 的輸出；空陣列表示沒有條件，一律回傳 $true。
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Field,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Condition
    )

    foreach ($c in $Condition) {
        $hit = $false
        foreach ($f in $Field) {
            if ([string]::Equals($f.Name, $c.Field, [StringComparison]::OrdinalIgnoreCase) -and
                $null -ne $f.Value -and
                ([string]$f.Value).IndexOf($c.Value, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $hit = $true
                break
            }
        }
        if (-not $hit) { return $false }
    }
    return $true
}

function Measure-FKE2EExpectation {
    <#
    .SYNOPSIS
        AC4：計算一個情境的每條預期事件在證據包中命中幾筆。
    .DESCRIPTION
        只計算 TimeUtc 落在 [WindowStartUtc, WindowEndUtc] 的事件（通常是該情境的起訖時間加上少許邊界），
        避免把其他情境或背景活動的同 ID 事件算進來。呼叫端應先用 Select-FKE2EUniqueEvent 去重。
    .PARAMETER Scenario
        情境代號（S1…S6），原樣放進結果。
    .PARAMETER Expectation
        expected/Sx.json 的內容（channel、eventId、minCount、match、note）。
    .PARAMETER Event
        證據包中的事件記錄（Live 與 Vault 皆可）。
    .OUTPUTS
        每條預期一筆 [pscustomobject] @{ Scenario; Channel; EventId; Match; MinCount; Found; LiveFound; VaultFound; Hit; Note }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Scenario,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Expectation,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$EventRecord,
        [Parameter(Mandatory = $true)][datetime]$WindowStartUtc,
        [Parameter(Mandatory = $true)][datetime]$WindowEndUtc
    )

    $start = ConvertTo-FKE2EUtc -Value $WindowStartUtc
    $end = ConvertTo-FKE2EUtc -Value $WindowEndUtc

    foreach ($exp in $Expectation) {
        $conditions = @(ConvertFrom-FKE2EMatch -Match ([string]$exp.match))
        $live = 0
        $vault = 0
        foreach ($e in $EventRecord) {
            if ($e.EventId -ne [int]$exp.eventId) { continue }
            if (-not [string]::Equals($e.Channel, [string]$exp.channel, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $t = ConvertTo-FKE2EUtc -Value $e.TimeUtc
            if ($t -lt $start -or $t -gt $end) { continue }
            if ($conditions.Count -gt 0) {
                $fields = @(Get-FKE2EEventField -Xml $e.Xml)
                if (-not (Test-FKE2EEventMatch -Field $fields -Condition $conditions)) { continue }
            }
            if ($e.Source -eq 'Vault') { $vault++ } else { $live++ }
        }
        $found = $live + $vault
        $note = ''
        if ($exp.PSObject.Properties['note']) { $note = [string]$exp.note }
        [pscustomobject]@{
            Scenario   = $Scenario
            Channel    = [string]$exp.channel
            EventId    = [int]$exp.eventId
            Match      = [string]$exp.match
            MinCount   = [int]$exp.minCount
            Found      = $found
            LiveFound  = $live
            VaultFound = $vault
            Hit        = ($found -ge [int]$exp.minCount)
            Note       = $note
        }
    }
}

function Measure-FKE2EArtifactExpectation {
    <#
    .SYNOPSIS
        expected/artifacts.json：證據包 artifacts/ 下的 JSON 是否含指定字串（不分大小寫）。
    .PARAMETER ArtifactsRoot
        證據包的 artifacts 目錄。
    .PARAMETER Scenario
        情境代號。
    .PARAMETER Entry
        該情境在 artifacts.json 中的項目（artifact、contains、note）。
    .OUTPUTS
        [pscustomobject] @{ Scenario; Artifact; Contains; Exists; Found; Note }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ArtifactsRoot,
        [Parameter(Mandatory = $true)][string]$Scenario,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Entry
    )

    foreach ($item in $Entry) {
        $path = Join-Path -Path $ArtifactsRoot -ChildPath ([string]$item.artifact)
        $exists = Test-Path -LiteralPath $path -PathType Leaf
        $found = $false
        if ($exists) {
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $found = $text.IndexOf([string]$item.contains, [StringComparison]::OrdinalIgnoreCase) -ge 0
        }
        $note = ''
        if ($item.PSObject.Properties['note']) { $note = [string]$item.note }
        [pscustomobject]@{
            Scenario = $Scenario
            Artifact = [string]$item.artifact
            Contains = [string]$item.contains
            Exists   = $exists
            Found    = $found
            Note     = $note
        }
    }
}

# ---------------------------------------------------------------------------
# 量測
# ---------------------------------------------------------------------------

function Test-FKE2ETimeWindow {
    <#
    .SYNOPSIS
        AC2：檢查事件是否全部落在 [StartUtc, EndUtc]（含兩端）。
    .OUTPUTS
        [pscustomobject] @{ Total; InWindow; OutOfWindow; EarliestUtc; LatestUtc; Samples }
        Samples 最多列 5 筆時段外的事件（Channel、EventId、TimeUtc）。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$EventRecord,
        [Parameter(Mandatory = $true)][datetime]$StartUtc,
        [Parameter(Mandatory = $true)][datetime]$EndUtc
    )

    $start = ConvertTo-FKE2EUtc -Value $StartUtc
    $end = ConvertTo-FKE2EUtc -Value $EndUtc
    $out = New-Object 'System.Collections.Generic.List[object]'
    $earliest = $null
    $latest = $null
    foreach ($e in $EventRecord) {
        $t = ConvertTo-FKE2EUtc -Value $e.TimeUtc
        if ($null -eq $earliest -or $t -lt $earliest) { $earliest = $t }
        if ($null -eq $latest -or $t -gt $latest) { $latest = $t }
        if ($t -lt $start -or $t -gt $end) { $out.Add($e) }
    }
    $samples = @($out | Select-Object -First 5 | ForEach-Object {
            [pscustomobject]@{ Channel = $_.Channel; EventId = $_.EventId; TimeUtc = (Format-FKE2EUtc -Value $_.TimeUtc) }
        })
    return [pscustomobject]@{
        Total       = @($EventRecord).Count
        InWindow    = @($EventRecord).Count - $out.Count
        OutOfWindow = $out.Count
        EarliestUtc = $earliest
        LatestUtc   = $latest
        Samples     = $samples
    }
}

function Measure-FKE2ESizeReduction {
    <#
    .SYNOPSIS
        AC3：證據包 evtx/live 的總大小 與 直接複製同一組 channel 原始 .evtx 的總大小相比，縮小了幾 %。
    .OUTPUTS
        [pscustomobject] @{ PackageBytes; FullCopyBytes; ReductionPct }；FullCopyBytes 為 0 時 ReductionPct 為 $null。
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][long]$PackageBytes,
        [Parameter(Mandatory = $true)][long]$FullCopyBytes
    )
    $pct = $null
    if ($FullCopyBytes -gt 0) {
        $pct = [math]::Round((1 - ($PackageBytes / [double]$FullCopyBytes)) * 100, 1)
    }
    return [pscustomobject]@{
        PackageBytes  = $PackageBytes
        FullCopyBytes = $FullCopyBytes
        ReductionPct  = $pct
    }
}

function Get-FKE2EFullLogSize {
    <#
    .SYNOPSIS
        AC3 的基準：目前 winevt\Logs 中每個 channel 原始 .evtx 檔的大小（等同 IT 人員整檔複製會拿到的大小）。
    .DESCRIPTION
        使用 Get-WinEvent -ListLog 的 LogFilePath；檔案不存在或 channel 不存在時略過（Bytes = $null）。
    .OUTPUTS
        每個 channel 一筆 [pscustomobject] @{ Channel; Path; Bytes }
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string[]]$Channel)

    foreach ($ch in $Channel) {
        $info = Get-WinEvent -ListLog $ch -ErrorAction SilentlyContinue
        $bytes = $null
        $path = $null
        if ($info) {
            $path = [Environment]::ExpandEnvironmentVariables([string]$info.LogFilePath)
            if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) {
                $bytes = (Get-Item -LiteralPath $path).Length
            }
        }
        [pscustomobject]@{ Channel = $ch; Path = $path; Bytes = $bytes }
    }
}

function Test-FKE2EVaultBackupComplete {
    <#
    .SYNOPSIS
        依 vault 根目錄的 action_log.jsonl 判斷「SinceUtc 之後開始的那次備份」是否已處理完所有 channel。
    .DESCRIPTION
        Invoke-FKVaultBackup 每處理完一個 channel（OK、Failed 或 Skipped）就寫一行
        {"timeUtc":…,"action":"VaultBackup","target":<channel>,"status":…}。
        所有設定中的 channel 都出現 timeUtc ≥ SinceUtc 的 VaultBackup 紀錄，就表示這次備份已經跑完。
        不使用 Get-ScheduledTask：VM 實測時它一次要 20 秒，E2E 還曾卡在這一步。
        無法解析的行（例如正在寫入的最後一行）略過。
    .PARAMETER Line
        action_log.jsonl 的內容（每行一筆）。
    .PARAMETER SinceUtc
        只計算這個時間（含）之後的紀錄。
    .PARAMETER Channel
        設定中的 channel 清單。
    .OUTPUTS
        [pscustomobject] @{ Complete; Seen; Missing; Failed }
    #>
    [CmdletBinding()]
    param(
        # AllowNull：action_log.jsonl 還沒建立時，呼叫端讀到的是「空陣列」，PS 5.1 經函式回傳後會變成 $null
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][string[]]$Line,
        [Parameter(Mandatory = $true)][datetime]$SinceUtc,
        [Parameter(Mandatory = $true)][string[]]$Channel
    )

    if ($null -eq $Line) { $Line = @() }
    $since = ConvertTo-FKE2EUtc -Value $SinceUtc
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $failed = New-Object 'System.Collections.Generic.List[string]'
    foreach ($l in $Line) {
        if ([string]::IsNullOrWhiteSpace($l)) { continue }
        try { $o = ConvertFrom-Json -InputObject $l -ErrorAction Stop } catch { continue }
        if ($null -eq $o -or -not $o.PSObject.Properties['action'] -or [string]$o.action -ne 'VaultBackup') { continue }
        if (-not $o.PSObject.Properties['timeUtc'] -or -not $o.PSObject.Properties['target']) { continue }
        try { $t = ConvertTo-FKE2EUtc -Value ([string]$o.timeUtc) } catch { continue }
        if ($t -lt $since) { continue }
        $null = $seen.Add([string]$o.target)
        if ($o.PSObject.Properties['status'] -and [string]$o.status -eq 'Failed') { $failed.Add([string]$o.target) }
    }
    $missing = @($Channel | Where-Object { -not $seen.Contains($_) })
    return [pscustomobject]@{
        Complete = ($missing.Count -eq 0)
        Seen     = @($seen)
        Missing  = $missing
        Failed   = $failed.ToArray()
    }
}

function New-FKE2EAcResult {
    <#
    .SYNOPSIS
        建立一列驗收結果。Status：PASS、FAIL、SKIP（本次沒有量測條件）、MANUAL（自動部分通過，仍需人工量測）。
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = '只建立物件，不改變系統狀態')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][ValidateSet('PASS', 'FAIL', 'SKIP', 'MANUAL')][string]$Status,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Measured,
        [Parameter(Mandatory = $true)][string]$Threshold,
        [AllowEmptyString()][string]$Detail = ''
    )
    return [pscustomobject]@{
        Id        = $Id
        Name      = $Name
        Status    = $Status
        Measured  = $Measured
        Threshold = $Threshold
        Detail    = $Detail
    }
}

function Get-FKE2EOverallStatus {
    <#
    .SYNOPSIS
        整體結果：任何 FAIL → FAIL；否則有 MANUAL → PASS（需補人工量測）；否則 PASS。全部 SKIP 時為 SKIP。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$AcResult)

    $statuses = @($AcResult | ForEach-Object { $_.Status })
    if ($statuses -contains 'FAIL') { return 'FAIL' }
    if (@($statuses | Where-Object { $_ -ne 'SKIP' }).Count -eq 0) { return 'SKIP' }
    return 'PASS'
}

function ConvertTo-FKE2EMarkdownCell {
    <# 讓字串可以安全地放進 Markdown 表格（跳脫 |、換行改空白）。 #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    return ([string]$Value).Replace('|', '\|').Replace("`r", ' ').Replace("`n", ' ')
}

function ConvertTo-FKE2EMarkdown {
    <#
    .SYNOPSIS
        把 Invoke-E2E.ps1 的結果物件轉成 Markdown（貼到 T13 Issue 用）。
    .PARAMETER Report
        Invoke-E2E.ps1 產生的結果物件（Environment、Window、Scenarios、AcResults、Expectations、Artifacts、Collection）。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][object]$Report)

    $sb = New-Object -TypeName System.Text.StringBuilder
    $cell = { param($v) ConvertTo-FKE2EMarkdownCell -Value $v }
    $taipei = {
        param($v)
        if ($null -eq $v -or [string]$v -eq '') { return '' }
        (ConvertTo-FKE2EUtc -Value $v).AddHours(8).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + ' (+08:00)'
    }

    $envInfo = $Report.Environment
    $null = $sb.AppendLine('## ForensiKit E2E 結果（T12 `Invoke-E2E.ps1`）')
    $null = $sb.AppendLine('')
    $null = $sb.AppendLine(('**整體結果：{0}**' -f $Report.Overall))
    $null = $sb.AppendLine('')
    $null = $sb.AppendLine('| 項目 | 值 |')
    $null = $sb.AppendLine('|---|---|')
    $null = $sb.AppendLine(('| 電腦名稱 | {0} |' -f (& $cell $envInfo.ComputerName)))
    $null = $sb.AppendLine(('| 作業系統 | {0} |' -f (& $cell $envInfo.OsVersion)))
    $null = $sb.AppendLine(('| PowerShell | {0} |' -f (& $cell $envInfo.PSVersion)))
    $null = $sb.AppendLine(('| Commit | {0} |' -f (& $cell $envInfo.Commit)))
    $null = $sb.AppendLine(('| Sysmon | {0} |' -f (& $cell $envInfo.Sysmon)))
    $null = $sb.AppendLine(('| 執行時間（UTC） | {0} |' -f (& $cell $envInfo.RunAtUtc)))
    $null = $sb.AppendLine(('| 匯出時段（UTC） | {0} ～ {1} |' -f (& $cell $Report.Window.StartUtc), (& $cell $Report.Window.EndUtc)))
    $null = $sb.AppendLine(('| 匯出時段（台灣） | {0} ～ {1} |' -f (& $taipei $Report.Window.StartUtc), (& $taipei $Report.Window.EndUtc)))
    $null = $sb.AppendLine('')

    $null = $sb.AppendLine('### 驗收標準')
    $null = $sb.AppendLine('')
    $null = $sb.AppendLine('| AC | 項目 | 結果 | 量測值 | 門檻 | 說明 |')
    $null = $sb.AppendLine('|---|---|---|---|---|---|')
    foreach ($r in @($Report.AcResults)) {
        $null = $sb.AppendLine(('| {0} | {1} | **{2}** | {3} | {4} | {5} |' -f (& $cell $r.Id), (& $cell $r.Name), (& $cell $r.Status), (& $cell $r.Measured), (& $cell $r.Threshold), (& $cell $r.Detail)))
    }
    $null = $sb.AppendLine('')
    $null = $sb.AppendLine('> AC7（與手動複製、KAPE 比較）與 AC8（講師審閱）不在本腳本範圍，見 T17、T19。')
    $null = $sb.AppendLine('')

    $null = $sb.AppendLine('### 情境執行')
    $null = $sb.AppendLine('')
    $null = $sb.AppendLine('| 情境 | 狀態 | 開始（UTC） | 結束（UTC） | 說明 |')
    $null = $sb.AppendLine('|---|---|---|---|---|')
    foreach ($s in @($Report.Scenarios)) {
        $null = $sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} |' -f (& $cell $s.Scenario), (& $cell $s.Status), (& $cell $s.StartUtc), (& $cell $s.EndUtc), (& $cell $s.Detail)))
    }
    $null = $sb.AppendLine('')

    $null = $sb.AppendLine('### AC4 預期事件明細')
    $null = $sb.AppendLine('')
    $null = $sb.AppendLine('| 情境 | Channel | EventID | 條件 | 至少 | 命中（live / vault） | 結果 |')
    $null = $sb.AppendLine('|---|---|---|---|---|---|---|')
    foreach ($x in @($Report.Expectations)) {
        $mark = 'MISS'
        if ($x.Hit) { $mark = 'HIT' }
        $null = $sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} | {5}（{6} / {7}） | {8} |' -f (& $cell $x.Scenario), (& $cell $x.Channel), $x.EventId, (& $cell $x.Match), $x.MinCount, $x.Found, $x.LiveFound, $x.VaultFound, $mark))
    }
    $null = $sb.AppendLine('')

    if (@($Report.Artifacts).Count -gt 0) {
        $null = $sb.AppendLine('### Artifact 檢查（expected/artifacts.json）')
        $null = $sb.AppendLine('')
        $null = $sb.AppendLine('| 情境 | Artifact | 應包含 | 結果 |')
        $null = $sb.AppendLine('|---|---|---|---|')
        foreach ($a in @($Report.Artifacts)) {
            $mark = 'MISS'
            if ($a.Found) { $mark = 'HIT' }
            elseif (-not $a.Exists) { $mark = 'MISS（檔案不存在）' }
            $null = $sb.AppendLine(('| {0} | {1} | {2} | {3} |' -f (& $cell $a.Scenario), (& $cell $a.Artifact), (& $cell $a.Contains), $mark))
        }
        $null = $sb.AppendLine('')
    }

    if ($Report.Collection) {
        $null = $sb.AppendLine('### Invoke-ForensiKit 回傳')
        $null = $sb.AppendLine('')
        $null = $sb.AppendLine(('- Status：{0}；DurationSec：{1}；ManifestSha256：`{2}`' -f (& $cell $Report.Collection.Status), $Report.Collection.DurationSec, (& $cell $Report.Collection.ManifestSha256)))
        $nonOk = @($Report.Collection.Results | Where-Object { $_.Status -ne 'OK' })
        if ($nonOk.Count -gt 0) {
            $null = $sb.AppendLine('- 非 OK 的項目：')
            foreach ($r in $nonOk) {
                $name = $r.Name
                if (-not $name) { $name = ('{0} ({1})' -f $r.Channel, $r.Source) }
                $null = $sb.AppendLine(('  - {0}：{1}' -f (& $cell $name), (& $cell $r.Status)))
            }
        }
        $null = $sb.AppendLine('')
    }

    if (@($Report.Notes).Count -gt 0) {
        $null = $sb.AppendLine('### 備註')
        $null = $sb.AppendLine('')
        foreach ($n in @($Report.Notes)) { $null = $sb.AppendLine(('- {0}' -f $n)) }
        $null = $sb.AppendLine('')
    }
    return $sb.ToString()
}
