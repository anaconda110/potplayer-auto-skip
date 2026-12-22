# pot-skip-daemon.ps1 — PotPlayer Auto Skip daemon
# https://github.com/anaconda110/potplayer-auto-skip
#
# Per-series automatic intro/outro skipping for PotPlayer via the official
# SDK window messages (WM_USER 0x5002/0x5004/0x5005/0x6020), polled at 400ms.
#
# Skip modes (see config/skip.example.ini):
#   op_end only            -> on episode open, jump to op_end (cold open + OP)
#   op_start + op_end      -> cold open plays; once playback naturally crosses
#                             op_start, jump to op_end (skips only the OP)
#   ed_start (+ ed_end)    -> once playback naturally crosses ed_start, jump to
#                             ed_end (empty = near file end / next episode)
# Manual seeks and resume-from-middle never trigger a skip: a crossing is only
# accepted once the next sample confirms playback is still advancing, and a
# seek the player rejects is retried on the following ticks.
#
# Global hotkeys (player does not need focus; configurable in [hotkeys]):
#   Ctrl+Alt+O          capture current time as op_end   (O = OP ends here)
#   Ctrl+Alt+E          capture current time as ed_start (E = ED starts here)
#   Ctrl+Alt+Shift+E    capture current time as ed_end   (other end of the ED)
#   Ctrl+Alt+S          pause/resume skipping            (S = Skip)
# Tray icon: pause/resume, quit. Config: %LOCALAPPDATA%\PotSkip\skip.ini (override with
# <script dir>\data-dir.txt or -Ini). Hot reload; hotkey changes need a restart.

param(
    [string]$Ini,
    [switch]$NoBalloon,
    [switch]$WriteHwndFile,
    [switch]$Heartbeat,
    [switch]$TestLib
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:Dir = $PSScriptRoot
# 代码和数据分离：代码可以装在 Program Files（对普通进程只读），
# 配置/日志/指纹必须放在可写目录，否则热键校准和日志全部失败。
# install.ps1 把数据目录写进 <代码目录>\data-dir.txt；没有就用 %LOCALAPPDATA%\PotSkip。
function Resolve-DataDir([string]$codeDir) {
    $p = Join-Path $codeDir 'data-dir.txt'
    if (Test-Path -LiteralPath $p) {
        try {
            $t = [IO.File]::ReadAllText($p).Trim()
            if ($t) { return $t }
        } catch {}
    }
    return (Join-Path $env:LOCALAPPDATA 'PotSkip')
}

$script:DataDir = Resolve-DataDir $script:Dir
if (-not $TestLib) {
    try {
        if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null }
    } catch {}
}
if (-not $Ini) { $Ini = Join-Path $script:DataDir 'skip.ini' }
$script:IniPath = $Ini
$script:LogFile = Join-Path $script:DataDir 'log.txt'

# ---------- C# 辅助（PotPlayer SDK 消息 + 消息窗口） ----------
if (-not ('PotApi' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms,System.Drawing -TypeDefinition @'
using System;
using System.Windows.Forms;
using System.Runtime.InteropServices;
using System.Text;

public class PotApi {
    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr SendMessageTimeoutW(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam, uint fuFlags, uint uTimeout, out IntPtr lpdwResult);
    [DllImport("user32.dll")]
    public static extern bool PostMessageW(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    public const uint SMTO_ABORTIFHUNG = 0x0002;

    delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int GetClassNameW(IntPtr hWnd, StringBuilder sb, int max);

    // 最小化到托盘（SW_HIDE）时 Process.MainWindowHandle 返回 0，但窗口还在。
    // 按进程号找类名以 "PotPlayer" 开头的顶层窗口。
    public static IntPtr FindWindowForPid(int pid) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p;
            GetWindowThreadProcessId(h, out p);
            if (p != (uint)pid) { return true; }
            StringBuilder sb = new StringBuilder(64);
            GetClassNameW(h, sb, 64);
            if (sb.ToString().StartsWith("PotPlayer")) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    // POT_GET_xxx：返回值即数据（ms / 状态）；-1 失败，-3 权限不足（对方提权了）
    public static long Query(IntPtr pot, uint id) {
        IntPtr res;
        IntPtr rv = SendMessageTimeoutW(pot, 0x400, (IntPtr)(long)id, IntPtr.Zero, SMTO_ABORTIFHUNG, 300, out res);
        if (rv == IntPtr.Zero) {
            if (Marshal.GetLastWin32Error() == 5) { return -3; }   // ERROR_ACCESS_DENIED (UIPI)
            return -1;
        }
        return res.ToInt64();
    }
    // POT_SET_CURRENT_TIME 0x5005（每次只跳一次，慢点没关系，别把跳转等失败）
    public static bool Seek(IntPtr pot, long ms) {
        IntPtr res;
        return SendMessageTimeoutW(pot, 0x400, (IntPtr)0x5005, (IntPtr)ms, SMTO_ABORTIFHUNG, 1500, out res) != IntPtr.Zero;
    }
}

public class SkipForm : Form {
    public const uint WM_COPYDATA = 0x004A;
    public const uint WM_HOTKEY = 0x0312;
    public struct COPYDATASTRUCT { public IntPtr dwData; public int cbData; public IntPtr lpData; }
    [DllImport("user32.dll")]
    static extern IntPtr SendMessageW(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr SendMessageTimeoutW(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam, uint fuFlags, uint uTimeout, out IntPtr lpdwResult);
    [DllImport("user32.dll")]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);
    [DllImport("user32.dll")]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    public event Action<int> Hotkey;
    public string FileNameReply;
    public uint ReplyTag;

    public SkipForm() {
        ShowInTaskbar = false;
        FormBorderStyle = FormBorderStyle.None;
    }
    // message-only 窗口（不可见、不闪窗）
    protected override CreateParams CreateParams {
        get { CreateParams cp = base.CreateParams; cp.Parent = (IntPtr)(-3); return cp; }
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == (int)WM_COPYDATA) {
            COPYDATASTRUCT cds = (COPYDATASTRUCT)Marshal.PtrToStructure(m.LParam, typeof(COPYDATASTRUCT));
            if (cds.cbData > 0 && cds.lpData != IntPtr.Zero) {
                byte[] buf = new byte[cds.cbData];
                Marshal.Copy(cds.lpData, buf, 0, cds.cbData);
                FileNameReply = Encoding.UTF8.GetString(buf);
                ReplyTag = (uint)cds.dwData.ToInt64();
            }
            m.Result = (IntPtr)1;
            return;
        }
        if (m.Msg == (int)WM_HOTKEY) {
            if (Hotkey != null) Hotkey((int)m.WParam);
            m.Result = (IntPtr)0;
            return;
        }
        base.WndProc(ref m);
    }
    // POT_GET_PLAYFILE_NAME 0x6020：发请求，回复以 WM_COPYDATA 到本窗口（调用方需泵消息）
    public void RequestFileName(IntPtr pot) {
        FileNameReply = null;
        IntPtr res;
        // 必须带超时：无界 SendMessageW 遇上卡住的播放器会把整个消息泵（托盘/热键/轮询）一起冻住
        SendMessageTimeoutW(pot, 0x400, (IntPtr)0x6020, this.Handle, 0x0002, 300, out res);
    }
}
'@
}

# ---------- 日志 ----------
# 日志会落盘：WebDAV/HTTP 播放时 now-playing 是完整 URL，里面的账号密码必须抹掉
function Hide-Credentials([string]$s) {
    if ([string]::IsNullOrEmpty($s)) { return $s }
    return [regex]::Replace($s, '://[^/@\s]+@', '://***@')
}

function Write-Log([string]$msg) {
    if ($TestLib) { return }   # 测试 dot-source 时不要往仓库目录写 log.txt
    $msg = Hide-Credentials $msg
    try {
        if ((Test-Path $script:LogFile) -and ((Get-Item $script:LogFile).Length -gt 512KB)) {
            Remove-Item $script:LogFile -Force
        }
        Add-Content -Path $script:LogFile -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg) -Encoding UTF8
    } catch {}
}

function Show-Balloon([string]$title, [string]$text) {
    if ($NoBalloon) { return }
    try { $script:Icon.ShowBalloonTip(1800, $title, $text, [System.Windows.Forms.ToolTipIcon]::Info) } catch {}
}

# ---------- 时间格式 ----------
# "154.2" / "2:34" / "1:02:03.5" -> 秒
# 非法值返回 0 而不是抛异常：手滑写个 op_end = 2:1x 不该让整个守护停摆
function Get-TimeSeconds([string]$v) {
    if ([string]::IsNullOrWhiteSpace($v)) { return 0 }
    $v = $v.Trim()
    try {
        if ($v -match ':') {
            $sec = 0.0
            foreach ($x in ($v -split ':')) { $sec = $sec * 60 + [double]$x }
            return $sec
        }
        return [double]$v
    } catch {
        Write-Log ('bad-time-value: "' + $v + '" -> 0')
        return 0
    }
}

# 自然播放越过边界：相邻两次采样都在前进、步长正常、prev 在边界前、cur 在边界后。
# 手动拖进度条 / 断点续播（prev < 0）都不满足，所以不会误触。
function Test-NaturalCrossing([long]$prev, [long]$cur, [long]$edge) {
    return ($prev -ge 0 -and $prev -lt $edge -and $cur -ge $edge -and ($cur - $prev) -lt 3000)
}

# 越界后还要再确认一次"仍在前进"才真正跳：手动拖动会停在越界点，自然播放会继续。
# 代价是跳过晚一个 tick（400ms），换来拖进 OP/片尾不会被硬拽走。
function Test-CrossingReady([long]$prev, [long]$cur, [long]$edge) {
    $s = $script:St
    if ($cur -lt $edge) { $s.armEdge = 0; return $false }        # 退回边界前：撤销
    if (Test-NaturalCrossing $prev $cur $edge) {
        $s.armEdge = $edge; $s.armAt = $cur                      # 第一次看到越界：先记账
        return $false
    }
    if ($s.armEdge -ne $edge) { return $false }
    if ($cur -le $s.armAt) { return $false }                     # 没前进（暂停 / 拖拽停下）
    $s.armEdge = 0
    return $true
}

# 跳转并回报真实落点：PotPlayer 会吸附到前一个关键帧，查询到的位置才可信
function Invoke-SkipSeek([long]$target) {
    if (-not [PotApi]::Seek($script:Pot, $target)) { return @{ ok = $false; cur = $target } }
    $c = [PotApi]::Query($script:Pot, 0x5004)
    if ($c -lt 0) { $c = $target }
    return @{ ok = $true; cur = $c }
}

# 发起跳转：成功才 latch；被拒（1500ms 超时/窗口忙）就记 pending，下一 tick 节流重试。
# $kind = 'op' | 'ed'，决定成功后置哪个 done 标志。
function Start-Skip([long]$target, [string]$kind, [string]$label) {
    $script:St.skipKind = $kind
    $script:St.skipTarget = $target
    $script:St.skipTries = 0
    $script:St.lastSeekTry = [datetime]::Now
    $r = Invoke-SkipSeek $target
    if ($r.ok) {
        if ($kind -eq 'op') { $script:St.opStartDone = $true } else { $script:St.edDone = $true }
        $script:St.skipPending = $false
        Write-Log ('{0}: -> {1}' -f $label, (Format-Sec ($target / 1000)))
    } else {
        $script:St.skipPending = $true
        Write-Log ('{0}: seek rejected, retry next tick' -f $label)
    }
    return $r.cur
}

# 重试上一 tick 被拒的跳转
function Resume-Skip {
    $script:St.lastSeekTry = [datetime]::Now
    $script:St.skipTries = [int]$script:St.skipTries + 1
    $r = Invoke-SkipSeek $script:St.skipTarget
    if ($r.ok) {
        if ($script:St.skipKind -eq 'op') { $script:St.opStartDone = $true } else { $script:St.edDone = $true }
        $script:St.skipPending = $false
        Write-Log ('skip-retry: -> {0} ok after {1} tries' -f (Format-Sec ($script:St.skipTarget / 1000)), $script:St.skipTries)
    } elseif (($script:St.skipTries % 5) -eq 0) {
        Write-Log ('skip-retry: still rejected ({0} tries)' -f $script:St.skipTries)
    }
    return $r.cur
}

function Format-Sec([double]$s) {
    $neg = ''
    if ($s -lt 0) { $neg = '-'; $s = -$s }
    $m = [int][math]::Floor($s / 60)
    $r = $s - $m * 60
    return ('{0}{1}:{2:00.0}' -f $neg, $m, $r)
}

# ---------- 声音指纹（chromaprint）：按内容定位 OP，冷开场多长都不影响 ----------
$script:FpHop = 0.125          # chromaprint raw: 8 个子指纹/秒
$script:Ffmpeg = $null

function Get-FfmpegPath {
    if ($null -ne $script:Ffmpeg) { return $script:Ffmpeg }
    $script:Ffmpeg = ''
    $c = Get-Command 'ffmpeg.exe' -ErrorAction SilentlyContinue
    if ($c) { $script:Ffmpeg = $c.Source }
    return $script:Ffmpeg
}

function Resolve-IniPath([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    if ([IO.Path]::IsPathRooted($p)) { return $p }
    return (Join-Path (Split-Path -Parent $script:IniPath) $p)
}

# chromaprint raw -> uint32[]（小端）
function Read-FpFile([string]$path) {
    # -LiteralPath：番剧文件名/目录名里的 [ ] 会被 Test-Path 当通配符
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($bytes.Length -lt 16) { return $null }
    $n = [int][math]::Floor($bytes.Length / 4)
    $arr = New-Object 'uint32[]' $n
    [Buffer]::BlockCopy($bytes, 0, $arr, 0, $n * 4)
    return , $arr
}

# 在 cand 里找 ref 出现的偏移（投票法）。返回 @{ offset; votes; coverage } 或 $null
function Get-FpOffset($ref, $cand) {
    if ($null -eq $ref -or $null -eq $cand) { return $null }
    if ($ref.Length -lt 32 -or $cand.Length -lt $ref.Length) { return $null }
    $pos = @{}
    for ($j = 0; $j -lt $cand.Length; $j++) {
        $h = $cand[$j]
        $lst = $pos[$h]
        if ($null -eq $lst) {
            $lst = New-Object 'System.Collections.Generic.List[int]'
            $pos[$h] = $lst
        }
        $lst.Add($j)
    }
    $votes = @{}
    for ($i = 0; $i -lt $ref.Length; $i++) {
        $lst = $pos[$ref[$i]]
        if ($null -eq $lst) { continue }
        for ($k = 0; $k -lt $lst.Count; $k++) {
            $off = $lst[$k] - $i
            if ($off -lt 0) { continue }   # 参考块不可能从文件起点之前开始
            if ($votes.ContainsKey($off)) { $votes[$off] = $votes[$off] + 1 } else { $votes[$off] = 1 }
        }
    }
    if ($votes.Count -eq 0) { return $null }
    $bestOff = 0
    $best = 0
    foreach ($k in $votes.Keys) {
        if ($votes[$k] -gt $best) { $best = $votes[$k]; $bestOff = $k }
    }
    return @{ offset = [int]$bestOff; votes = [int]$best; coverage = [double]$best / $ref.Length }
}

# 把文件前 seconds 秒转成 chromaprint raw（异步：不等待，返回 Process）
# Start-Process -ArgumentList 是拼成一个命令行字符串，不会替参数加引号；
# "D:\Anime\My Show\01.mkv" 会被拆成两个参数，指纹功能对带空格的路径直接失效。
function ConvertTo-ArgString([string[]]$a) {
    $out = @()
    foreach ($x in $a) {
        if ($null -eq $x) { continue }
        $s = [string]$x
        if ($s -match '[\s"]') { $out += ('"' + ($s -replace '"', '\"') + '"') } else { $out += $s }
    }
    return ($out -join ' ')
}

function Start-FpDecode([string]$file, [double]$seconds, [string]$outPath) {
    $ff = Get-FfmpegPath
    if (-not $ff) { return $null }
    $a = @('-hide_banner', '-loglevel', 'error', '-nostdin', '-t', ('{0:0.###}' -f $seconds),
        '-i', $file, '-map', '0:a:0', '-ac', '1', '-ar', '11025',
        '-f', 'chromaprint', '-fp_format', 'raw', $outPath, '-y')
    try {
        return (Start-Process -FilePath $ff -ArgumentList (ConvertTo-ArgString $a) -PassThru -WindowStyle Hidden -ErrorAction Stop)
    } catch { return $null }
}

# 一次指纹搜索（异步）。job = @{ proc; out; ref; refLen; window; max; deadline; done; result }
# 两段式：先解前 $script:FpStage1 秒（绝大多数剧的 OP 都在前 2.5 分钟内），没命中再解到 op_search。
$script:FpStage1 = 150
$script:FpMinCoverage = 0.30   # 低于这个投票覆盖率宁可退回固定时间，也不跳到错位置
$script:FpCache = @{}          # path|size|mtime -> @{start;len;coverage}：同一集只解一次

function New-FpTempPath {
    return (Join-Path ([IO.Path]::GetTempPath()) ('potskip-fp-' + [guid]::NewGuid().ToString('N') + '.bin'))
}

function Start-FpSearch([string]$file, $rule) {
    $ref = Read-FpFile (Resolve-IniPath $rule.op_fp)
    if ($null -eq $ref) {
        Write-Log ('op-detect: fingerprint missing/unreadable: ' + $rule.op_fp)
        return $null
    }
    $refLen = 0
    if ($rule.op_end -gt $rule.op_start) { $refLen = $rule.op_end - $rule.op_start }
    # 指纹文件才是"参考块有多长"的真值：ini 里的 op_end 后来被改过也不能跳过界
    $refDur = $ref.Length * $script:FpHop
    if ($refLen -le 0 -or $refLen -gt $refDur) { $refLen = $refDur }
    $max = $rule.op_search
    if ($max -le 0) { $max = 480 }
    $key = $null
    try {
        $fi = Get-Item -LiteralPath $file
        # 指纹文件本身也要进 key：重跑 learn-fp 后路径不变，但参考块变了
        $fpFi = Get-Item -LiteralPath (Resolve-IniPath $rule.op_fp) -ErrorAction SilentlyContinue
        $fpId = ''
        if ($fpFi) { $fpId = ('{0}|{1}' -f $fpFi.Length, $fpFi.LastWriteTimeUtc.Ticks) }
        $key = ('{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}' -f $file, $fi.Length, $fi.LastWriteTimeUtc.Ticks, $rule.op_fp, $rule.op_start, $rule.op_end, $rule.op_search, $fpId)
    } catch {}
    if ($key -and $script:FpCache.ContainsKey($key)) {
        return @{ file = $file; key = $key; proc = $null; out = ''; ref = $ref; refLen = $refLen; window = 0;
            max = 0; deadline = [datetime]::MaxValue; done = $true; result = $script:FpCache[$key] }
    }
    $window = [math]::Min($script:FpStage1, $max)
    $out = New-FpTempPath
    $p = Start-FpDecode $file $window $out
    if (-not $p) {
        Remove-Item $out -Force -ErrorAction SilentlyContinue
        Write-Log 'op-detect: ffmpeg unavailable, fall back to fixed times'
        return $null
    }
    return @{ file = $file; key = $key; proc = $p; out = $out; ref = $ref; refLen = $refLen; window = $window;
        max = $max; deadline = [datetime]::Now.AddSeconds(20); done = $false; result = $null }
}

# 每次 tick 调一次：进程没结束就返回，结束了就投票出结果（必要时扩大到第二段）
function Complete-FpSearch($job) {
    if ($null -eq $job -or $job.done) { return $job }
    if (-not $job.proc.HasExited) {
        if ([datetime]::Now -gt $job.deadline) {
            try { $job.proc.Kill() } catch {}
            Remove-Item $job.out -Force -ErrorAction SilentlyContinue
            $job.done = $true
            Write-Log 'op-detect: ffmpeg timeout, fall back to fixed times'
        }
        return $job
    }
    $cand = $null
    $decoded = $false
    if ($job.proc.ExitCode -eq 0) { $cand = Read-FpFile $job.out; $decoded = $true }
    Remove-Item $job.out -Force -ErrorAction SilentlyContinue
    if ($null -ne $cand) {
        $r = Get-FpOffset $job.ref $cand
        if ($r -and $r.coverage -ge $script:FpMinCoverage) {
            $job.done = $true
            $job.result = @{ start = [double]$r.offset * $script:FpHop; len = $job.refLen; coverage = $r.coverage }
            if ($job.key) {
                if ($script:FpCache.Count -ge 200) { $script:FpCache.Clear() }
                $script:FpCache[$job.key] = $job.result
            }
            return $job
        }
    }
    # 只有"解出来了但没命中"才值得扩大窗口；解码失败重试更大一段只是白等
    if ($decoded -and $job.window -lt $job.max) {
        $job.window = $job.max
        $job.out = New-FpTempPath
        $job.deadline = [datetime]::Now.AddSeconds(20)
        $p = Start-FpDecode $job.file $job.window $job.out
        if ($p) { $job.proc = $p; return $job }
        Remove-Item $job.out -Force -ErrorAction SilentlyContinue
    }
    $job.done = $true
    return $job
}

function Stop-FpSearch($job) {
    if ($null -eq $job) { return }
    if ($job.proc) { try { if (-not $job.proc.HasExited) { $job.proc.Kill() } } catch {} }
    if ($job.out) { Remove-Item $job.out -Force -ErrorAction SilentlyContinue }
    $job.done = $true
}

# ---------- INI 读写 ----------
function Read-IniFile([string]$path) {
    $ini = @{}
    if (-not (Test-Path -LiteralPath $path)) { return $ini }
    $sec = ''
    foreach ($line in [IO.File]::ReadAllLines($path)) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith(';') -or $t.StartsWith('#')) { continue }
        if ($t.StartsWith('[') -and $t.EndsWith(']')) {
            $sec = $t.Substring(1, $t.Length - 2).Trim()
            if (-not $ini.ContainsKey($sec)) { $ini[$sec] = @{} }
            continue
        }
        $i = $t.IndexOf('=')
        if ($i -gt 0 -and $sec -ne '') {
            # 行内注释：README 的快速开始就是 op_end = 2:15  ; 片头时间，
            # 不去掉的话值里混进注释，解析失败等于这条规则不存在
            $v = ($t.Substring($i + 1) -replace '\s;.*$', '')
            $ini[$sec][$t.Substring(0, $i).Trim().ToLower()] = $v.Trim()
        }
    }
    return $ini
}

# 原地更新某一节某键（保留注释），节不存在则追加
function Save-IniValue([string]$path, [string]$section, [string]$key, [string]$value) {
    $lines = @()
    if (Test-Path -LiteralPath $path) { $lines = [IO.File]::ReadAllLines($path) } else { $lines = @('[global]') }
    $cur = ''
    $secStart = -1
    $keyLine = -1
    $pat = '^\s*' + [regex]::Escape($key) + '\s*='
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $t = $lines[$i].Trim()
        if ($t.StartsWith('[') -and $t.EndsWith(']')) {
            if ($cur -ieq $section) { break }   # 目标节到此结束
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
        # 会把节头重复写一遍（旧实现）；空切片要显式处理
        $tail = @()
        if (($secStart + 1) -le ($lines.Count - 1)) { $tail = @($lines[($secStart + 1)..($lines.Count - 1)]) }
        $lines = @($lines[0..$secStart]) + @(('{0} = {1}' -f $key, $value)) + $tail
    } else {
        $lines += ''
        $lines += ('[{0}]' -f $section)
        $lines += ('{0} = {1}' -f $key, $value)
    }
    # 落盘前留一份上一版：skip.ini 是唯一的校准成果（丢过整目录一次），误写能拿回来
    if (Test-Path -LiteralPath $path) { Copy-Item -LiteralPath $path -Destination ($path + '.bak') -Force -ErrorAction SilentlyContinue }
    [IO.File]::WriteAllLines($path, $lines, (New-Object System.Text.UTF8Encoding($true)))
}

# ---------- 规则 ----------
# PotPlayer 播 WebDAV/HTTP 时 now-playing 是完整 URL：分隔符是 /，中文等非 ASCII
# 目录名是 percent-encoded（%E4%BB%99%E9%80%86），还可能带 ?WithCaption 查询串。
# 节名匹配和剧名推断都按本地路径写（\节名\），不归一化的话这些剧一条规则都匹配不上，
# 而且热键校准会把 %E4%BB%99%E9%80%86 当成剧名写进 ini，永远匹配不到自己。
function ConvertTo-MatchPath([string]$path) {
    if ([string]::IsNullOrEmpty($path)) { return '' }
    $p = $path
    if ($p -match '^[A-Za-z][A-Za-z0-9+.-]*://') {
        $i = $p.IndexOf('?')
        if ($i -ge 0) { $p = $p.Substring(0, $i) }
        try { $p = [Uri]::UnescapeDataString($p) } catch {}
    }
    return $p.Replace('/', '\')
}

function Get-Rules {
    $ini = Read-IniFile $script:IniPath
    $script:GlobalEnabled = $true
    if ($ini['global'] -and $null -ne $ini['global']['enabled']) {
        $script:GlobalEnabled = ($ini['global']['enabled'] -eq '1')
    }
    $defApply = 2
    if ($ini['global'] -and $ini['global']['apply_from']) { $defApply = [int](Get-TimeSeconds $ini['global']['apply_from']) }
    $script:IniRoot = ''
    if ($ini['paths'] -and $ini['paths']['root']) { $script:IniRoot = $ini['paths']['root'].Trim().TrimEnd('\') }

    $rules = @()
    $eprules = @()
    foreach ($sec in $ini.Keys) {
        if ($sec -ieq 'global' -or $sec -ieq 'paths' -or $sec -ieq 'hotkeys') { continue }
        $s = $ini[$sec]
        $op = Get-TimeSeconds $s['op_end']
        $os = Get-TimeSeconds $s['op_start']
        $es = Get-TimeSeconds $s['ed_start']
        $ee = Get-TimeSeconds $s['ed_end']
        $ofp = ''
        if ($s['op_fp']) { $ofp = $s['op_fp'].Trim() }
        $efe = Get-TimeSeconds $s['ed_from_end']
        $osrch = Get-TimeSeconds $s['op_search']
        if ($osrch -le 0) { $osrch = 480 }
        $af = $defApply
        if ($s['apply_from']) { $af = [int](Get-TimeSeconds $s['apply_from']) }
        if ($sec.Contains('\')) {
            $parent = $sec.Split('\')[0]
            $ep = $sec.Substring($sec.IndexOf('\') + 1)
            # 单集段没写 apply_from 时用 -1 表示"继承剧段"，别被全局默认值顶掉
            $epAf = -1
            if ($s['apply_from']) { $epAf = [int](Get-TimeSeconds $s['apply_from']) }
            $eprules += @{ section = $parent; ep = $ep; op_start = $os; op_end = $op; ed_start = $es; ed_end = $ee; apply_from = $epAf; op_fp = $ofp; ed_from_end = $efe; op_search = $osrch }
        } else {
            $rules += @{ section = $sec; op_start = $os; op_end = $op; ed_start = $es; ed_end = $ee; apply_from = $af; op_fp = $ofp; ed_from_end = $efe; op_search = $osrch }
        }
    }
    $script:Rules = $rules
    $script:EpRules = $eprules
}

function Match-Rules([string]$path) {
    $mp = ConvertTo-MatchPath $path
    $pl = $mp.ToLower()
    $best = $null
    $bestLen = -1
    foreach ($r in $script:Rules) {
        $pat = ('\' + $r.section.TrimEnd('\') + '\').ToLower()
        if ($pl.Contains($pat) -and $r.section.Length -gt $bestLen) { $best = $r; $bestLen = $r.section.Length }
    }
    if ($best) {
        $fn = [IO.Path]::GetFileName($mp).ToLower()
        $epBest = $null
        $ebl = -1
        foreach ($e in $script:EpRules) {
            if ($e.section.ToLower() -ne $best.section.ToLower()) { continue }
            # [Show\03] 只匹配独立的 03：S01E03 命中，S01E103 / 2030 不命中
            # （旧实现是 .Contains("03")，103、2030 都会套用第 3 集的覆盖）
            $hit = $false
            if ($e.ep -match '^\d+$') {
                $hit = ($fn -match ('(?<!\d)0*' + [int]$e.ep + '(?!\d)'))
            } else {
                $hit = $fn.Contains($e.ep.ToLower())
            }
            if ($hit -and $e.ep.Length -gt $ebl) { $epBest = $e; $ebl = $e.ep.Length }
        }
        if ($epBest) {
            $m = @{ section = $best.section; op_start = $best.op_start; op_end = $best.op_end; ed_start = $best.ed_start; ed_end = $best.ed_end; apply_from = $best.apply_from; op_fp = $best.op_fp; ed_from_end = $best.ed_from_end; op_search = $best.op_search }
            foreach ($k in @('op_start', 'op_end', 'ed_start', 'ed_end')) { if ($epBest[$k] -gt 0) { $m[$k] = $epBest[$k] } }
            if ($epBest.op_fp) { $m.op_fp = $epBest.op_fp }
            if ($epBest.ed_from_end -gt 0) { $m.ed_from_end = $epBest.ed_from_end }
            if ($epBest.apply_from -ge 0) { $m.apply_from = $epBest.apply_from }
            return $m
        }
    }
    return $best
}

# 已有配置里匹配当前路径的节名（没有则 $null）
function Match-SeriesSection([string]$path) {
    $r = Match-Rules $path
    if ($r) { return $r.section }
    return $null
}

# 从文件路径推断"剧名"（root 下第一级目录；否则上级目录）
function Get-SeriesName([string]$path) {
    $path = ConvertTo-MatchPath $path
    $root = $script:IniRoot
    if ($root -and $path.ToLower().StartsWith($root.ToLower() + '\')) {
        $rest = $path.Substring($root.Length + 1)
        $comp = $rest.Split('\')[0]
        if ($comp) { return $comp }
    }
    $dir = [IO.Path]::GetDirectoryName($path)
    $leaf = Split-Path $dir -Leaf
    if ($leaf -ieq '01-99' -or -not $leaf) { return [IO.Path]::GetFileNameWithoutExtension($path) }
    return $leaf
}

function Get-EpisodeNo([string]$path) {
    $base = [IO.Path]::GetFileNameWithoutExtension((ConvertTo-MatchPath $path))
    # SxxExx 优先：S01E22 里的 E22 才是集数，season 的 01 不是
    # （老实现取第一个数字，S01E22 会得到 1，配合 apply_from=2 等于永不自跳）
    $m = [regex]::Match($base, '(?i)(?:^|[^0-9A-Za-z])S\d{1,2}[\s._-]*E(?:P)?[\s._-]*(\d{1,4})(?!\d)')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    # 第05集 / 第12话
    $m = [regex]::Match($base, '第\s*(\d{1,4})\s*[集话話]')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    # EP07 / E07 / Ep.05（不粘在别的字母上）
    $m = [regex]::Match($base, '(?i)(?:^|[^A-Za-z])E(?:P)?[\s._-]*(\d{1,4})(?!\d)')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    # 裸数字：02.mkv / 01-02.mkv —— 跳过分辨率/编码标记，避免 1080p、x264、4K 被当成集数
    foreach ($m in [regex]::Matches($base, '(?<!\d)(\d{1,4})(?!\d)')) {
        $v = [int]$m.Groups[1].Value
        $after = $base.Substring($m.Index + $m.Length)
        $before = $base.Substring(0, $m.Index)
        if ($after -match '^(?i)[pik]') { continue }
        if ($before -match '(?i)[xh]$') { continue }
        if ($v -in 480, 576, 720, 1080, 2160, 4320) { continue }
        return $v
    }
    return 0
}

# ---------- Hotkeys ----------
# Parse a "Ctrl+Alt+O" style spec into @{ mods; vk } (RegisterHotKey parameters).
# Returns $null when the spec is invalid. MOD_ALT=1 MOD_CONTROL=2 MOD_SHIFT=4
# MOD_WIN=8 MOD_NOREPEAT=0x4000.
function ConvertTo-Hotkey([string]$spec) {
    if ([string]::IsNullOrWhiteSpace($spec)) { return $null }
    $mods = 0x4000
    $vk = 0
    foreach ($p in ($spec.Trim().Split('+') | ForEach-Object { $_.Trim().ToLower() } | Where-Object { $_ })) {
        switch ($p) {
            'ctrl' { $mods = $mods -bor 0x2 }
            'alt' { $mods = $mods -bor 0x1 }
            'shift' { $mods = $mods -bor 0x4 }
            'win' { $mods = $mods -bor 0x8 }
            default {
                if ($p -match '^[a-z]$') {
                    $vk = [int][char]($p.ToUpper()) - 65 + 0x41
                } elseif ($p -match '^[0-9]$') {
                    $vk = [int]$p + 0x30
                } elseif ($p -match '^f([1-9]|1[0-9]|2[0-4])$') {
                    $vk = 0x6F + [int]$Matches[1]
                } else {
                    return $null
                }
            }
        }
    }
    if ($vk -eq 0) { return $null }
    return @{ mods = $mods; vk = $vk; spec = $spec.Trim() }
}

# Resolve the four hotkeys from the [hotkeys] ini section, falling back to
# the mnemonic defaults. Returns a list of @{ id; action; spec; mods; vk }.
function Get-HotkeySpecs([hashtable]$ini) {
    $defaults = @{
        op_end = 'Ctrl+Alt+O'          # O = OP: mark where the OP ends
        ed_start = 'Ctrl+Alt+E'        # E = ED: mark where the ED starts
        ed_end = 'Ctrl+Alt+Shift+E'    # the other end of the ED
        ed_tail = 'Ctrl+Alt+Shift+T'   # T = Tail: mark where the ED starts, counted from the file end
        toggle = 'Ctrl+Alt+S'          # S = Skip: pause/resume
    }
    $sec = @{}
    if ($ini -and $ini['hotkeys']) { $sec = $ini['hotkeys'] }
    $out = @()
    $id = 1
    foreach ($action in @('op_end', 'ed_start', 'ed_end', 'ed_tail', 'toggle')) {
        $spec = $defaults[$action]
        if ($sec[$action.ToLower()]) { $spec = $sec[$action.ToLower()] }
        $hk = ConvertTo-Hotkey $spec
        if (-not $hk) { $hk = ConvertTo-Hotkey $defaults[$action] }
        $out += @{ id = $id; action = $action; spec = $hk.spec; mods = $hk.mods; vk = $hk.vk }
        $id++
    }
    return $out
}

# ---------- 状态 ----------
$script:Pot = [IntPtr]::Zero
$script:PotMiss = 0
$script:UipiWarned = $false
$script:LastTotal = 0
$script:St = $null
$script:LastPath = $null
$script:LastCurMs = -1L
$script:LastIniWrite = [datetime]::MinValue
$script:tickBusy = $false
$script:Rules = @()
$script:EpRules = @()
try { Get-Rules } catch { Write-Log ('ini-load-failed: ' + $_.Exception.Message) }

# 播放器可能的进程名。64 位完整版的进程是 PotPlayer64.exe（不是 PotPlayer.exe），
# 漏掉它的话，用完整版启动的用户守护永远 attach 不上，且没有任何报错。
function Get-PlayerProcessNames {
    return @('PotPlayer64', 'PotPlayer', 'PotPlayerMini64', 'PotPlayerMini')
}

# Library-only mode for tests: functions are defined, no process/tray/hotkey work.
if ($TestLib) { return }

function Toggle-Enabled {
    $script:GlobalEnabled = -not $script:GlobalEnabled
    $v = '0'
    if ($script:GlobalEnabled) { $v = '1' }
    Save-IniValue $script:IniPath 'global' 'enabled' $v
    if ($script:GlobalEnabled) { $txt = '已启用（换集/片尾时自动跳）' } else { $txt = '已暂停（不自动跳，热键记录仍可用）' }
    $script:Icon.Text = ('PotPlayer 跳过守护 · {0}' -f $txt)
    Show-Balloon 'PotPlayer 跳过守护' $txt
    Write-Log ('toggle: enabled=' + $v)
}

# ---------- 单实例 ----------
# stable name across processes: string.GetHashCode() is randomized per process
# on .NET 4.5+, which would silently defeat the single-instance guard
$md5 = [System.Security.Cryptography.MD5]::Create()
$hashHex = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($IniPath.ToLower()))).Replace('-', '')
$script:MutexName = 'pot-skip-daemon-' + $hashHex.Substring(0, 12)
$script:Mutex = New-Object System.Threading.Mutex($false, $script:MutexName)
if (-not $script:Mutex.WaitOne(0, $false)) {
    Write-Output ('already running for this ini: ' + $IniPath)
    exit 1
}

# ---------- UI：托盘 + 热键 ----------
$script:Icon = New-Object System.Windows.Forms.NotifyIcon
$script:Icon.Icon = [System.Drawing.SystemIcons]::Shield
$script:Icon.Text = 'PotPlayer 跳过守护'
$script:Icon.Visible = $true

$form = New-Object SkipForm
[void]$form.Handle

# resolve hotkeys once at startup ([hotkeys] section overrides the defaults;
# edits to hotkeys require a daemon restart)
$script:Hotkeys = Get-HotkeySpecs (Read-IniFile $script:IniPath)
$script:HotkeyByAction = @{}
foreach ($hk in $script:Hotkeys) { $script:HotkeyByAction[$hk.action] = $hk }
$toggleSpec = $script:HotkeyByAction['toggle'].spec

$menu = New-Object System.Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add(('暂停/恢复自动跳过 ({0})' -f $toggleSpec), $null, { param($s, $e) Toggle-Enabled })
$menu.Items.Add('-') | Out-Null
[void]$menu.Items.Add('退出', $null, { param($s, $e) [System.Windows.Forms.Application]::Exit() })
$script:Icon.ContextMenuStrip = $menu

$script:HkFailed = @()
foreach ($hk in $script:Hotkeys) {
    if (-not [SkipForm]::RegisterHotKey($form.Handle, $hk.id, $hk.mods, $hk.vk)) {
        $script:HkFailed += ('{0} ({1})' -f $hk.spec, $hk.action)
        Write-Log ('hotkey-register-failed: {0} ({1}) - key may be taken by another app, change [hotkeys] in skip.ini' -f $hk.spec, $hk.action)
    }
}

if ($WriteHwndFile) {
    $hf = Join-Path (Split-Path -Parent $script:IniPath) 'hwnd.txt'
    [IO.File]::WriteAllText($hf, ('hwnd=0x{0:X}' -f $form.Handle.ToInt64()))
}

# 写入一次校准值并回报。写不进去（只读 ini、被占用）必须说出来，不能假装成功；
# 写进去的节名如果根本匹配不到当前文件，也要提醒。
function Save-Capture([string]$sec, [string]$key, [string]$label, [double]$val) {
    try {
        Save-IniValue $script:IniPath $sec $key ('{0:0.0}' -f $val)
        Get-Rules
    } catch {
        Write-Log ('capture-write-failed: ' + $_.Exception.Message)
        Show-Balloon '写入失败' ('skip.ini 写不进去：' + $_.Exception.Message)
        return $false
    }
    $note = ''
    $chk = Match-Rules $script:LastPath
    if (-not $chk -or $chk.section -ine $sec) { $note = '（注意：这个节名匹配不到当前文件，检查 [paths] root）' }
    Show-Balloon '已记录' ('[{0}] {1} = {2}{3}' -f $sec, $label, (Format-Sec $val), $note)
    Write-Log ('capture: [{0}] {1} = {2}s  <- {3}' -f $sec, $key, $val, [IO.Path]::GetFileName($script:LastPath))
    return $true
}

$form.add_Hotkey({
    param($id)
    try {
        $hk = $script:Hotkeys | Where-Object { $_.id -eq [int]$id } | Select-Object -First 1
        if (-not $hk) { return }
        if ($hk.action -eq 'toggle') { Toggle-Enabled; return }
        $path = $script:LastPath
        $cur = $script:LastCurMs
        if (-not $path -or $cur -lt 0) {
            Show-Balloon 'PotPlayer 跳过守护' '未检测到正在播放的文件'
            return
        }
        $sec = Match-SeriesSection $path
        if (-not $sec) { $sec = Get-SeriesName $path }
        $key = $hk.action
        if ($key -eq 'ed_tail') {
            # 片尾从"离结尾还有多久"记起：片长/彩蛋/预告长度变了也不会错位
            $total = [PotApi]::Query($script:Pot, 0x5002)
            if ($total -le $cur) {
                Show-Balloon 'PotPlayer 跳过守护' '拿不到片长，稍后再按一次'
                return
            }
            $val = [math]::Round(($total - $cur) / 100.0) / 10.0
            [void](Save-Capture $sec 'ed_from_end' '片尾(从结尾算)' $val)
            return
        }
        $val = [math]::Round($cur / 100.0) / 10.0
        [void](Save-Capture $sec $key $key $val)
    } catch { Write-Log ('hotkey-error: ' + $_.Exception.Message) }
})

# ---------- 轮询 ----------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 400

$timer.add_Tick({
    if ($Heartbeat) { Write-Log 'tick-enter' }
    if ($script:tickBusy) { return }
    $script:tickBusy = $true
    try {
        if ($Heartbeat) { Write-Log ('hb0: Pot={0} ini={1} busy={2}' -f $script:Pot, $script:IniPath, $script:tickBusy) }
        # 找 PotPlayer
        if ($script:Pot -eq [IntPtr]::Zero) {
            $h = [IntPtr]::Zero
            foreach ($proc in (Get-Process -Name (Get-PlayerProcessNames) -ErrorAction SilentlyContinue)) {
                $c = $proc.MainWindowHandle
                if ($c -eq 0) { $c = [PotApi]::FindWindowForPid($proc.Id) }   # 隐藏到托盘时 MainWindowHandle 是 0
                if ($c -ne 0) { $h = $c; break }
            }
            if ($Heartbeat) { Write-Log ('hb-find: ' + $(if ($h -ne [IntPtr]::Zero) { 'hwnd=' + $h } else { 'NULL' })) }
            if ($h -ne [IntPtr]::Zero) {
                $script:Pot = $h
                $script:PotMiss = 0
                if ($timer.Interval -ne 400) { $timer.Interval = 400 }
            } else {
                # 播放器没开时别 2.5 次/秒做进程快照，退到 2s 一探
                if ($timer.Interval -ne 2000) { $timer.Interval = 2000 }
                return
            }
        }

        # ini 外部修改 → 重载
        $iniWT = $null
        if (Test-Path -LiteralPath $script:IniPath) { $iniWT = (Get-Item -LiteralPath $script:IniPath).LastWriteTimeUtc }
        if ($iniWT -ne $script:LastIniWrite) {
            $script:LastIniWrite = $iniWT
            $wasEnabled = $script:GlobalEnabled
            # 改坏一个值（比如 op_end = 2:1x）不该让守护静默停摆：保留上一份规则
            try { Get-Rules } catch { Write-Log ('ini-reload-failed: ' + $_.Exception.Message) }
            if ($wasEnabled -ne $script:GlobalEnabled) {
                $txt = '已暂停'
                if ($script:GlobalEnabled) { $txt = '已启用' }
                $script:Icon.Text = ('PotPlayer 跳过守护 · {0}' -f $txt)
            }
        }

        # 查询进度
        $total = [PotApi]::Query($script:Pot, 0x5002)
        if ($Heartbeat) { Write-Log ('hb: pot=0x{0:X} total={1}' -f $script:Pot.ToInt64(), $total) }
        if ($total -lt 0) {
            if ($total -eq -3) {
                # PotPlayer 以管理员身份运行：UIPI 让普通权限的守护永远读不到进度，说清楚一次
                if (-not $script:UipiWarned) {
                    $script:UipiWarned = $true
                    Write-Log 'pot-elevated: PotPlayer runs as administrator, the daemon cannot read it (run both at the same level)'
                    Show-Balloon 'PotPlayer 跳过守护' 'PotPlayer 以管理员身份运行，守护读不到播放进度。请以同样的权限启动守护，或让 PotPlayer 用普通权限运行。'
                }
                return
            }
            # 300ms 超时也会发生在播放器"忙"的时候（解码卡顿），连续 3 次才认定窗口失效
            $script:PotMiss++
            if ($script:PotMiss -ge 3) {
                $script:Pot = [IntPtr]::Zero
                $script:PotMiss = 0
                if ($script:St) { if ($script:St.fp) { Stop-FpSearch $script:St.fp }; $script:St = $null }
                if ($timer.Interval -ne 2000) { $timer.Interval = 2000 }
            }
            return
        }
        $script:PotMiss = 0
        if ($total -le 0) {
            # 媒体卸载（关掉文件/换集空档）：丢掉上一集的状态，否则重开同一集会带着 edDone/opStartDone 不动手
            if ($script:St) { if ($script:St.fp) { Stop-FpSearch $script:St.fp }; $script:St = $null }
            return
        }
        $cur = [PotApi]::Query($script:Pot, 0x5004)
        if ($cur -lt 0) { return }
        $script:LastCurMs = $cur

        # 当前文件路径：POT_GET_PLAYFILE_NAME 的回复走 WM_COPYDATA，由消息泵送达。
        # 这里只读上一 tick 请求到的结果、再发下一次请求，绝不在 tick 里阻塞等回复。
        $fname = $form.FileNameReply
        if (-not $fname) {
            # 还没回复：沿用上一 tick 的路径，但片长变了说明换集了，宁可等一 tick 也不用旧路径
            if ($script:LastTotal -le 0 -or $total -eq $script:LastTotal) { $fname = $script:LastPath }
        }
        $script:LastTotal = $total
        $form.RequestFileName($script:Pot)
        if ($fname) { $script:LastPath = $fname }
        if ($Heartbeat) { Write-Log ('hb2: cur={0} fname={1}' -f $cur, $fname) }
        if (-not $fname) { return }

        if (-not $script:St -or $script:St.path -cne $fname) {
            if ($script:St -and $script:St.fp) { Stop-FpSearch $script:St.fp }
            $script:St = @{ path = $fname; opPending = $true; lastOpTry = [datetime]::MinValue; openedAt = [datetime]::Now; edDone = $false; opStartDone = $false; prevCur = -1L; opDet = $null; opDetTried = $false; fp = $null; fpReported = $false; epGateLogged = $false; skipPending = $false; skipKind = ''; skipTarget = 0L; skipTries = 0; lastSeekTry = [datetime]::MinValue; armEdge = 0L; armAt = 0L }
            Write-Log ('now-playing: ' + $fname)
        }

        if (-not $script:GlobalEnabled) { $script:St.prevCur = $cur; return }

        $rule = Match-Rules $fname
        if (-not $rule) { $script:St.prevCur = $cur; return }

        $ep = Get-EpisodeNo $fname
        if ($rule.apply_from -gt 1 -and ($ep -eq 0 -or $ep -lt $rule.apply_from)) {
            if ($ep -eq 0 -and -not $script:St.epGateLogged) {
                $script:St.epGateLogged = $true
                Write-Log ('apply_from gate: no episode number in "{0}" -> auto-skip off unless apply_from=1' -f [IO.Path]::GetFileName($fname))
            }
            $script:St.prevCur = $cur; return
        }

        # 上一 tick 的跳转被播放器拒了（1500ms 超时 / 窗口忙）：节流重试，成功再 latch
        if ($script:St.skipPending -and ([datetime]::Now - $script:St.lastSeekTry).TotalMilliseconds -gt 800) {
            $cur = Resume-Skip
        }

        # --- 片头 C：指纹定位（op_fp 存在时，自动适应冷开场长度；ffmpeg 异步解码，不阻塞轮询） ---
        if ($rule.op_fp -and -not $script:St.opDetTried) {
            $script:St.opDetTried = $true
            $script:St.fp = Start-FpSearch $fname $rule
            if ($null -eq $script:St.fp) {
                Write-Log ('op-detect: no match, fall back to fixed times ({0})' -f [IO.Path]::GetFileName($fname))
            }
        }
        if ($script:St.fp -and -not $script:St.fp.done) {
            Complete-FpSearch $script:St.fp | Out-Null
        }
        if ($script:St.fp -and $script:St.fp.done -and -not $script:St.fpReported) {
            $script:St.fpReported = $true
            if ($script:St.fp.result) {
                $script:St.opDet = $script:St.fp.result
                Write-Log ('op-detect: start={0} len={1} cov={2:P0} ({3})' -f (Format-Sec $script:St.opDet.start), (Format-Sec $script:St.opDet.len), $script:St.opDet.coverage, [IO.Path]::GetFileName($fname))
            } else {
                Write-Log ('op-detect: no match, fall back to fixed times ({0})' -f [IO.Path]::GetFileName($fname))
                # 解码期间可能已经自然越过 op_start，模式 B 不会再看到那次越界；
                # 人已经在 OP 里就直接补跳，兑现"指纹没找到就退回固定时间"的承诺
                $osMs = [long]($rule.op_start * 1000)
                $oeMs = [long]($rule.op_end * 1000)
                if ($rule.op_start -gt 0 -and $rule.op_end -gt $rule.op_start -and -not $script:St.opStartDone -and
                    $cur -ge $osMs -and $cur -lt ($oeMs - 800)) {
                    $cur = Start-Skip $oeMs 'op' 'skip-op-late'
                }
            }
        }
        # 指纹还在解的时候先别用固定时间兜底，否则会抢在检测结果前面跳错
        $fpPending = ($script:St.fp -and -not $script:St.fp.done)
        if ($script:St.opDet -and -not $script:St.opStartDone) {
            $oss = [long]($script:St.opDet.start * 1000)
            $oee = [long](($script:St.opDet.start + $script:St.opDet.len) * 1000)
            if ($cur -lt ($oss - 500)) {
                # 还没到 OP：继续放（冷开场照常播）
            } elseif ($cur -lt ($oee - 800)) {
                $cur = Start-Skip $oee 'op' 'skip-op-fp'
            } else {
                Write-Log ('op-detect late: window {0}-{1}, now {2} -> skip forfeited ({3})' -f (Format-Sec ($oss / 1000)), (Format-Sec ($oee / 1000)), (Format-Sec ($cur / 1000)), [IO.Path]::GetFileName($fname))
                $script:St.opStartDone = $true
            }
        }

        # --- 片头 A：无 op_start 时，换集后若还没播到 op_end，跳过去（含冷开+OP） ---
        if (-not $script:St.opDet -and -not $fpPending -and $rule.op_start -le 0 -and $rule.op_end -gt 0 -and $script:St.opPending) {
            $opMs = [long]($rule.op_end * 1000)
            $now = [datetime]::Now
            if ($cur -gt ($opMs + 2000)) {
                $script:St.opPending = $false   # 续播位置已在片头之后，不跳
            } elseif ($cur -ge ($opMs - 1200)) {
                $script:St.opPending = $false   # 已就位
            } elseif (($now - $script:St.lastOpTry).TotalMilliseconds -gt 1200) {
                $script:St.lastOpTry = $now
                if ([PotApi]::Seek($script:Pot, $opMs)) {
                    Write-Log ('skip-op: -> {0} ({1})' -f (Format-Sec $rule.op_end), [IO.Path]::GetFileName($fname))
                }
            }
            if (($now - $script:St.openedAt).TotalSeconds -gt 20) { $script:St.opPending = $false }
            $cur = [PotApi]::Query($script:Pot, 0x5004)
            if ($cur -lt 0) { $cur = $opMs }
        }

        # --- 片头 B：有 op_start 时，冷开正常播，自然播放越过 op_start 才跳到 op_end（只跳 OP，保留冷开） ---
        if (-not $script:St.opDet -and -not $fpPending -and $rule.op_start -gt 0 -and $rule.op_end -gt $rule.op_start -and -not $script:St.opStartDone) {
            $oss = [long]($rule.op_start * 1000)
            if (Test-CrossingReady $script:St.prevCur $cur $oss) {
                $target = [long]($rule.op_end * 1000)
                if ($cur -lt ($target - 800)) {
                    $cur = Start-Skip $target 'op' 'skip-op'
                } else {
                    $script:St.opStartDone = $true   # 已经到位，不用跳
                }
            }
        }

        # --- 片尾：自然播放越过 ed_start 才触发（手动拖动/续播不误触） ---
        if ($rule.ed_start -gt 0 -and -not $script:St.edDone) {
            $eds = [long]($rule.ed_start * 1000)
            if (Test-CrossingReady $script:St.prevCur $cur $eds) {
                if ($rule.ed_end -gt $rule.ed_start) {
                    $target = [long][math]::Min($rule.ed_end * 1000, $total - 600)
                } else {
                    $target = [long]($total - 1000)
                }
                if ($cur -lt ($target - 500)) {
                    $cur = Start-Skip $target 'ed' 'skip-ed'
                } else {
                    $script:St.edDone = $true   # 已经到位，不用跳
                }
            }
        }

        # --- 片尾 B：ed_from_end —— 剩余时间到 N 秒就跳走，适应"结尾有时多一段"，与片长/彩蛋无关 ---
        if ($rule.ed_from_end -gt 0 -and -not $script:St.edDone) {
            $remain = $total - $cur
            # 同样只认自然播放越进片尾：暂停在结尾附近、手动拖进片尾、续播落在片尾都不触发
            $edge = [long]($total - $rule.ed_from_end * 1000)
            if ($remain -gt 1200 -and (Test-CrossingReady $script:St.prevCur $cur $edge)) {
                if ($rule.ed_end -gt 0) {
                    $target = [long][math]::Min($rule.ed_end * 1000, $total - 600)
                } else {
                    $target = [long]($total - 700)
                }
                $cur = Start-Skip $target 'ed' ('skip-ed-tail (remain {0})' -f (Format-Sec ($remain / 1000)))
            }
        }

        $script:St.prevCur = $cur
        $script:LastCurMs = $cur   # 自动跳之后校准热键不该拿到跳之前的位置
    } catch {
        Write-Log ('tick-error: ' + $_.Exception.Message)
    } finally {
        $script:tickBusy = $false
    }
})

$timer.Start()
Write-Log ('daemon-start: ini=' + $script:IniPath)
if ($script:GlobalEnabled) { $tip = '已启用' } else { $tip = '已暂停' }
$script:Icon.Text = ('PotPlayer 跳过守护 · {0}' -f $tip)
Show-Balloon 'PotPlayer 跳过守护' ('已启动（{0}）。校准热键：{1} 片头 / {2} 片尾。' -f $tip, $script:HotkeyByAction['op_end'].spec, $script:HotkeyByAction['ed_start'].spec)
# 热键注册失败只写日志等于没提示（被别的程序占用时用户完全无感）
if ($script:HkFailed.Count -gt 0) {
    Show-Balloon 'PotPlayer 跳过守护' ('热键被占用，注册失败：{0}。改 skip.ini 的 [hotkeys] 后重启。' -f ($script:HkFailed -join '、'))
}

# 无主窗体消息泵（message-only 窗体不能作 Run(form) 的主窗体，会立即返回）
Write-Log 'pre-run'
$script:Ctx = New-Object System.Windows.Forms.ApplicationContext
[System.Windows.Forms.Application]::Run($script:Ctx)

# ---------- 清理 ----------
foreach ($hk in $script:Hotkeys) { [void][SkipForm]::UnregisterHotKey($form.Handle, $hk.id) }
if ($script:St -and $script:St.fp) { Stop-FpSearch $script:St.fp }
$script:Icon.Visible = $false
$script:Icon.Dispose()
$script:Mutex.ReleaseMutex()
$script:Mutex.Dispose()
Write-Log 'daemon-stop'
