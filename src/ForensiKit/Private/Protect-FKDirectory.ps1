function Protect-FKDirectory {
    <#
    .SYNOPSIS
        對目錄套用 ForensiKit 的固定 ACL（關閉繼承、移除其他所有權限）。

    .DESCRIPTION
        Mode = Vault（docs/ARCHITECTURE.md 第 5 節）：
          SYSTEM 完全控制、Administrators 讀取與執行，其他人無權限。
        Mode = InstallRoot（排程以 SYSTEM 執行此目錄中的腳本，必須防止一般使用者竄改）：
          SYSTEM 與 Administrators 完全控制、Users 讀取與執行。
        權限都會繼承到子目錄與檔案（之後由排程建立的備份檔也適用）。
        以 SID 指定帳戶，中英文 Windows 都適用。
        擁有者一併設為 Administrators：一般使用者若搶先建立這個目錄，會因為是擁有者而保有 WRITE_DAC，
        只改 DACL 擋不住。目錄本身是 junction／symbolic link 時拒絕套用。
        套用後以 Assert-FKTrustedTree 檢查既有子項目（擁有者、reparse point、硬連結），不符時 throw。

    .PARAMETER Path
        要設定的目錄（必須已存在）。

    .PARAMETER Mode
        Vault 或 InstallRoot。

    .EXAMPLE
        Protect-FKDirectory -Path 'C:\ProgramData\ForensiKit\vault' -Mode Vault
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory)]
        [ValidateSet('Vault', 'InstallRoot')]
        [string]$Mode
    )

    $system = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $admins = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $users = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')

    $full = [System.Security.AccessControl.FileSystemRights]::FullControl
    $read = [System.Security.AccessControl.FileSystemRights]::ReadAndExecute
    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow

    $rules = @(New-Object System.Security.AccessControl.FileSystemAccessRule($system, $full, $inherit, $propagation, $allow))
    if ($Mode -eq 'Vault') {
        $rules += New-Object System.Security.AccessControl.FileSystemAccessRule($admins, $read, $inherit, $propagation, $allow)
    }
    else {
        $rules += New-Object System.Security.AccessControl.FileSystemAccessRule($admins, $full, $inherit, $propagation, $allow)
        $rules += New-Object System.Security.AccessControl.FileSystemAccessRule($users, $read, $inherit, $propagation, $allow)
    }

    $dir = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not $dir.PSIsContainer) { throw "不是目錄：$Path" }
    if (($dir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq [System.IO.FileAttributes]::ReparsePoint) {
        throw "安全檢查失敗：$($dir.FullName) 是 junction 或 symbolic link，拒絕套用 ACL。請人工檢查並移除後再執行。"
    }

    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetOwner($admins)                          # 收回擁有者（擁有者隱含 WRITE_DAC）
    $acl.SetAccessRuleProtection($true, $false)   # 不繼承上層、不保留原本繼承的權限
    foreach ($rule in $rules) { $acl.AddAccessRule($rule) }
    $dir.SetAccessControl($acl)

    # 套用後一般使用者已無法在根目錄新增項目；再確認既有內容沒有被預先植入
    Assert-FKTrustedTree -Path $dir.FullName
}
