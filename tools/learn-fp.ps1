# learn-fp.ps1 — 为一部剧生成 OP 声音指纹，之后每一集按内容自动定位片头。
#
# 用法（先用热键在一集上标好 op_start / op_end，或者直接给时间）：
#   powershell -File tools\learn-fp.ps1 -File "D:\...\S01E01.mkv"
#   powershell -File tools\learn-fp.ps1 -File "D:\...\S01E01.mkv" -OpStart 0 -OpEnd 96
#   powershell -File tools\learn-fp.ps1 -File "D:\...\S01E01.mkv" -EdFromEnd 150
#
# 做的事：从这一集切出 [op_start, op_end] 的 chromaprint 指纹，写到
# skip.ini 同目录 fp\<剧名>.op.fp，并在 [剧名] 里写 op_fp / op_start / op_end。
# 之后守护在每集开头用指纹找 OP 的实际位置：冷开场有没有、多长都不影响。
param(
    [Parameter(Mandatory = $true)][string]$File,
    [string]$Series,
    [string]$Ini,
    [string]$OpStart,
    [string]$OpEnd,
    [string]$EdFromEnd,
    [string]$Ffmpeg
)
$ErrorActionPreference = 'Stop'

function Get-IniFromDaemon {
    $p = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'pot-skip-daemon\.ps1' } | Select-Object -First 1
    if ($p) {
        # 命令行里脚本路径可能带引号也可能不带（手工启动时通常不带）
        $m = [regex]::Match($p.CommandLine, '"([^"]*pot-skip-daemon\.ps1)"')
        if (-not $m.Success) { $m = [regex]::Match($p.CommandLine, '(\S*pot-skip-daemon\.ps1)') }
        if ($m.Success) {
            # 代码在 Program Files，配置在数据目录：先看 data-dir.txt
            $codeDir = Split-Path -Parent $m.Groups[1].Value
            $ptr = Join-Path $codeDir 'data-dir.txt'
            if (Test-Path -LiteralPath $ptr) {
                try {
                    $t = [IO.File]::ReadAllText($ptr).Trim()
                    if ($t) { return (Join-Path $t 'skip.ini') }
                } catch {}
            }
            return (Join-Path $codeDir 'skip.ini')
        }
    }
    $guess = Join-Path $env:LOCALAPPDATA 'PotSkip\skip.ini'
    if (Test-Path -LiteralPath $guess) { return $guess }
    return ''
}

# 极简 ini 读取（只取某节的值）
function Get-IniValue([string]$path, [string]$section, [string]$key) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $sec = ''
    foreach ($line in [IO.File]::ReadAllLines($path)) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith(';') -or $t.StartsWith('#')) { continue }
        if ($t.StartsWith('[') -and $t.EndsWith(']')) { $sec = $t.Substring(1, $t.Length - 2).Trim(); continue }
        if ($sec -ieq $section) {
            $i = $t.IndexOf('=')
            if ($i -gt 0 -and $t.Substring(0, $i).Trim() -ieq $key) { return $t.Substring($i + 1).Trim() }
        }
    }
    return ''
}

function Set-IniValue([string]$path, [string]$section, [string]$key, [string]$value) {
    $lines = @()
    if (Test-Path -LiteralPath $path) { $lines = @([IO.File]::ReadAllLines($path)) } else { $lines = @('[global]') }
    $cur = ''; $secStart = -1; $keyLine = -1
    $pat = '^\s*' + [regex]::Escape($key) + '\s*='
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $t = $lines[$i].Trim()
        if ($t.StartsWith('[') -and $t.EndsWith(']')) {
            if ($cur -ieq $section -and $secStart -ge 0) { break }
            $cur = $t.Substring(1, $t.Length - 2).Trim()
            if ($cur -ieq $section) { $secStart = $i; $keyLine = -1 }
        } elseif ($secStart -ge 0 -and $t -imatch $pat) {
            $keyLine = $i
        }
    }
    if ($keyLine -ge 0) {
        $lines[$keyLine] = ('{0} = {1}' -f $key, $value)
    } elseif ($secStart -ge 0) {
        # 目标节是文件最后一节且后面没有任何行时，($secStart+1)..($Count-1) 是反向切片，
        # 会把节头重复写一遍
        $tail = @()
        if (($secStart + 1) -le ($lines.Count - 1)) { $tail = @($lines[($secStart + 1)..($lines.Count - 1)]) }
        $lines = @($lines[0..$secStart]) + @(('{0} = {1}' -f $key, $value)) + $tail
    } else {
        $lines += ''
        $lines += ('[{0}]' -f $section)
        $lines += ('{0} = {1}' -f $key, $value)
    }
    [IO.File]::WriteAllLines($path, $lines, (New-Object System.Text.UTF8Encoding($true)))
}

function Get-TimeSeconds([string]$v) {
    if ([string]::IsNullOrWhiteSpace($v)) { return 0 }
    $v = $v.Trim()
    if ($v -match ':') { $sec = 0.0; foreach ($x in ($v -split ':')) { $sec = $sec * 60 + [double]$x }; return $sec }
    return [double]$v
}

if (-not (Test-Path -LiteralPath $File)) { throw "找不到文件：$File" }
if (-not $Ini) { $Ini = Get-IniFromDaemon }
if (-not $Ini -or -not (Test-Path -LiteralPath $Ini)) { throw "找不到 skip.ini，用 -Ini 指定（通常在 %LOCALAPPDATA%\PotSkip\skip.ini）" }

$item = Get-Item -LiteralPath $File
if (-not $Series) { $Series = Split-Path $item.DirectoryName -Leaf }

# 时间参数按字符串收：文档里写的是 -OpEnd 1:42，[double] 会在参数绑定阶段就报错
$hasEdTail = -not [string]::IsNullOrWhiteSpace($EdFromEnd)
if ([string]::IsNullOrWhiteSpace($OpEnd)) {
    $OpEnd = Get-TimeSeconds (Get-IniValue $Ini $Series 'op_end')
} else {
    $OpEnd = Get-TimeSeconds $OpEnd
}
if ([string]::IsNullOrWhiteSpace($OpStart)) {
    $OpStart = Get-TimeSeconds (Get-IniValue $Ini $Series 'op_start')
} else {
    $OpStart = Get-TimeSeconds $OpStart
}
if ($hasEdTail) { $EdFromEnd = Get-TimeSeconds $EdFromEnd }
if ($OpEnd -le 0) { throw "[$Series] 没有 op_end，用 -OpEnd 给出这一集 OP 结束的秒数（例如 96 或 1:36）" }
$dur = $OpEnd - $OpStart
if ($dur -le 5) { throw "OP 区间太短：op_start=$OpStart op_end=$OpEnd" }

if (-not $Ffmpeg) {
    $c = Get-Command 'ffmpeg.exe' -ErrorAction SilentlyContinue
    if (-not $c) { throw '找不到 ffmpeg.exe（装一个或 -Ffmpeg 指定完整路径）' }
    $Ffmpeg = $c.Source
}

$iniDir = Split-Path -Parent $Ini
$fpDir = Join-Path $iniDir 'fp'
New-Item -ItemType Directory -Force -Path $fpDir | Out-Null
$safe = ($Series -replace '[\\/:*?"<>|\[\]]', '_')
$fpFile = Join-Path $fpDir ($safe + '.op.fp')

Write-Output ("切指纹：{0}  [{1:0.0}s .. {2:0.0}s]  {3:0.0}s" -f $item.Name, $OpStart, $OpEnd, $dur)
$a = @('-hide_banner', '-loglevel', 'error', '-nostdin',
    '-ss', ('{0:0.###}' -f $OpStart), '-t', ('{0:0.###}' -f $dur),
    '-i', $item.FullName, '-map', '0:a:0', '-ac', '1', '-ar', '11025',
    '-f', 'chromaprint', '-fp_format', 'raw', $fpFile, '-y')
# Start-Process -ArgumentList 只是拼字符串，带空格的路径必须自己加引号
# （"[Group] My Show - 01.mkv" 这类文件名几乎必带空格）
$argLine = (($a | ForEach-Object {
    $s = [string]$_
    if ($s -match '[\s"]') { '"' + ($s -replace '"', '\"') + '"' } else { $s }
}) -join ' ')
$p = Start-Process -FilePath $Ffmpeg -ArgumentList $argLine -Wait -PassThru -WindowStyle Hidden
if ($p.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $fpFile)) { throw "ffmpeg 失败（exit $($p.ExitCode)）" }
$bytes = (Get-Item $fpFile).Length
if ($bytes -lt 400) { throw "指纹太短（$bytes 字节），时间给错了？" }

$rel = 'fp\' + (Split-Path -Leaf $fpFile)
# 写 ini 之前留一份上一版：这些时间就是全部校准成果
if (Test-Path -LiteralPath $Ini) { Copy-Item -LiteralPath $Ini -Destination ($Ini + '.bak') -Force -ErrorAction SilentlyContinue }
Set-IniValue $Ini $Series 'op_fp' $rel
Set-IniValue $Ini $Series 'op_start' ('{0:0.###}' -f $OpStart)
Set-IniValue $Ini $Series 'op_end' ('{0:0.###}' -f $OpEnd)
if ($hasEdTail) { Set-IniValue $Ini $Series 'ed_from_end' ('{0:0.###}' -f $EdFromEnd) }

$hashes = [int][math]::Floor($bytes / 4)
Write-Output ("指纹已写入：{0}  ({1} hashes ≈ {2:0.0}s)" -f $fpFile, $hashes, ($hashes * 0.125))
Write-Output ("skip.ini [{0}] op_fp = {1}  op_start = {2:0}  op_end = {3:0}" -f $Series, $rel, $OpStart, $OpEnd)
if ($hasEdTail) { Write-Output ("skip.ini [{0}] ed_from_end = {1:0}" -f $Series, $EdFromEnd) }
Write-Output '守护会在下一集（或重启守护后）自动按指纹定位片头。'
