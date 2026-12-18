# uninstall.ps1 — stop the daemon, remove autostart, optionally delete code and/or data.
# Usage (run elevated if the code lives in Program Files):
#   powershell -ExecutionPolicy Bypass -File .\uninstall.ps1             # stop + remove autostart
#   powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -DeleteFiles   # also remove the code dir
#   powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -DeleteFiles -DeleteData
#   ... -DataDir "D:\PotSkipData"
param(
    [string]$Dir = (Join-Path $env:ProgramFiles 'PotSkip'),
    [string]$DataDir = (Join-Path $env:LOCALAPPDATA 'PotSkip'),
    [switch]$DeleteFiles,
    [switch]$DeleteData
)
$ErrorActionPreference = 'Continue'

# 1. stop daemon(s) belonging to this install dir only
$daemonRe = [regex]::Escape((Join-Path $Dir 'pot-skip-daemon.ps1'))
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -match $daemonRe -and $_.ProcessId -ne $PID } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue; Write-Output ('stopped pid=' + $_.ProcessId) }

# 2. remove autostart shortcut
$lnkPath = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\pot-skip.lnk'
if (Test-Path -LiteralPath $lnkPath) { Remove-Item -LiteralPath $lnkPath -Force; Write-Output 'autostart removed' }

# 3. code
if ($DeleteFiles) {
    if (Test-Path -LiteralPath $Dir) {
        Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $Dir) {
            Write-Output ('could not delete ' + $Dir + ' (Program Files needs an elevated PowerShell)')
        } else {
            Write-Output ('deleted code: ' + $Dir)
        }
    }
} else {
    Write-Output ('code kept at ' + $Dir + ' (pass -DeleteFiles to remove)')
}

# 4. data — skip.ini + fp\ are the only calibration you have, back them up before deleting
if ($DeleteData) {
    if (Test-Path -LiteralPath $DataDir) {
        $ini = Join-Path $DataDir 'skip.ini'
        if (Test-Path -LiteralPath $ini) {
            $bak = Join-Path $env:TEMP ('PotSkip-backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            New-Item -ItemType Directory -Force -Path $bak | Out-Null
            Copy-Item -LiteralPath $ini $bak -Force
            $fp = Join-Path $DataDir 'fp'
            if (Test-Path -LiteralPath $fp) { Copy-Item -LiteralPath $fp $bak -Recurse -Force }
            Write-Output ('calibration backed up to ' + $bak)
        }
        Remove-Item -LiteralPath $DataDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Output ('deleted data: ' + $DataDir)
    }
} else {
    Write-Output ('data kept at ' + $DataDir + ' (skip.ini, log.txt, fp\; pass -DeleteData to remove)')
}
Write-Output 'Uninstall done.'
