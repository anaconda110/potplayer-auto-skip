# install.ps1 — deploy PotPlayer Auto Skip and register autostart.
# Usage (run from an elevated PowerShell when installing to Program Files):
#   powershell -ExecutionPolicy Bypass -File .\install.ps1                # code -> %ProgramFiles%\PotSkip, data -> %LOCALAPPDATA%\PotSkip
#   powershell -ExecutionPolicy Bypass -File .\install.ps1 -Dir "D:\Tools\PotSkip"
#   ... -DataDir "D:\PotSkipData"     # where skip.ini / log.txt / fp\ live
#   ... -NoAutostart     # skip the Startup-folder shortcut
#   ... -NoStart         # do not launch the daemon right away
param(
    [string]$Dir = (Join-Path $env:ProgramFiles 'PotSkip'),
    [string]$DataDir = (Join-Path $env:LOCALAPPDATA 'PotSkip'),
    [switch]$NoAutostart,
    [switch]$NoStart
)
$ErrorActionPreference = 'Stop'
$srcRoot = Split-Path -Parent $PSScriptRoot

# 1. stop any running daemon whose files we are about to replace
# 只停这个安装目录的守护：别的目录里的安装不该被这次升级顺手杀掉
$daemonRe = [regex]::Escape((Join-Path $Dir 'pot-skip-daemon.ps1'))
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -match $daemonRe -and $_.ProcessId -ne $PID } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# 2. copy files (Program Files needs elevation; say so instead of an AccessDenied stack)
try {
    New-Item -ItemType Directory -Force -Path $Dir -ErrorAction Stop | Out-Null
} catch {
    throw ('无法创建 ' + $Dir + '。安装到 Program Files 需要管理员权限：请用「以管理员身份运行」的 PowerShell 执行本脚本，或用 -Dir 指定一个可写目录。')
}
Copy-Item (Join-Path $srcRoot 'src\pot-skip-daemon.ps1') $Dir -Force
Copy-Item (Join-Path $srcRoot 'tools\learn-fp.ps1') $Dir -Force

# 3. data directory: skip.ini / log.txt / fp\ must be writable by the (non-elevated) daemon
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
# 代码目录对守护只读，数据目录写在指针文件里（UTF-8 BOM，路径带中文也没问题）
[IO.File]::WriteAllText((Join-Path $Dir 'data-dir.txt'), $DataDir, (New-Object System.Text.UTF8Encoding($true)))

# 老布局（skip.ini 和守护放一起）升级时把校准搬过来，别白丢
$oldIni = Join-Path $Dir 'skip.ini'
$newIni = Join-Path $DataDir 'skip.ini'
if ((Test-Path -LiteralPath $oldIni) -and -not (Test-Path -LiteralPath $newIni)) {
    Copy-Item -LiteralPath $oldIni -Destination $newIni
    Write-Output ('migrated skip.ini -> ' + $newIni)
}
$oldFp = Join-Path $Dir 'fp'
if ((Test-Path -LiteralPath $oldFp) -and -not (Test-Path -LiteralPath (Join-Path $DataDir 'fp'))) {
    Copy-Item -LiteralPath $oldFp -Destination $DataDir -Recurse
    Write-Output ('migrated fp\ -> ' + (Join-Path $DataDir 'fp'))
}
if (-not (Test-Path -LiteralPath $newIni)) {
    Copy-Item (Join-Path $srcRoot 'config\skip.example.ini') $newIni
} else {
    Write-Output ('kept existing ' + $newIni)
}

# 4. launcher vbs (hidden start, no console flash)
# 启动器必须保持纯 ASCII：把路径直接插进 VBS 时，目录名带中文（C:\Users\张三\...）
# 会被 ASCII 编码换成 '?'，wscript 永远找不到脚本。改为运行时从 ScriptFullName 推目录。
$vbs = Join-Path $Dir 'start-pot-skip.vbs'
$vbsBody = @'
' PotPlayer Auto Skip - hidden launcher
Dim d
d = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
CreateObject("WScript.Shell").Run "powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & d & "pot-skip-daemon.ps1""", 0, False
'@
[IO.File]::WriteAllText($vbs, $vbsBody, (New-Object System.Text.ASCIIEncoding))

# 5. autostart shortcut in the user's Startup folder
if (-not $NoAutostart) {
    $lnkPath = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\pot-skip.lnk'
    $s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnkPath)
    $s.TargetPath = 'wscript.exe'
    $s.Arguments = '"' + $vbs + '"'
    $s.WorkingDirectory = $Dir
    $s.WindowStyle = 7
    $s.Save()
    Write-Output ('autostart: ' + $lnkPath)
}

Write-Output ('installed: ' + $Dir)
Write-Output ('data:      ' + $DataDir)

# 6. launch now
if (-not $NoStart) {
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = 'wscript.exe "' + $vbs + '"' }
    # 冷启动（Add-Type 编译 + 杀软首次扫描）经常超过 2s，别只探一次就报失败
    $alive = $null
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Milliseconds 500
        $alive = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine -match $daemonRe }
        if ($alive) { break }
    }
    if ($alive) { Write-Output ('daemon running, pid=' + (@($alive)[0].ProcessId)) }
    else { Write-Output ('daemon launch return=' + $r.ReturnValue + ' (check ' + (Join-Path $DataDir 'log.txt') + ')') }
}
Write-Output 'Done. Play something in PotPlayer and tap Ctrl+Alt+O (OP ends here) / Ctrl+Alt+E (ED starts here) to calibrate.'
