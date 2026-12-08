<#
    T12：E2E 驗收量測函式（tests/e2e/lib/FKE2E.Common.ps1）的單元測試。

    安全：只測「判定與計算」邏輯，事件一律用假資料或 Mock Get-WinEvent，不執行任何攻擊模擬情境。
    唯一會實際呼叫 Invoke-E2E.ps1 的測試，是確認它在「沒有測試 VM 標記檔」的電腦上會立刻拒絕執行
    （標記檔存在時，也就是在測試 VM 內，該測試自動 Skip，避免在 CI 以外的地方誤跑完整 E2E）。
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '..\e2e\lib\FKE2E.Common.ps1')

    $script:Ns = 'http://schemas.microsoft.com/win/2004/08/events/event'

    function New-TestEventXml {
        param([int]$EventId, [string]$Channel, [hashtable]$Data = @{}, [string]$UserDataXml = '')
        $dataXml = ($Data.GetEnumerator() | ForEach-Object { '<Data Name="{0}">{1}</Data>' -f $_.Key, [Security.SecurityElement]::Escape([string]$_.Value) }) -join ''
        $body = if ($UserDataXml) { "<UserData>$UserDataXml</UserData>" } else { "<EventData>$dataXml</EventData>" }
        return ('<Event xmlns="{0}"><System><Provider Name="Test"/><EventID>{1}</EventID><Channel>{2}</Channel><Computer>WIN11-TEST</Computer></System>{3}</Event>' -f $script:Ns, $EventId, $Channel, $body)
    }

    function New-TestEvent {
        param([int]$EventId, [string]$Channel = 'Security', [datetime]$TimeUtc, [long]$RecordId = 1,
            [string]$Source = 'Live', [hashtable]$Data = @{}, [string]$UserDataXml = '')
        [pscustomobject]@{
            Channel  = $Channel
            EventId  = $EventId
            TimeUtc  = [datetime]::SpecifyKind($TimeUtc, 'Utc')
            RecordId = $RecordId
            Source   = $Source
            File     = 'x.evtx'
            Xml      = (New-TestEventXml -EventId $EventId -Channel $Channel -Data $Data -UserDataXml $UserDataXml)
        }
    }

    $script:T0 = [datetime]::SpecifyKind([datetime]'2026-11-20 03:15:00', 'Utc')
}

Describe 'ConvertTo-FKE2EUtc / Format-FKE2EUtc' {
    It '把 time.json 的 ISO 字串轉成 Kind = Utc' {
        $d = ConvertTo-FKE2EUtc -Value '2026-11-20T03:15:02Z'
        $d.Kind | Should -Be 'Utc'
        $d.Hour | Should -Be 3
        $d.Second | Should -Be 2
    }
    It 'Unspecified 視為 UTC，Local 轉成 UTC' {
        (ConvertTo-FKE2EUtc -Value ([datetime]'2026-11-20 03:15:00')).Hour | Should -Be 3
        $local = [datetime]::SpecifyKind([datetime]'2026-11-20 11:15:00', 'Local')
        (ConvertTo-FKE2EUtc -Value $local) | Should -Be $local.ToUniversalTime()
    }
    It '格式為 yyyy-MM-ddTHH:mm:ssZ，$null 為空字串' {
        Format-FKE2EUtc -Value $script:T0 | Should -Be '2026-11-20T03:15:00Z'
        Format-FKE2EUtc -Value $null | Should -Be ''
    }
}

Describe 'Read-FKE2EJsonArray（PS 5.1 的 ConvertFrom-Json 陣列包裝，VM 實測時 AC4 曾因此當掉）' {
    It 'JSON 陣列逐筆輸出，每筆的欄位是單一值而不是陣列' {
        $p = Join-Path $TestDrive 'arr.json'
        [IO.File]::WriteAllText($p, '[{"channel":"Security","eventId":4625},{"channel":"Security","eventId":4624}]')
        $r = @(Read-FKE2EJsonArray -Path $p)
        $r.Count | Should -Be 2
        [int]$r[0].eventId | Should -Be 4625
        [int]$r[1].eventId | Should -Be 4624
    }
    It '單一物件時輸出一筆' {
        $p = Join-Path $TestDrive 'one.json'
        [IO.File]::WriteAllText($p, '{"channel":"Security","eventId":1102}')
        $r = @(Read-FKE2EJsonArray -Path $p)
        $r.Count | Should -Be 1
        [int]$r[0].eventId | Should -Be 1102
    }
    It '可讀 UTF-8 with BOM' {
        $p = Join-Path $TestDrive 'bom.json'
        [IO.File]::WriteAllText($p, '[{"eventId":1}]', (New-Object Text.UTF8Encoding $true))
        [int]@(Read-FKE2EJsonArray -Path $p)[0].eventId | Should -Be 1
    }
    It 'repo 中每個 expected/Sx.json 都能直接交給 Measure-FKE2EExpectation（每條預期一筆結果）' {
        $files = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '..\e2e\expected') -Filter 'S*.json' -File)
        $files.Count | Should -BeGreaterThan 0
        foreach ($f in $files) {
            $exp = @(Read-FKE2EJsonArray -Path $f.FullName)
            $exp.Count | Should -BeGreaterThan 0 -Because $f.Name
            $rows = @(Measure-FKE2EExpectation -Scenario $f.BaseName -Expectation $exp -EventRecord @() -WindowStartUtc $script:T0 -WindowEndUtc $script:T0.AddMinutes(1))
            $rows.Count | Should -Be $exp.Count -Because $f.Name
            foreach ($row in $rows) { $row.EventId | Should -BeOfType [int] }
        }
    }
}

Describe 'ConvertFrom-FKE2EMatch' {
    It '空字串或空白沒有條件' {
        @(ConvertFrom-FKE2EMatch -Match '').Count | Should -Be 0
        @(ConvertFrom-FKE2EMatch -Match '   ').Count | Should -Be 0
    }
    It '以 ; 分隔多個條件並去除空白' {
        $c = @(ConvertFrom-FKE2EMatch -Match 'TargetUserName=fk_victim; LogonType=3;')
        $c.Count | Should -Be 2
        $c[0].Field | Should -Be 'TargetUserName'
        $c[0].Value | Should -Be 'fk_victim'
        $c[1].Field | Should -Be 'LogonType'
        $c[1].Value | Should -Be '3'
    }
    It '值中可以有 =（只以第一個 = 切開）' {
        $c = @(ConvertFrom-FKE2EMatch -Match 'CommandLine=a=b')
        $c[0].Value | Should -Be 'a=b'
    }
    It '沒有 = 的片段 throw' {
        { ConvertFrom-FKE2EMatch -Match 'TargetUserName' } | Should -Throw
        { ConvertFrom-FKE2EMatch -Match '=x' } | Should -Throw
    }
}

Describe 'Get-FKE2EEventField' {
    It '取出 System 子元素與 EventData 的 Data Name' {
        $xml = New-TestEventXml -EventId 4625 -Channel 'Security' -Data @{ TargetUserName = 'fk_victim'; LogonType = '3' }
        $f = @(Get-FKE2EEventField -Xml $xml)
        ($f | Where-Object Name -eq 'EventID').Value | Should -Be '4625'
        ($f | Where-Object Name -eq 'Channel').Value | Should -Be 'Security'
        ($f | Where-Object Name -eq 'TargetUserName').Value | Should -Be 'fk_victim'
        ($f | Where-Object Name -eq 'LogonType').Value | Should -Be '3'
    }
    It 'UserData 取出所有葉節點（例如 1102 的 SubjectUserName）' {
        $ud = '<LogFileCleared xmlns="http://manifests.microsoft.com/win/2004/08/windows/eventlog"><SubjectUserSid>S-1-5-21-1</SubjectUserSid><SubjectUserName>analyst</SubjectUserName></LogFileCleared>'
        $xml = New-TestEventXml -EventId 1102 -Channel 'Security' -UserDataXml $ud
        $f = @(Get-FKE2EEventField -Xml $xml)
        ($f | Where-Object Name -eq 'SubjectUserName').Value | Should -Be 'analyst'
        ($f | Where-Object Name -eq 'LogFileCleared') | Should -BeNullOrEmpty
    }
    It '沒有 Name 屬性的 Data 以 Data 為名稱' {
        $xml = '<Event xmlns="{0}"><System><EventID>1</EventID></System><EventData><Data>hello</Data></EventData></Event>' -f $script:Ns
        (@(Get-FKE2EEventField -Xml $xml) | Where-Object Name -eq 'Data').Value | Should -Be 'hello'
    }
}

Describe 'Test-FKE2EEventMatch' {
    BeforeAll {
        $script:Fields = @(Get-FKE2EEventField -Xml (New-TestEventXml -EventId 4688 -Channel 'Security' -Data @{
                    NewProcessName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
                    CommandLine    = 'powershell.exe -NoProfile -EncodedCommand dwBoAG8AYQBtAGkA'
                }))
    }
    It '沒有條件時一律符合' {
        Test-FKE2EEventMatch -Field $script:Fields -Condition @() | Should -BeTrue
    }
    It '欄位名稱與值都不分大小寫，值為子字串比對' {
        $c = @(ConvertFrom-FKE2EMatch -Match 'newprocessname=POWERSHELL.EXE;CommandLine=encodedcommand')
        Test-FKE2EEventMatch -Field $script:Fields -Condition $c | Should -BeTrue
    }
    It '任一條件不符就不符合' {
        $c = @(ConvertFrom-FKE2EMatch -Match 'NewProcessName=powershell.exe;CommandLine=whoami.exe')
        Test-FKE2EEventMatch -Field $script:Fields -Condition $c | Should -BeFalse
    }
    It '欄位不存在就不符合（不會退而搜尋整份 XML）' {
        $c = @(ConvertFrom-FKE2EMatch -Match 'TargetUserName=powershell')
        Test-FKE2EEventMatch -Field $script:Fields -Condition $c | Should -BeFalse
    }
}

Describe 'Select-FKE2EUniqueEvent' {
    It '同 Channel＋RecordId＋時間＋EventId 只留第一筆（live 優先）' {
        $a = New-TestEvent -EventId 4625 -TimeUtc $script:T0 -RecordId 10 -Source 'Live'
        $b = New-TestEvent -EventId 4625 -TimeUtc $script:T0 -RecordId 10 -Source 'Vault'
        $c = New-TestEvent -EventId 4625 -TimeUtc $script:T0 -RecordId 11 -Source 'Vault'
        $u = @(Select-FKE2EUniqueEvent -EventRecord @($a, $b, $c))
        $u.Count | Should -Be 2
        $u[0].Source | Should -Be 'Live'
    }
    It '空陣列回傳空結果' {
        @(Select-FKE2EUniqueEvent -EventRecord @()).Count | Should -Be 0
    }
}

Describe 'Measure-FKE2EExpectation' {
    BeforeAll {
        $script:Events = @(
            1..5 | ForEach-Object { New-TestEvent -EventId 4625 -TimeUtc $script:T0.AddSeconds($_) -RecordId $_ -Source 'Vault' -Data @{ TargetUserName = 'fk_victim' } }
            New-TestEvent -EventId 4625 -TimeUtc $script:T0.AddSeconds(6) -RecordId 6 -Source 'Live' -Data @{ TargetUserName = 'someone_else' }
            New-TestEvent -EventId 4625 -TimeUtc $script:T0.AddHours(-1) -RecordId 7 -Source 'Live' -Data @{ TargetUserName = 'fk_victim' }
            New-TestEvent -EventId 4624 -TimeUtc $script:T0.AddSeconds(8) -RecordId 8 -Source 'Live' -Data @{ TargetUserName = 'fk_victim'; LogonType = '3' }
            New-TestEvent -EventId 1 -Channel 'Microsoft-Windows-Sysmon/Operational' -TimeUtc $script:T0.AddSeconds(9) -RecordId 1 -Source 'Live' -Data @{ Image = 'C:\Windows\System32\whoami.exe' }
        )
        $script:Exp = (@'
[
  { "channel": "Security", "eventId": 4625, "minCount": 5, "match": "TargetUserName=fk_victim", "note": "n1" },
  { "channel": "Security", "eventId": 4624, "minCount": 1, "match": "TargetUserName=fk_victim;LogonType=3" },
  { "channel": "security", "eventId": 4720, "minCount": 1, "match": "" },
  { "channel": "Microsoft-Windows-Sysmon/Operational", "eventId": 1, "minCount": 2, "match": "" }
]
'@ | ConvertFrom-Json)
        $script:Rows = @(Measure-FKE2EExpectation -Scenario 'S1' -Expectation $script:Exp -EventRecord $script:Events -WindowStartUtc $script:T0 -WindowEndUtc $script:T0.AddMinutes(1))
    }
    It '每條預期一筆結果' {
        $script:Rows.Count | Should -Be 4
        $script:Rows[0].Scenario | Should -Be 'S1'
        $script:Rows[0].Note | Should -Be 'n1'
        $script:Rows[1].Note | Should -Be ''
    }
    It '只計時段內、欄位符合的事件，並分開計 live／vault' {
        $script:Rows[0].Found | Should -Be 5
        $script:Rows[0].VaultFound | Should -Be 5
        $script:Rows[0].LiveFound | Should -Be 0
        $script:Rows[0].Hit | Should -BeTrue
    }
    It '多條件全部符合才算' {
        $script:Rows[1].Found | Should -Be 1
        $script:Rows[1].Hit | Should -BeTrue
    }
    It '沒有符合事件時 Found = 0、Hit = false（channel 比對不分大小寫）' {
        $script:Rows[2].Found | Should -Be 0
        $script:Rows[2].Hit | Should -BeFalse
    }
    It '數量不足 minCount 時 Hit = false' {
        $script:Rows[3].Found | Should -Be 1
        $script:Rows[3].Hit | Should -BeFalse
    }
    It '時段外的事件不計入' {
        $r = @(Measure-FKE2EExpectation -Scenario 'S1' -Expectation @($script:Exp[0]) -EventRecord $script:Events -WindowStartUtc $script:T0.AddHours(-2) -WindowEndUtc $script:T0.AddHours(-0.5))
        $r[0].Found | Should -Be 1
    }
}

Describe 'Test-FKE2ETimeWindow' {
    It '邊界含兩端，全部在時段內時 OutOfWindow = 0' {
        $ev = @(
            New-TestEvent -EventId 1 -TimeUtc $script:T0
            New-TestEvent -EventId 1 -TimeUtc $script:T0.AddMinutes(10)
        )
        $r = Test-FKE2ETimeWindow -EventRecord $ev -StartUtc $script:T0 -EndUtc $script:T0.AddMinutes(10)
        $r.Total | Should -Be 2
        $r.InWindow | Should -Be 2
        $r.OutOfWindow | Should -Be 0
        $r.EarliestUtc | Should -Be $script:T0
        $r.LatestUtc | Should -Be $script:T0.AddMinutes(10)
    }
    It '差 1 tick 也算時段外，並列出範例' {
        $ev = @(
            New-TestEvent -EventId 4104 -Channel 'Microsoft-Windows-PowerShell/Operational' -TimeUtc $script:T0.AddTicks(-1)
            New-TestEvent -EventId 1 -TimeUtc $script:T0.AddMinutes(1)
            New-TestEvent -EventId 2 -TimeUtc $script:T0.AddMinutes(10).AddTicks(1)
        )
        $r = Test-FKE2ETimeWindow -EventRecord $ev -StartUtc $script:T0 -EndUtc $script:T0.AddMinutes(10)
        $r.OutOfWindow | Should -Be 2
        $r.InWindow | Should -Be 1
        @($r.Samples).Count | Should -Be 2
        $r.Samples[0].Channel | Should -Be 'Microsoft-Windows-PowerShell/Operational'
        $r.Samples[0].EventId | Should -Be 4104
    }
    It '沒有事件時 Total = 0' {
        $r = Test-FKE2ETimeWindow -EventRecord @() -StartUtc $script:T0 -EndUtc $script:T0.AddMinutes(1)
        $r.Total | Should -Be 0
        $r.EarliestUtc | Should -BeNullOrEmpty
    }
}

Describe 'Measure-FKE2ESizeReduction' {
    It '計算縮小百分比（四捨五入到 0.1）' {
        $r = Measure-FKE2ESizeReduction -PackageBytes 1000 -FullCopyBytes 3000
        $r.ReductionPct | Should -Be 66.7
    }
    It '比原檔還大時為負數' {
        (Measure-FKE2ESizeReduction -PackageBytes 1500 -FullCopyBytes 1000).ReductionPct | Should -Be -50
    }
    It '基準為 0 時 ReductionPct 為 $null' {
        (Measure-FKE2ESizeReduction -PackageBytes 10 -FullCopyBytes 0).ReductionPct | Should -BeNullOrEmpty
    }
}

Describe 'Measure-FKE2EArtifactExpectation' {
    BeforeAll {
        $script:ArtRoot = Join-Path $TestDrive 'artifacts'
        $null = New-Item -ItemType Directory -Path $script:ArtRoot
        [IO.File]::WriteAllText((Join-Path $script:ArtRoot 'scheduled_tasks.json'), '[{"TaskName":"\\FK_Updater","Path":"C:\\Users\\Public\\fk_updater.cmd"}]')
        [IO.File]::WriteAllText((Join-Path $script:ArtRoot 'dns_cache.json'), '[{"Entry":"microsoft.com"}]')
        $script:Entries = (@'
[
  { "artifact": "scheduled_tasks.json", "contains": "fk_updater", "note": "task" },
  { "artifact": "dns_cache.json", "contains": "example.com" },
  { "artifact": "autoruns.json", "contains": "fk_updater" }
]
'@ | ConvertFrom-Json)
        $script:ArtRows = @(Measure-FKE2EArtifactExpectation -ArtifactsRoot $script:ArtRoot -Scenario 'S4' -Entry $script:Entries)
    }
    It '不分大小寫找到字串' {
        $script:ArtRows[0].Exists | Should -BeTrue
        $script:ArtRows[0].Found | Should -BeTrue
        $script:ArtRows[0].Note | Should -Be 'task'
    }
    It '檔案存在但不含字串' {
        $script:ArtRows[1].Exists | Should -BeTrue
        $script:ArtRows[1].Found | Should -BeFalse
    }
    It '檔案不存在時 Exists = false、Found = false' {
        $script:ArtRows[2].Exists | Should -BeFalse
        $script:ArtRows[2].Found | Should -BeFalse
    }
}

Describe 'Read-FKE2EEvtx / Get-FKE2EPackageEvent' {
    BeforeAll {
        function New-FakeRecord {
            param([string]$LogName, [int]$Id, [datetime]$Utc, [long]$RecordId)
            $o = [pscustomobject]@{ LogName = $LogName; Id = $Id; TimeCreated = $Utc.ToLocalTime(); RecordId = $RecordId }
            $o | Add-Member -MemberType ScriptMethod -Name ToXml -Value { '<Event/>' }
            return $o
        }
    }
    It '把 Get-WinEvent 的記錄轉成 UTC 事件物件' {
        Mock Get-WinEvent { New-FakeRecord -LogName 'Security' -Id 4625 -Utc $script:T0 -RecordId 42 }
        $r = @(Read-FKE2EEvtx -Path 'C:\x\Security.evtx' -Source 'Live')
        $r.Count | Should -Be 1
        $r[0].Channel | Should -Be 'Security'
        $r[0].EventId | Should -Be 4625
        $r[0].TimeUtc | Should -Be $script:T0
        $r[0].TimeUtc.Kind | Should -Be 'Utc'
        $r[0].RecordId | Should -Be 42
        $r[0].Source | Should -Be 'Live'
        $r[0].Xml | Should -Be '<Event/>'
    }
    It 'LogName 為空時使用 FallbackChannel' {
        Mock Get-WinEvent { New-FakeRecord -LogName '' -Id 1 -Utc $script:T0 -RecordId 1 }
        (@(Read-FKE2EEvtx -Path 'x.evtx' -Source 'Vault' -FallbackChannel 'Microsoft-Windows-Sysmon/Operational'))[0].Channel |
            Should -Be 'Microsoft-Windows-Sysmon/Operational'
    }
    It '空的 .evtx（NoMatchingEventsFound）回傳 0 筆、不 throw' {
        Mock Get-WinEvent { Write-Error -Message 'No events were found' -ErrorId 'NoMatchingEventsFound' -ErrorAction Stop }
        @(Read-FKE2EEvtx -Path 'x.evtx' -Source 'Live').Count | Should -Be 0
    }
    It '其他錯誤照樣 throw' {
        Mock Get-WinEvent { Write-Error -Message 'access denied' -ErrorId 'AccessDenied' -ErrorAction Stop }
        { Read-FKE2EEvtx -Path 'x.evtx' -Source 'Live' } | Should -Throw
    }
    It '讀 evtx/live 與 evtx/vault 下各 channel 子目錄，並由檔名還原 channel（%4 → /）' {
        $root = Join-Path $TestDrive 'pkg'
        $null = New-Item -ItemType Directory -Path (Join-Path $root 'evtx\live') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $root 'evtx\vault\Microsoft-Windows-Sysmon%4Operational') -Force
        Set-Content -LiteralPath (Join-Path $root 'evtx\live\Security.evtx') -Value 'x'
        Set-Content -LiteralPath (Join-Path $root 'evtx\vault\Microsoft-Windows-Sysmon%4Operational\20261120T030000Z.evtx') -Value 'x'
        Mock Get-WinEvent { New-FakeRecord -LogName '' -Id 1 -Utc $script:T0 -RecordId 1 }
        $ev = @(Get-FKE2EPackageEvent -PackageRoot $root)
        $ev.Count | Should -Be 2
        ($ev | Where-Object Source -eq 'Live').Channel | Should -Be 'Security'
        ($ev | Where-Object Source -eq 'Vault').Channel | Should -Be 'Microsoft-Windows-Sysmon/Operational'
    }
    It '沒有 evtx 目錄時回傳 0 筆' {
        @(Get-FKE2EPackageEvent -PackageRoot (Join-Path $TestDrive 'empty')).Count | Should -Be 0
    }
}

Describe 'Test-FKE2EVaultBackupComplete' {
    BeforeAll {
        $script:Chs = @('Security', 'System', 'Microsoft-Windows-Sysmon/Operational')
        function New-VaultLine {
            param([string]$Time, [string]$Target, [string]$Status = 'OK', [string]$Action = 'VaultBackup')
            '{{"timeUtc":"{0}","action":"{1}","target":"{2}","detail":"x","status":"{3}"}}' -f $Time, $Action, $Target, $Status
        }
    }
    It '所有 channel 都有 SinceUtc 之後的紀錄才算完成' {
        $lines = @(
            New-VaultLine -Time '2026-11-20T03:15:10Z' -Target 'Security'
            New-VaultLine -Time '2026-11-20T03:15:20Z' -Target 'System' -Status 'Skipped'
            New-VaultLine -Time '2026-11-20T03:15:30Z' -Target 'Microsoft-Windows-Sysmon/Operational' -Status 'Failed'
        )
        $r = Test-FKE2EVaultBackupComplete -Line $lines -SinceUtc $script:T0 -Channel $script:Chs
        $r.Complete | Should -BeTrue
        @($r.Missing).Count | Should -Be 0
        @($r.Failed) | Should -Be @('Microsoft-Windows-Sysmon/Operational')
    }
    It 'SinceUtc 之前的紀錄（上一次備份）不算' {
        $lines = @(
            New-VaultLine -Time '2026-11-20T03:10:00Z' -Target 'Security'
            New-VaultLine -Time '2026-11-20T03:10:00Z' -Target 'System'
            New-VaultLine -Time '2026-11-20T03:15:00Z' -Target 'Microsoft-Windows-Sysmon/Operational'
        )
        $r = Test-FKE2EVaultBackupComplete -Line $lines -SinceUtc $script:T0 -Channel $script:Chs
        $r.Complete | Should -BeFalse
        @($r.Missing) | Should -Be @('Security', 'System')
        @($r.Seen) | Should -Be @('Microsoft-Windows-Sysmon/Operational')
    }
    It '略過其他 action、空行與寫到一半的行；channel 名稱不分大小寫' {
        $lines = @(
            ''
            New-VaultLine -Time '2026-11-20T03:16:00Z' -Target 'Security' -Action 'InstallFiles'
            New-VaultLine -Time '2026-11-20T03:16:00Z' -Target 'security'
            New-VaultLine -Time '2026-11-20T03:16:00Z' -Target 'SYSTEM'
            '{"timeUtc":"2026-11-20T03:16:01Z","action":"VaultBa'
        )
        $r = Test-FKE2EVaultBackupComplete -Line $lines -SinceUtc $script:T0 -Channel $script:Chs
        $r.Complete | Should -BeFalse
        @($r.Missing) | Should -Be @('Microsoft-Windows-Sysmon/Operational')
    }
    It 'action log 還不存在（空陣列）時未完成' {
        $r = Test-FKE2EVaultBackupComplete -Line @() -SinceUtc $script:T0 -Channel $script:Chs
        $r.Complete | Should -BeFalse
        @($r.Missing).Count | Should -Be 3
    }
    It '接受 $null（讀檔函式回傳空陣列時 PS 5.1 給的是 $null；VM 第三次實測在這裡中斷）' {
        function Get-NoLine { return @() }
        $r = Test-FKE2EVaultBackupComplete -Line (Get-NoLine) -SinceUtc $script:T0 -Channel $script:Chs
        $r.Complete | Should -BeFalse
        @($r.Missing).Count | Should -Be 3
    }
}

Describe 'New-FKE2EAcResult / Get-FKE2EOverallStatus' {
    It '只接受 PASS、FAIL、SKIP、MANUAL' {
        { New-FKE2EAcResult -Id 'AC1' -Name 'x' -Status 'OK' -Measured '' -Threshold 't' } | Should -Throw
        (New-FKE2EAcResult -Id 'AC1' -Name 'x' -Status 'MANUAL' -Measured '' -Threshold 't').Status | Should -Be 'MANUAL'
    }
    It '任何 FAIL → FAIL；只有 PASS／MANUAL／SKIP → PASS；全部 SKIP → SKIP' {
        $p = New-FKE2EAcResult -Id 'AC2' -Name 'x' -Status 'PASS' -Measured '' -Threshold 't'
        $m = New-FKE2EAcResult -Id 'AC1' -Name 'x' -Status 'MANUAL' -Measured '' -Threshold 't'
        $s = New-FKE2EAcResult -Id 'AC5' -Name 'x' -Status 'SKIP' -Measured '' -Threshold 't'
        $f = New-FKE2EAcResult -Id 'AC3' -Name 'x' -Status 'FAIL' -Measured '' -Threshold 't'
        Get-FKE2EOverallStatus -AcResult @($p, $m, $s, $f) | Should -Be 'FAIL'
        Get-FKE2EOverallStatus -AcResult @($p, $m, $s) | Should -Be 'PASS'
        Get-FKE2EOverallStatus -AcResult @($s) | Should -Be 'SKIP'
        Get-FKE2EOverallStatus -AcResult @() | Should -Be 'SKIP'
    }
}

Describe 'ConvertTo-FKE2EMarkdown' {
    BeforeAll {
        $script:Report = [pscustomobject]@{
            Overall      = 'PASS'
            Environment  = [pscustomobject]@{ ComputerName = 'WIN11-TEST'; OsVersion = 'Win 11'; PSVersion = '5.1'; Commit = 'abc1234'; Sysmon = '已安裝'; RunAtUtc = '2026-11-20T03:00:00Z' }
            Window       = [pscustomobject]@{ StartUtc = '2026-11-20T03:15:00Z'; EndUtc = '2026-11-20T03:20:00Z' }
            Scenarios    = @([pscustomobject]@{ Scenario = 'S1'; Status = 'OK'; StartUtc = '2026-11-20T03:15:01Z'; EndUtc = '2026-11-20T03:15:30Z'; Detail = '' })
            AcResults    = @(New-FKE2EAcResult -Id 'AC4' -Name '證據召回' -Status 'PASS' -Measured '100%（2/2）' -Threshold '≥ 90%' -Detail 'a|b')
            Expectations = @([pscustomobject]@{ Scenario = 'S1'; Channel = 'Security'; EventId = 4625; Match = 'TargetUserName=fk_victim'; MinCount = 5; Found = 6; LiveFound = 0; VaultFound = 6; Hit = $true; Note = '' })
            Artifacts    = @([pscustomobject]@{ Scenario = 'S4'; Artifact = 'autoruns.json'; Contains = 'fk_updater'; Exists = $false; Found = $false; Note = '' })
            Collection   = [pscustomobject]@{ Status = 'Partial'; DurationSec = 42.5; ManifestSha256 = 'deadbeef'; Results = @([pscustomobject]@{ Name = $null; Channel = 'Microsoft-Windows-Sysmon/Operational'; Source = 'Live'; Count = $null; Status = 'Skipped' }) }
            Notes        = @('請還原快照')
        }
        $script:Md = ConvertTo-FKE2EMarkdown -Report $script:Report
    }
    It '含整體結果、AC 表與台灣時間' {
        $script:Md | Should -Match '\*\*整體結果：PASS\*\*'
        $script:Md | Should -Match '\| AC4 \| 證據召回 \| \*\*PASS\*\* \|'
        $script:Md | Should -Match '2026-11-20 11:15:00 \(\+08:00\)'
    }
    It '跳脫表格中的 |' {
        $script:Md | Should -Match 'a\\\|b'
    }
    It '列出預期事件、artifact、非 OK 的蒐證項目與備註' {
        $script:Md | Should -Match '\| S1 \| Security \| 4625 \| TargetUserName=fk_victim \| 5 \| 6（0 / 6） \| HIT \|'
        $script:Md | Should -Match 'MISS（檔案不存在）'
        $script:Md | Should -Match 'Microsoft-Windows-Sysmon/Operational \(Live\)：Skipped'
        $script:Md | Should -Match '- 請還原快照'
    }
}

Describe 'Invoke-E2E.ps1 安全護欄' {
    It '語法正確（PowerShell 5.1 可剖析）' {
        $tokens = $null
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\e2e\Invoke-E2E.ps1'), [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
    }
    It '沒有測試 VM 標記檔時立刻拒絕執行（不做任何事）' -Skip:(Test-Path -LiteralPath 'C:\FK-TEST-VM.marker') {
        $script = Join-Path $PSScriptRoot '..\e2e\Invoke-E2E.ps1'
        { & $script -Scenario S1 } | Should -Throw -ExpectedMessage '*FK-TEST-VM.marker*'
    }
}
