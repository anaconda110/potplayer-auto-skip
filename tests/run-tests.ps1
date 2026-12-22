# run-tests.ps1 - dependency-free tests for the parsing / matching logic.
# The daemon is dot-sourced in -TestLib mode: functions are defined, but no
# process, tray, hotkey or mutex work happens.
param()
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$script:pass = 0
$script:fail = 0
function Assert([bool]$cond, [string]$msg) {
    if ($cond) { $script:pass++ } else { $script:fail++; Write-Output ('FAIL: ' + $msg) }
}

. (Join-Path $repo 'src\pot-skip-daemon.ps1') -TestLib

# ---- 代码与数据分离：默认配置在 %LOCALAPPDATA%\PotSkip ----
Assert ($script:IniPath -eq (Join-Path (Join-Path $env:LOCALAPPDATA 'PotSkip') 'skip.ini')) 'default ini lives in the data dir'
Assert ($script:LogFile -eq (Join-Path (Join-Path $env:LOCALAPPDATA 'PotSkip') 'log.txt')) 'default log lives in the data dir'

# ---- time parsing ----
Assert ((Get-TimeSeconds '154.2') -eq 154.2) 'Get-TimeSeconds plain seconds'
Assert ((Get-TimeSeconds '2:34') -eq 154) 'Get-TimeSeconds mm:ss'
Assert ((Get-TimeSeconds '1:02:03') -eq 3723) 'Get-TimeSeconds hh:mm:ss'
Assert ((Get-TimeSeconds '') -eq 0) 'Get-TimeSeconds empty -> 0'

# ---- fixture ini + matching ----
$tmp = Join-Path $env:TEMP ('potskip-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$fixture = Join-Path $tmp 'skip.ini'
$body = @'
[global]
enabled = 1
apply_from = 2

[paths]
root = D:\Anime

[Show A]
op_start = 40
op_end = 150
ed_start = 1300
ed_end = 1400

[Show A\03]
op_end = 180

[Show B]
ed_start = 21:30

[hotkeys]
op_end = Ctrl+Alt+O
ed_start = Ctrl+Alt+E
'@
[IO.File]::WriteAllText($fixture, $body, (New-Object System.Text.UTF8Encoding($true)))
$script:IniPath = $fixture
Get-Rules

Assert ($script:GlobalEnabled -eq $true) 'global.enabled parsed'
Assert ($script:IniRoot -eq 'D:\Anime') 'paths.root parsed'
Assert ($script:Rules.Count -eq 2) 'two series sections parsed'
Assert ($script:EpRules.Count -eq 1) 'one episode override parsed'

$r = Match-Rules 'D:\Anime\Show A\Season 1\01.mkv'
Assert ($null -ne $r) 'series matched by path'
Assert ($r.op_start -eq 40 -and $r.op_end -eq 150) 'series op_start/op_end'
Assert ($r.ed_start -eq 1300 -and $r.ed_end -eq 1400) 'series ed_start/ed_end'

$r = Match-Rules 'D:\Anime\Show A\[sub][Show A][03][1080p].mkv'
Assert ($null -ne $r -and $r.op_end -eq 180) 'episode override applies op_end'
Assert ($r.op_start -eq 40) 'episode override keeps series op_start'

$r = Match-Rules 'D:\Anime\Show B\03.mkv'
Assert ($r.op_end -eq 0 -and $r.ed_start -eq 1290) 'ed-only series; mm:ss parsed'

$r = Match-Rules 'D:\Other\SHOW A\x.mkv'
Assert ($null -ne $r -and $r.op_end -eq 150) 'matching is case-insensitive'

$r = Match-Rules 'D:\Nowhere\x.mkv'
Assert ($null -eq $r) 'unknown file -> no rule'

# ---- WebDAV/HTTP：now-playing 是 URL（/ 分隔、percent-encoded、带查询串） ----
$url = 'http://u:p@192.168.6.229:5678/dav/Anime/Show%20A/S01E01.mp4?WithCaption'
$r = Match-Rules $url
Assert ($null -ne $r -and $r.op_end -eq 150) 'URL path matches a series (decoded, / separators, query stripped)'
$r = Match-Rules 'http://h/dav/Anime/Show%20A/Show%20A%20-%20S01E03.mkv'
Assert ($null -ne $r -and $r.op_end -eq 180) 'URL path still gets the episode override'
Assert ((Get-SeriesName 'http://u:p@h/dav/%E4%BB%99%E9%80%86/S01E169.mp4?WithCaption') -eq '仙逆') 'series name from a URL is decoded'
Assert ((Get-EpisodeNo 'http://u:p@h/dav/%E4%BB%99%E9%80%86/S01E169.mp4?WithCaption') -eq 169) 'episode number from a URL'
Assert ((ConvertTo-MatchPath 'D:\Anime\Show A\01.mkv') -eq 'D:\Anime\Show A\01.mkv') 'local paths are left alone'
Assert ((ConvertTo-MatchPath '\\nas\share\Show A\01.mkv') -eq '\\nas\share\Show A\01.mkv') 'UNC paths are left alone'

# ---- episode number parsing ----
Assert ((Get-EpisodeNo 'D:\Anime\Show\S01E22.mkv') -eq 22) 'S01E22 -> 22 (season digits are not the episode)'
Assert ((Get-EpisodeNo 'D:\Anime\Show\Show.S01E05.1080p.mkv') -eq 5) 'Show.S01E05.1080p -> 5'
Assert ((Get-EpisodeNo 'D:\Anime\Show\S02.E13.mkv') -eq 13) 'S02.E13 -> 13'
Assert ((Get-EpisodeNo 'D:\Anime\Show\第05集.mkv') -eq 5) '第05集 -> 5'
Assert ((Get-EpisodeNo 'D:\Anime\Show\EP07.mkv') -eq 7) 'EP07 -> 7'
Assert ((Get-EpisodeNo 'D:\Anime\Show\02.mkv') -eq 2) 'bare 02 -> 2'
Assert ((Get-EpisodeNo 'D:\Anime\Show\02 [1080p].mkv') -eq 2) 'bare 02 with 1080p tag -> 2'
Assert ((Get-EpisodeNo 'D:\Anime\Show\no-episode-here.mkv') -eq 0) 'no number -> 0'

# ---- Save-IniValue ----
Save-IniValue $fixture 'Show A' 'op_end' '160'
$ini2 = Read-IniFile $fixture
Assert ((Get-TimeSeconds $ini2['Show A']['op_end']) -eq 160) 'Save-IniValue updates existing key'
Assert ($ini2.ContainsKey('Show A\03')) 'Save-IniValue preserves other sections'
Assert ((Get-TimeSeconds $ini2['Show A\03']['op_end']) -eq 180) 'other sections intact'
Assert ($ini2['global']['apply_from'] -eq '2') 'global section intact'
Save-IniValue $fixture 'Show C' 'op_end' '100'
$ini3 = Read-IniFile $fixture
Assert ((Get-TimeSeconds $ini3['Show C']['op_end']) -eq 100) 'Save-IniValue appends new section'

# ---- hotkey spec parsing ----
$hk = ConvertTo-Hotkey 'Ctrl+Alt+O'
Assert ($null -ne $hk -and $hk.vk -eq 0x4F -and $hk.mods -band 0x2 -and $hk.mods -band 0x1) 'Ctrl+Alt+O -> vk O with Ctrl+Alt'
Assert (-not ($hk.mods -band 0x4)) 'no Shift in Ctrl+Alt+O'
$hk = ConvertTo-Hotkey 'Ctrl+Alt+Shift+E'
Assert ($hk.vk -eq 0x45 -and ($hk.mods -band 0x4) -ne 0) 'Shift adds MOD_SHIFT'
$hk = ConvertTo-Hotkey 'Ctrl+Alt+F5'
Assert ($hk.vk -eq 0x74) 'F5 -> VK_F5'
$hk = ConvertTo-Hotkey 'Alt+7'
Assert ($hk.vk -eq 0x37) 'digit 7 -> VK_7'
Assert ($null -eq (ConvertTo-Hotkey '')) 'empty spec rejected'
Assert ($null -eq (ConvertTo-Hotkey 'Ctrl+Foo')) 'unknown key rejected'
$specs = Get-HotkeySpecs @{}
Assert ($specs.Count -eq 5 -and $specs[0].spec -eq 'Ctrl+Alt+O' -and $specs[4].action -eq 'toggle') 'default hotkey specs'
Assert (($specs | Where-Object { $_.action -eq 'ed_tail' }).spec -eq 'Ctrl+Alt+Shift+T') 'ed_tail hotkey default'
$specs2 = Get-HotkeySpecs @{ hotkeys = @{ ed_start = 'Ctrl+Alt+9' } }
Assert ($specs2[1].vk -eq 0x39) '[hotkeys] overrides a single action'
Assert ($specs2[0].spec -eq 'Ctrl+Alt+O') 'other actions keep defaults'

# ---- 指纹投票偏移 ----
$ref = New-Object 'uint32[]' 200
for ($i = 0; $i -lt $ref.Length; $i++) { $ref[$i] = [uint32]($i * 7 + 1) }
$cand = New-Object 'uint32[]' 600
for ($i = 0; $i -lt $cand.Length; $i++) { $cand[$i] = [uint32](100000 + $i * 13) }
$shift = 137
for ($i = 0; $i -lt $ref.Length; $i++) { $cand[$shift + $i] = $ref[$i] }
$hit = Get-FpOffset $ref $cand
Assert ($null -ne $hit -and $hit.offset -eq $shift) 'fingerprint offset found'
Assert ($hit.coverage -ge 0.99) 'fingerprint coverage full on identical block'
$miss = New-Object 'uint32[]' 600
for ($i = 0; $i -lt $miss.Length; $i++) { $miss[$i] = [uint32](500000 + $i * 17) }
$none = Get-FpOffset $ref $miss
Assert ($null -eq $none -or $none.coverage -lt 0.05) 'no shared block -> negligible coverage'

# ---- op_fp / ed_from_end 解析 ----
$fixture2 = Join-Path $tmp 'skip2.ini'
$body2 = @'
[global]
enabled = 1

[Show FP]
op_start = 5
op_end = 95
op_fp = fp\show fp.op.fp
op_search = 600
ed_from_end = 150
'@
[IO.File]::WriteAllText($fixture2, $body2, (New-Object System.Text.UTF8Encoding($true)))
$script:IniPath = $fixture2
Get-Rules
$fpRule = Match-Rules 'D:\Anime\Show FP\03.mkv'
Assert ($fpRule.op_fp -eq 'fp\show fp.op.fp') 'op_fp parsed'
Assert ($fpRule.op_search -eq 600) 'op_search parsed'
Assert ($fpRule.ed_from_end -eq 150) 'ed_from_end parsed'
$resolved = Resolve-IniPath $fpRule.op_fp
Assert ($resolved -eq (Join-Path $tmp 'fp\show fp.op.fp')) 'relative op_fp resolves against ini dir'
$abs = 'C:\x\y.op.fp'
Assert ((Resolve-IniPath $abs) -eq $abs) 'absolute op_fp kept'

# ---- 非法时间值不再抛异常（一个手滑的键不该让守护停摆） ----
Assert ((Get-TimeSeconds '2:1x') -eq 0) 'malformed time -> 0, no throw'
Assert ((Get-TimeSeconds 'abc') -eq 0) 'non-numeric time -> 0, no throw'
$badIni = Join-Path $tmp 'bad.ini'
[IO.File]::WriteAllText($badIni, "[Show B]`r`nop_end = 2:1x`r`ned_start = 100`r`n", (New-Object System.Text.UTF8Encoding($true)))
$script:IniPath = $badIni
try { Get-Rules; Assert $true 'Get-Rules survives a malformed value' } catch { Assert $false ('Get-Rules survives a malformed value: ' + $_.Exception.Message) }
$badRule = Match-Rules 'D:\Anime\Show B\01.mkv'
Assert ($badRule.op_end -eq 0 -and $badRule.ed_start -eq 100) 'malformed key -> 0, sibling keys still parsed'

# ---- 自然播放越界判定 ----
Assert (Test-NaturalCrossing 1000 1400 1200) 'crossing: 1.0s -> 1.4s over 1.2s edge'
Assert (-not (Test-NaturalCrossing -1 1400 1200)) 'crossing: resume (prev<0) never triggers'
Assert (-not (Test-NaturalCrossing 1300 1400 1200)) 'crossing: already past the edge'
Assert (-not (Test-NaturalCrossing 1000 5000 1200)) 'crossing: 4s jump is a seek, not playback'
Assert (-not (Test-NaturalCrossing 1400 1000 1200)) 'crossing: backwards never triggers'

# ---- 越界二次确认：拖拽会停在越界点，自然播放会继续 ----
$script:St = @{ armEdge = 0L; armAt = 0L }
Assert (-not (Test-CrossingReady 1000 1400 1200)) 'crossing confirm: first sighting only arms'
Assert (-not (Test-CrossingReady 1400 1400 1200)) 'crossing confirm: paused at the edge does not fire'
Assert (Test-CrossingReady 1400 1800 1200) 'crossing confirm: advancing after the arm fires'
$script:St = @{ armEdge = 0L; armAt = 0L }
Assert (-not (Test-CrossingReady 1000 9000 1200)) 'crossing confirm: long jump (drag) never arms'
Assert (-not (Test-CrossingReady 9000 9400 1200)) 'crossing confirm: drag never fires'
$script:St = @{ armEdge = 0L; armAt = 0L }
Assert (-not (Test-CrossingReady 1000 1400 1200)) 'crossing confirm: arm'
Assert (-not (Test-CrossingReady 1400 1000 1200)) 'crossing confirm: going back below the edge disarms'
Assert (-not (Test-CrossingReady 1000 1400 1200)) 'crossing confirm: re-arms after the backward seek'
Assert (Test-CrossingReady 1400 1800 1200) 'crossing confirm: fires after re-arming'

# ---- 单集覆盖按集数边界匹配（不是子串） ----
$script:IniPath = $fixture
Get-Rules
$r = Match-Rules 'D:\Anime\Show A\Show A - S01E103.mkv'
Assert ($r.op_end -eq 160) 'E103 does not borrow the [Show A\03] override'
$r = Match-Rules 'D:\Anime\Show A\Show A - S01E2030.mkv'
Assert ($r.op_end -eq 160) 'E2030 does not borrow the [Show A\03] override'
$r = Match-Rules 'D:\Anime\Show A\Show A - S01E03.mkv'
Assert ($r.op_end -eq 180) 'E03 still gets the [Show A\03] override'

# ---- Save-IniValue：节头是文件最后一行时不能重复写节头 ----
$tailIni = Join-Path $tmp 'tail.ini'
[IO.File]::WriteAllText($tailIni, "[global]`r`nenabled = 1`r`n`r`n[New Show]", (New-Object System.Text.UTF8Encoding($true)))
Save-IniValue $tailIni 'New Show' 'op_end' '95'
$tailLines = @([IO.File]::ReadAllLines($tailIni))
$headerCount = @($tailLines | Where-Object { $_.Trim() -eq '[New Show]' }).Count
Assert ($headerCount -eq 1) 'trailing empty section keeps a single header'
Assert ((Get-TimeSeconds (Read-IniFile $tailIni)['New Show']['op_end']) -eq 95) 'trailing empty section gets the key'

# ---- Save-IniValue 留一份上一版 ----
Assert (Test-Path ($tailIni + '.bak')) 'Save-IniValue keeps a .bak of the previous version'

# ---- ffmpeg 参数：带空格的路径必须加引号 ----
$argLine = ConvertTo-ArgString @('-i', 'D:\Anime\My Show\01.mkv', '-t', '480')
Assert ($argLine -eq '-i "D:\Anime\My Show\01.mkv" -t 480') 'args with spaces are quoted'
Assert ((ConvertTo-ArgString @('-i', 'D:\plain\01.mkv')) -eq '-i D:\plain\01.mkv') 'args without spaces stay bare'

# ---- 指纹文件缺失时不启动搜索 ----
$noFp = Start-FpSearch 'D:\Anime\Show FP\03.mkv' @{ op_fp = 'fp\missing.fp'; op_start = 5; op_end = 95; op_search = 480 }
Assert ($null -eq $noFp) 'missing fingerprint -> no search started'

# ---- 行内注释（README 的快速开始写法） ----
$cmtIni = Join-Path $tmp 'cmt.ini'
[IO.File]::WriteAllText($cmtIni, "[My Show]`r`nop_end = 2:15      ; 片头时间`r`ned_start = 22:10   ; 片尾时间`r`n", (New-Object System.Text.UTF8Encoding($true)))
$script:IniPath = $cmtIni
Get-Rules
$cr = Match-Rules 'D:\Anime\My Show\01.mkv'
Assert ($cr.op_end -eq 135 -and $cr.ed_start -eq 1330) 'inline comments are stripped from values'

# ---- 单集段的 apply_from 继承剧段，而不是被全局默认顶掉 ----
$fixture3 = Join-Path $tmp 'skip3.ini'
[IO.File]::WriteAllText($fixture3, @'
[global]
apply_from = 2

[Show P]
op_start = 40
op_end = 150
apply_from = 5

[Show P\03]
op_end = 180

[Show P\04]
op_end = 190
apply_from = 0
'@, (New-Object System.Text.UTF8Encoding($true)))
$script:IniPath = $fixture3
Get-Rules
$r = Match-Rules 'D:\Anime\Show P\03.mkv'
Assert ($r.op_end -eq 180 -and $r.apply_from -eq 5) 'episode section inherits the series apply_from'
$r = Match-Rules 'D:\Anime\Show P\04.mkv'
Assert ($r.apply_from -eq 0) 'episode section can lower apply_from to 0'
$r = Match-Rules 'D:\Anime\Show P\10.mkv'
Assert ($r.apply_from -eq 5) 'series apply_from survives for other episodes'

# ---- 分辨率/编码标记不当集数 ----
Assert ((Get-EpisodeNo 'D:\Anime\Show\Show - 1080p x264 - 12.mkv') -eq 12) '1080p/x264 skipped, 12 is the episode'
Assert ((Get-EpisodeNo 'D:\Anime\Show\Show 4K HDR.mkv') -eq 0) '4K is not an episode number'
Assert ((Get-EpisodeNo 'D:\Anime\Show\Show - 02 [1080p].mkv') -eq 2) 'episode before the resolution tag'

# ---- 参考块不可能从文件起点之前开始 ----
$r1 = New-Object 'uint32[]' 40
for ($i = 0; $i -lt $r1.Length; $i++) { $r1[$i] = [uint32]($i + 1) }
$c1 = New-Object 'uint32[]' 400
for ($i = 0; $i -lt $c1.Length; $i++) { $c1[$i] = [uint32](9000 + $i) }
$c1[0] = 2; $c1[1] = 3   # 只有 ref[1..2] 出现在候选起点，正确偏移应为 -1
$neg = Get-FpOffset $r1 $c1
Assert ($null -eq $neg -or $neg.offset -ge 0) 'negative offsets are rejected'

# ---- 播放器进程名 ----
$pn = Get-PlayerProcessNames
Assert ($pn -contains 'PotPlayer64') 'full 64-bit player (PotPlayer64.exe) is probed'
Assert ($pn -contains 'PotPlayerMini64') 'mini 64-bit player is probed'

# ---- data-dir.txt 指针 ----
$cd = Join-Path $tmp 'codedir'
New-Item -ItemType Directory -Force -Path $cd | Out-Null
Assert ((Resolve-DataDir $cd) -eq (Join-Path $env:LOCALAPPDATA 'PotSkip')) 'no pointer -> default data dir'
[IO.File]::WriteAllText((Join-Path $cd 'data-dir.txt'), (Join-Path $tmp 'mydata'), (New-Object System.Text.UTF8Encoding($true)))
Assert ((Resolve-DataDir $cd) -eq (Join-Path $tmp 'mydata')) 'data-dir.txt overrides the default'

# ---- 日志脱敏：URL 里的账号密码不能落盘 ----
Assert ((Hide-Credentials 'now-playing: http://guest:secret@192.168.6.229:5678/dav/x.mp4') -eq 'now-playing: http://***@192.168.6.229:5678/dav/x.mp4') 'credentials in URLs are redacted'
Assert ((Hide-Credentials 'D:\Anime\Show\01.mkv') -eq 'D:\Anime\Show\01.mkv') 'plain paths are untouched'

# ---- 所有脚本必须带 UTF-8 BOM（PS 5.1 无 BOM 会按 ANSI/GBK 解析，中文注释直接炸） ----
foreach ($f in @('src\pot-skip-daemon.ps1', 'src\install.ps1', 'src\uninstall.ps1', 'tools\learn-fp.ps1', 'tests\run-tests.ps1')) {
    $b = [IO.File]::ReadAllBytes((Join-Path $repo $f))
    Assert ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) ($f + ' has a UTF-8 BOM')
}

Remove-Item $tmp -Recurse -Force
Write-Output ('{0} passed, {1} failed' -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
