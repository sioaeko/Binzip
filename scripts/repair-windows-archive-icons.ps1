# Refresh only Binzip's document icon registrations. Preserve default-app choices
# and executable commands, including installations outside the default location.
$ErrorActionPreference = 'Stop'
$changes = @()
foreach ($class in @('Binzip.Archive', 'Applications\Binzip.exe')) {
    $base = "Software\Classes\$class"
    $commandKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$base\shell\open\command")
    if (!$commandKey) { continue }
    $command = [string]$commandKey.GetValue('')
    $commandKey.Dispose()
    if ($command -notmatch '^"([^\"]+\.exe)"(?:\s|$)') {
        throw "Cannot determine registered executable for $class"
    }
    $exe = $Matches[1]
    $icon = Join-Path (Split-Path -Parent $exe) 'Assets\Archive.ico'
    if (!(Test-Path -LiteralPath $exe) -or !(Test-Path -LiteralPath $icon)) {
        throw "Missing installed executable or archive icon for $class"
    }
    $iconKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$base\DefaultIcon")
    $previous = if ($iconKey) { $iconKey.GetValue(''); $iconKey.Dispose() } else { $null }
    $changes += [pscustomobject]@{ Key = "$base\DefaultIcon"; Previous = $previous; New = ('"' + $icon + '",0') }
}
if (!$changes.Count) { throw 'No registered Binzip installation was found.' }
$logDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'dist\icon-registration'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$backup = Join-Path $logDir (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
$changes | ConvertTo-Json | Set-Content -LiteralPath "$backup.json" -Encoding UTF8
foreach ($change in $changes) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($change.Key)
    $key.SetValue('', $change.New, [Microsoft.Win32.RegistryValueKind]::String)
    if ($key.GetValue('') -ne $change.New) { throw "Icon readback failed: $($change.Key)" }
    $key.Dispose()
}
if (-not ('BinzipIconRefresh' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BinzipIconRefresh {
    [DllImport("shell32.dll")]
    public static extern void SHChangeNotify(int eventId, uint flags, IntPtr item1, IntPtr item2);
}
'@
}
[BinzipIconRefresh]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)
$changes | Format-List
Write-Output "Previous values saved to $backup.json"
