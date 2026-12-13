<#
    T16：講師版 Demo 腳本（scripts/demo/Start-FKDemo.ps1）的基本檢查。
    腳本本身會清除 Security log，只能在測試 VM 執行；這裡只檢查語法與「不在 VM 就拒絕」的護欄。
#>

Describe 'scripts/demo/Start-FKDemo.ps1（T16）' -Tag 'T16' {

    BeforeAll {
        $script:DemoPath = Join-Path $PSScriptRoot '..\..\scripts\demo\Start-FKDemo.ps1'
    }

    It '沒有語法錯誤' {
        $tokens = $null
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($script:DemoPath, [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
    }

    It '沒有測試 VM 標記檔時立刻拒絕執行（不做任何事）' -Skip:(Test-Path -LiteralPath 'C:\FK-TEST-VM.marker') {
        { & $script:DemoPath -NoPause -WorkRoot (Join-Path $TestDrive 'demo') } | Should -Throw -ExpectedMessage '*FK-TEST-VM.marker*'
        Test-Path -LiteralPath (Join-Path $TestDrive 'demo') | Should -BeFalse
    }
}
