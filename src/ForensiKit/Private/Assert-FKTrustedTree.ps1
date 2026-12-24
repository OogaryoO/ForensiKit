function Get-FKFileLinkCount {
    <#
    .SYNOPSIS
        回傳檔案的硬連結數（NTFS 的 NumberOfLinks）；1 表示沒有其他硬連結指向同一份內容。

    .PARAMETER Path
        檔案完整路徑。

    .EXAMPLE
        Get-FKFileLinkCount -Path 'C:\ProgramData\ForensiKit\preservation.json'
    #>
    [CmdletBinding()]
    [OutputType([uint32])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    if (-not ('ForensiKit.FKNativeFile' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace ForensiKit
{
    public static class FKNativeFile
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct BY_HANDLE_FILE_INFORMATION
        {
            public uint FileAttributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out BY_HANDLE_FILE_INFORMATION info);

        public static uint GetLinkCount(string path)
        {
            // access = 0（只查詢屬性）；不跟隨 reparse point
            const uint shareAll = 0x7;            // READ | WRITE | DELETE
            const uint openExisting = 3;
            const uint flags = 0x00200000 | 0x02000000; // FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS
            using (SafeFileHandle h = CreateFileW(path, 0, shareAll, IntPtr.Zero, openExisting, flags, IntPtr.Zero))
            {
                if (h.IsInvalid) { throw new Win32Exception(Marshal.GetLastWin32Error(), path); }
                BY_HANDLE_FILE_INFORMATION info;
                if (!GetFileInformationByHandle(h, out info)) { throw new Win32Exception(Marshal.GetLastWin32Error(), path); }
                return info.NumberOfLinks;
            }
        }
    }
}
'@
    }
    return [ForensiKit.FKNativeFile]::GetLinkCount($Path)
}

function Assert-FKTrustedTree {
    <#
    .SYNOPSIS
        確認目錄（含所有子項目）沒有被一般使用者預先植入或掌控；不符時 throw。

    .DESCRIPTION
        以 SYSTEM 執行的排程會載入安裝目錄裡的腳本，管理員也會在安裝目錄與 vault 中寫入、刪除檔案。
        C:\ProgramData 預設允許一般使用者建立子目錄與檔案（建立者即擁有者），所以安裝前必須確認：
          - 根目錄與子項目都不是 reparse point（junction、symbolic link），避免寫入或刪除被導到別處；
          - 每個項目的擁有者都是受信任的帳戶（預設 SYSTEM、Administrators、TrustedInstaller）；
            擁有者隱含 WRITE_DAC，一般使用者擁有的項目隨時可以把自己加回寫入權限；
          - 檔案沒有額外的硬連結，避免覆寫檔案時實際寫到目錄外的其他檔案。
        遍歷時不會進入 reparse point（一遇到就 throw）。

    .PARAMETER Path
        要檢查的目錄（必須已存在）。

    .PARAMETER TrustedSid
        允許擁有項目的 SID。預設 SYSTEM、Administrators、TrustedInstaller。

    .EXAMPLE
        Assert-FKTrustedTree -Path 'C:\ProgramData\ForensiKit'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [string[]]$TrustedSid = @(
            'S-1-5-18',
            'S-1-5-32-544',
            'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
        )
    )

    $reparse = [System.IO.FileAttributes]::ReparsePoint
    $ownerSection = [System.Security.AccessControl.AccessControlSections]::Owner
    $sidType = [System.Security.Principal.SecurityIdentifier]

    $root = New-Object System.IO.DirectoryInfo -ArgumentList $Path
    if (-not $root.Exists) { throw "找不到目錄：$Path" }

    $pending = New-Object System.Collections.Generic.Queue[System.IO.FileSystemInfo]
    $pending.Enqueue($root)
    while ($pending.Count -gt 0) {
        $item = $pending.Dequeue()
        $full = $item.FullName

        if (($item.Attributes -band $reparse) -eq $reparse) {
            throw "安全檢查失敗：$full 是 junction 或 symbolic link，可能遭預先植入。請人工檢查並移除後再執行。"
        }

        $owner = $item.GetAccessControl($ownerSection).GetOwner($sidType).Value
        if ($TrustedSid -notcontains $owner) {
            throw "安全檢查失敗：$full 的擁有者是 $owner（不是 SYSTEM 或 Administrators），可能遭一般使用者預先植入。請人工檢查並移除後再執行。"
        }

        if ($item -is [System.IO.DirectoryInfo]) {
            foreach ($child in $item.GetFileSystemInfos()) { $pending.Enqueue($child) }
        }
        elseif ((Get-FKFileLinkCount -Path $full) -gt 1) {
            throw "安全檢查失敗：$full 有其他硬連結，寫入時可能改到目錄外的檔案。請人工檢查並移除後再執行。"
        }
    }
}
