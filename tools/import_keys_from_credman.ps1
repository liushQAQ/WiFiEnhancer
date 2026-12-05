$ErrorActionPreference = 'Stop'
Add-Type -Namespace Win32 -Name Cred2 -MemberDefinition @'
[DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
public static extern bool CredRead(string target, int type, int flags, out IntPtr credential);
[DllImport("advapi32.dll", SetLastError=true)]
public static extern void CredFree(IntPtr cred);
[StructLayout(LayoutKind.Sequential)]
public struct CREDENTIAL {
  public int Flags; public int Type; public IntPtr TargetName; public IntPtr Comment;
  public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
  public int CredentialBlobSize; public IntPtr CredentialBlob;
  public int Persist; public int AttributeCount; public IntPtr Attributes;
  public IntPtr TargetAlias; public IntPtr UserName;
}
'@

function Get-Secret([string]$target) {
  $ptr = [IntPtr]::Zero
  if (-not [Win32.Cred2]::CredRead($target, 1, 0, [ref]$ptr)) { return $null }
  try {
    $c = [System.Runtime.InteropServices.Marshal]::PtrToStructure($ptr, [type][Win32.Cred2+CREDENTIAL])
    $bytes = New-Object byte[] $c.CredentialBlobSize
    if ($c.CredentialBlobSize -gt 0) { [System.Runtime.InteropServices.Marshal]::Copy($c.CredentialBlob, $bytes, 0, $c.CredentialBlobSize) }
    # 凭据可能是 UTF-8 或 UTF-16LE，两种都试，取可打印且能通过前缀判断的那个
    $u8 = [Text.Encoding]::UTF8.GetString($bytes).Trim([char]0, "`r", "`n", ' ')
    $u16 = [Text.Encoding]::Unicode.GetString($bytes).Trim([char]0, "`r", "`n", ' ')
    $pick = if ($u8 -match '^(gh[pousr]_|github_pat_)') { $u8 } elseif ($u16 -match '^(gh[pousr]_|github_pat_)') { $u16 } else { $u8 }
    [pscustomobject]@{ Target=$target; User=[System.Runtime.InteropServices.Marshal]::PtrToStringUni($c.UserName); Secret=$pick }
  } finally { [Win32.Cred2]::CredFree($ptr) }
}

$targets = @('gh:github.com:liushQAQ','gh:github.com:liush734530963','git:https://github.com','gh:github.com:')
$rows = @()
foreach ($t in $targets) {
  $s = Get-Secret $t
  if ($null -eq $s) { Write-Output "MISS $t"; continue }
  $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($s.Secret))).Replace('-','').Substring(0,12)
  Write-Output ("HIT {0} user={1} len={2} sha12={3}" -f $t, $s.User, $s.Secret.Length, $sha)
  $rows += [pscustomobject]@{ target=$t; user=$s.User; secret=$s.Secret; sha12=$sha }
}

$dir = 'E:\desktop\所有skill\tweaks\GoodWiFi16\.secrets'
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$rows | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $dir 'github-tokens.json') -Encoding utf8NoBOM

# 只允许 Administrators / SYSTEM / 当前用户读取
$acl = New-Object System.Security.AccessControl.DirectorySecurity
$acl.SetAccessRuleProtection($true, $false)
foreach ($id in @('BUILTIN\Administrators','NT AUTHORITY\SYSTEM',"$env:USERDOMAIN\$env:USERNAME")) {
  try {
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($id,'FullControl','ContainerInherit,ObjectInherit','None','Allow')))
  } catch { Write-Output ("ACL skip {0}: {1}" -f $id, $_.Exception.Message) }
}
Set-Acl -LiteralPath $dir -AclObject $acl
Write-Output ("SAVED " + (Join-Path $dir 'github-tokens.json') + " rows=" + $rows.Count)
