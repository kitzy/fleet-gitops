# Removes classic Microsoft Teams, which Microsoft retired in 2025: the per-user copies in
# AppData\Local\Microsoft\Teams and the "Teams Machine-Wide Installer" that puts them back.
# New Teams is an MSIX package under WindowsApps, so nothing here touches it. Safe to run more than once.

$ErrorActionPreference = "Stop"
$removed = 0

# The machine-wide installer first, so it can't reinstall classic Teams at the next sign-in.
$uninstallKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -eq 'Teams Machine-Wide Installer' -and $_.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$' } |
    ForEach-Object {
        Write-Output "Uninstalling $($_.DisplayName) $($_.DisplayVersion)"
        $p = Start-Process msiexec.exe -ArgumentList "/x $($_.PSChildName) /qn /norestart" -Wait -PassThru
        # 1605: already gone. 3010: done, restart needed.
        if ($p.ExitCode -notin 0, 1605, 3010) {
            Write-Error "msiexec exited with $($p.ExitCode)"
            exit 1
        }
        $removed++
    }

foreach ($user in Get-ChildItem -LiteralPath 'C:\Users' -Directory) {
    $dir = Join-Path $user.FullName 'AppData\Local\Microsoft\Teams'
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'current\Teams.exe'))) { continue }

    Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path.StartsWith("$dir\", [StringComparison]::OrdinalIgnoreCase) } |
        Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2

    Write-Output "Removing $dir"
    Remove-Item -LiteralPath $dir -Recurse -Force
    $removed++
}

# Classic Teams' uninstall and autostart entries, for users who are signed in now.
Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | ForEach-Object {
    $hive = $_.PSPath
    $entry = "$hive\Software\Microsoft\Windows\CurrentVersion\Uninstall\Teams"
    if ((Get-ItemProperty $entry -ErrorAction SilentlyContinue).UninstallString -like '*\Microsoft\Teams\Update.exe*') {
        Remove-Item $entry -Recurse -Force
        Remove-ItemProperty "$hive\Software\Microsoft\Windows\CurrentVersion\Run" -Name 'com.squirrel.Teams.Teams' -ErrorAction SilentlyContinue
    }
}

if ($removed -eq 0) { Write-Output "Classic Microsoft Teams isn't installed, nothing to do." }
exit 0
