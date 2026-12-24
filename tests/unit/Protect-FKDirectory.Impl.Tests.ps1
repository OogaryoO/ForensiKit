<#
    安裝目錄防植入（C:\ProgramData 預先建立 → SYSTEM 排程提權）的單元測試：
    Assert-FKTrustedTree、Get-FKFileLinkCount、Protect-FKDirectory 的 reparse/擁有者處理，
    以及 Install-/Uninstall-FKPreservation 在安全檢查失敗時不寫入、不刪除任何東西。

    安全：只在 TestDrive 建立目錄、junction 與硬連結；排程、wevtutil、管理員檢查都 Mock。
    需要系統管理員權限的案例（真的改擁有者）在非管理員環境自動略過，且只用 InstallRoot 模式
    （Administrators 完全控制，Pester 結束後仍能清除 TestDrive）。
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\..\src\ForensiKit\ForensiKit.psd1') -Force -ErrorAction Stop
    $script:Me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    # 測試建立的檔案擁有者：一般環境是目前使用者；以系統管理員執行（例如 CI）時是 BUILTIN\Administrators
    $script:Trusted = @($script:Me, 'S-1-5-32-544')
    $script:IsAdmin = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)

    function New-TestTree {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $root 'module\ForensiKit\Private') -Force
        [System.IO.File]::WriteAllText((Join-Path $root 'preservation.json'), '{}')
        [System.IO.File]::WriteAllText((Join-Path $root 'module\ForensiKit\Private\a.ps1'), '# a')
        return $root
    }
}

Describe 'Assert-FKTrustedTree' -Tag 'T06', 'Security' {

    It '擁有者都受信任、沒有連結時不 throw' {
        $root = New-TestTree
        { InModuleScope ForensiKit -Parameters @{ P = $root; S = $script:Trusted } { param($P, $S) Assert-FKTrustedTree -Path $P -TrustedSid $S } } | Should -Not -Throw
    }

    It '有項目的擁有者不受信任時 throw（例如一般使用者預先建立的目錄）' {
        $root = New-TestTree
        { InModuleScope ForensiKit -Parameters @{ P = $root } { param($P) Assert-FKTrustedTree -Path $P -TrustedSid @('S-1-5-18') } } | Should -Throw -ExpectedMessage '*擁有者*'
    }

    It '子目錄中有 junction 時 throw，且不進入 junction' {
        $root = New-TestTree
        $outside = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $outside
        $null = New-Item -ItemType Junction -Path (Join-Path $root 'module\ForensiKit\Public') -Target $outside
        { InModuleScope ForensiKit -Parameters @{ P = $root; S = $script:Trusted } { param($P, $S) Assert-FKTrustedTree -Path $P -TrustedSid $S } } | Should -Throw -ExpectedMessage '*junction*'
    }

    It '根目錄本身是 junction 時 throw' {
        $target = New-TestTree
        $link = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Junction -Path $link -Target $target
        { InModuleScope ForensiKit -Parameters @{ P = $link; S = $script:Trusted } { param($P, $S) Assert-FKTrustedTree -Path $P -TrustedSid $S } } | Should -Throw -ExpectedMessage '*junction*'
    }

    It '檔案有其他硬連結時 throw' {
        $root = New-TestTree
        $outside = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.txt')
        [System.IO.File]::WriteAllText($outside, 'victim')
        $null = New-Item -ItemType HardLink -Path (Join-Path $root 'action_log.jsonl') -Target $outside
        { InModuleScope ForensiKit -Parameters @{ P = $root; S = $script:Trusted } { param($P, $S) Assert-FKTrustedTree -Path $P -TrustedSid $S } } | Should -Throw -ExpectedMessage '*硬連結*'
    }

    It '目錄不存在時 throw' {
        { InModuleScope ForensiKit -Parameters @{ P = (Join-Path $TestDrive 'missing') } { param($P) Assert-FKTrustedTree -Path $P } } | Should -Throw
    }
}

Describe 'Get-FKFileLinkCount' -Tag 'T06', 'Security' {

    It '一般檔案為 1，建立硬連結後為 2' {
        $f = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.txt')
        [System.IO.File]::WriteAllText($f, 'x')
        InModuleScope ForensiKit -Parameters @{ P = $f } { param($P) Get-FKFileLinkCount -Path $P } | Should -Be 1
        $null = New-Item -ItemType HardLink -Path ($f + '.link') -Target $f
        InModuleScope ForensiKit -Parameters @{ P = $f } { param($P) Get-FKFileLinkCount -Path $P } | Should -Be 2
    }
}

Describe 'Protect-FKDirectory' -Tag 'T06', 'Security' {

    It '目標是 junction 時 throw，不修改連結指向的目錄' {
        $target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $target
        $before = (Get-Acl -LiteralPath $target).Sddl
        $link = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Junction -Path $link -Target $target
        { InModuleScope ForensiKit -Parameters @{ P = $link } { param($P) Protect-FKDirectory -Path $P -Mode InstallRoot } } | Should -Throw -ExpectedMessage '*junction*'
        (Get-Acl -LiteralPath $target).Sddl | Should -Be $before
    }

    It '擁有者改為 Administrators、不繼承上層（需要系統管理員）' -Skip:(-not $script:IsAdmin) {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir
        InModuleScope ForensiKit -Parameters @{ P = $dir } { param($P) Protect-FKDirectory -Path $P -Mode InstallRoot }
        $acl = Get-Acl -LiteralPath $dir
        $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value | Should -Be 'S-1-5-32-544'
        $acl.AreAccessRulesProtected | Should -BeTrue
    }
}

Describe 'Install-/Uninstall-FKPreservation 遇到不可信的安裝目錄' -Tag 'T06', 'Security' {

    BeforeAll {
        Mock -ModuleName ForensiKit Assert-FKAdmin { }
        Mock -ModuleName ForensiKit Register-FKVaultTask { }
        Mock -ModuleName ForensiKit Unregister-FKVaultTask { $true }
        Mock -ModuleName ForensiKit Get-FKVaultTaskInfo { [pscustomobject]@{ Registered = $true; LastRunUtc = $null; LastResult = $null } }
        Mock -ModuleName ForensiKit Invoke-FKNative { [pscustomobject]@{ ExitCode = 0; Output = ''; CommandLine = '' } }
        Mock -ModuleName ForensiKit Get-FKLogMaxSize { [long]1GB }
        Mock -ModuleName ForensiKit Protect-FKDirectory { throw '安全檢查失敗：測試' }
    }

    BeforeEach {
        $script:InstallRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $script:InstallRoot 'module') -Force
        Mock -ModuleName ForensiKit Get-FKInstallRoot { $script:InstallRoot }
    }

    It 'Install：Status = Failed，不寫 action log、不複製模組、不註冊排程' {
        $r = Install-FKPreservation -Confirm:$false -WarningAction SilentlyContinue
        $r.Status | Should -Be 'Failed'
        Test-Path -LiteralPath (Join-Path $script:InstallRoot 'action_log.jsonl') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:InstallRoot 'module\ForensiKit') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:InstallRoot 'preservation.json') | Should -BeFalse
        Should -Invoke -ModuleName ForensiKit Register-FKVaultTask -Times 0 -Exactly
    }

    It 'Uninstall：throw，不刪檔、不寫 action log、不移除排程' {
        { Uninstall-FKPreservation -KeepVault -Confirm:$false } | Should -Throw -ExpectedMessage '*安全檢查失敗*'
        Test-Path -LiteralPath (Join-Path $script:InstallRoot 'module') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:InstallRoot 'action_log.jsonl') | Should -BeFalse
        Should -Invoke -ModuleName ForensiKit Unregister-FKVaultTask -Times 0 -Exactly
    }
}
