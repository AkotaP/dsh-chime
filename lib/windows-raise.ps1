$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$attempts = 0
$protocolRequested = $false
$restoreCycle = $false
$restoreOutcome = 'none'
$initialState = 'unknown'
$helperVersion = 4
$logPath = Join-Path $env:TEMP 'dsh-chime-raise.log'
$foreground = ''
$timer = [Diagnostics.Stopwatch]::StartNew()
function Get-ForegroundInfo {
  try {
    $handle = [DshChimeRaise]::GetForegroundWindow()
    if ($handle -eq [IntPtr]::Zero) { return 'none' }
    $owner = [uint32]0
    [void][DshChimeRaise]::GetWindowThreadProcessId($handle, [ref]$owner)
    try { return [Diagnostics.Process]::GetProcessById([int]$owner).ProcessName } catch { return ('pid-' + $owner) }
  } catch { return '?' }
}
function Finish-Raise([bool]$activated, [string]$reason) {
  # stdout 只放结构化结果（宿主会截断并解析）；日志额外带前台归属，便于事后定位。
  $result = [ordered]@{ activated = $activated; reason = $reason; attempts = $attempts; initialState = $initialState; protocolRequested = $protocolRequested; restoreCycle = $restoreCycle; elapsedMs = $timer.ElapsedMilliseconds }
  $json = $result | ConvertTo-Json -Compress
  try {
    $logged = [ordered]@{}
    foreach ($key in $result.Keys) { $logged[$key] = $result[$key] }
    $logged.helper = $helperVersion
    if ($restoreOutcome -ne 'none') { $logged.restoreOutcome = $restoreOutcome }
    if (-not $activated) { $logged.foreground = Get-ForegroundInfo }
    Add-Content -Path $logPath -Value ((Get-Date -Format o) + ' ' + ($logged | ConvertTo-Json -Compress)) -Encoding UTF8
    # 诊断日志只保留最近 100 条：临时目录里的文件不该无限长大。
    $lines = @(Get-Content -Path $logPath -Encoding UTF8)
    if ($lines.Count -gt 100) { Set-Content -Path $logPath -Value $lines[($lines.Count - 100)..($lines.Count - 1)] -Encoding UTF8 }
  } catch {}
  Write-Output $json
}
try {
Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class DshChimeRaise {
  public delegate bool EnumProc(IntPtr h, IntPtr p);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [StructLayout(LayoutKind.Sequential)] public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
  [DllImport("user32.dll")] public static extern bool GetLastInputInfo(ref LASTINPUTINFO info);
  [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] public static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, StringBuilder path, ref int length);
  [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);
  public static string ExecutablePath(uint pid) {
    IntPtr process = OpenProcess(0x1000, false, pid);
    if (process == IntPtr.Zero) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    try {
      var path = new StringBuilder(32768); int length = path.Capacity;
      if (!QueryFullProcessImageNameW(process, 0, path, ref length)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
      return path.ToString();
    } finally { CloseHandle(process); }
  }
  public static uint LastInput() {
    LASTINPUTINFO info = new LASTINPUTINFO(); info.cbSize = (uint)Marshal.SizeOf(info);
    return GetLastInputInfo(ref info) ? info.dwTime : 0;
  }
  public static bool Owned(IntPtr h, uint expectedPid) {
    uint pid; GetWindowThreadProcessId(h, out pid);
    return IsWindow(h) && pid == expectedPid;
  }
  public static IntPtr[] Find(uint expectedPid) {
    var windows = new List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr unused) {
      if (!Owned(h, expectedPid) || GetWindow(h, 4) != IntPtr.Zero) return true;
      var cls = new StringBuilder(256); GetClassNameW(h, cls, cls.Capacity);
      var title = new StringBuilder(512); GetWindowTextW(h, title, title.Capacity);
      if (cls.ToString() == "Chrome_WidgetWin_1" && title.Length > 0 && !title.ToString().StartsWith("DevTools")) windows.Add(h);
      return true;
    }, IntPtr.Zero);
    return windows.ToArray();
  }
}
'@
$owner = [Diagnostics.Process]::GetProcessById($desktopPid)
# A standalone web host's parent is not necessarily Desktop: never launch an arbitrary parent.
if ($owner.ProcessName -ne 'DeepSeek Harness') { Finish-Raise $false 'not-found'; return }
$windows = @([DshChimeRaise]::Find([uint32]$desktopPid))
if ($windows.Count -eq 0) { Finish-Raise $false 'not-found'; return }
if ($windows.Count -ne 1) { Finish-Raise $false 'ambiguous'; return }
$target = $windows[0]
$ownerPid = [uint32]$desktopPid
$initialState = if (-not [DshChimeRaise]::IsWindowVisible($target)) { 'hidden' } elseif ([DshChimeRaise]::IsIconic($target)) { 'minimized' } else { 'normal' }
if ($initialState -eq 'normal' -and [DshChimeRaise]::GetForegroundWindow() -eq $target) { Finish-Raise $true 'already-foreground'; return }
$lastInput = [DshChimeRaise]::LastInput()
$originalForeground = [DshChimeRaise]::GetForegroundWindow()
function Test-Activated {
  return ([DshChimeRaise]::GetForegroundWindow() -eq $target -and [DshChimeRaise]::IsWindowVisible($target) -and -not [DshChimeRaise]::IsIconic($target))
}
function Test-Interrupted {
  if ($lastInput -eq 0) { return $false }
  if ([DshChimeRaise]::LastInput() -eq $lastInput) { return $false }
  $now = [DshChimeRaise]::GetForegroundWindow()
  return ($now -ne $originalForeground -and $now -ne $target)
}
# 普通前台 API：在允许前台切换的机器上一步到位，失败只说明前台锁在拦我们。
function Invoke-ForegroundApi {
  $script:attempts++
  [void][DshChimeRaise]::SetForegroundWindow($target)
  for ($i = 0; $i -lt 4; $i++) {
    if (Test-Activated) { return $true }
    Start-Sleep -Milliseconds 50
  }
  return $false
}
# 有别的应用持有前台锁时，只有「真最小化再恢复」能让窗口重新拿到前台：
# 恢复是一条系统命令，由窗口自己执行，不受 SetForegroundWindow 的调用者限制。
function Invoke-RestoreCycle {
  $script:restoreCycle = $true
  [void][DshChimeRaise]::PostMessage($target, 0x0112, [IntPtr]0xF020, [IntPtr]::Zero)
  $minimized = $false
  $until = $timer.ElapsedMilliseconds + 1200
  while ($timer.ElapsedMilliseconds -lt $until) {
    if ([DshChimeRaise]::IsIconic($target)) { $minimized = $true; break }
    Start-Sleep -Milliseconds 30
  }
  $script:restoreOutcome = if ($minimized) { 'minimized' } else { 'minimize-timeout' }
  try {
    [void][DshChimeRaise]::PostMessage($target, 0x0112, [IntPtr]0xF120, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 60
    # 恢复已经把它带到前台时这次调用是空操作；恢复慢一拍时它就是最后一击。
    $script:attempts++
    [void][DshChimeRaise]::SetForegroundWindow($target)
    $until = $timer.ElapsedMilliseconds + 1500
    while ($timer.ElapsedMilliseconds -lt $until) {
      if (Test-Activated) { return $true }
      if (Test-Interrupted) { return $false }
      Start-Sleep -Milliseconds 50
    }
    return $false
  } finally {
    # 绝不把窗口丢在最小化：无论上面怎么退出，都再请求一次恢复。
    if ([DshChimeRaise]::IsIconic($target)) { [void][DshChimeRaise]::PostMessage($target, 0x0112, [IntPtr]0xF120, [IntPtr]::Zero) }
  }
}
# 1) 可见窗口先试普通前台 API（最小化窗口先 SC_RESTORE）。
if ($initialState -ne 'hidden') {
  if ($initialState -eq 'minimized') {
    [void][DshChimeRaise]::PostMessage($target, 0x0112, [IntPtr]0xF120, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 60
  }
  if (Invoke-ForegroundApi) { Finish-Raise $true 'activated'; return }
}
if (Test-Interrupted) { Finish-Raise $false 'interrupted'; return }
# 2) 正常可见却被前台锁挡住：最小化-恢复是唯一有效手段，不再排在协议请求后面空等。
if ($initialState -eq 'normal' -and [DshChimeRaise]::Owned($target, $ownerPid) -and [DshChimeRaise]::IsWindowVisible($target)) {
  if (Invoke-RestoreCycle) { Finish-Raise $true 'activated'; return }
  if (Test-Interrupted) { Finish-Raise $false 'interrupted'; return }
}
# 3) 兜底：走 Desktop 的单实例处理器恢复/显示/聚焦（隐藏窗口必须走这条）。
# The Host runs as Node inside Electron. Inheriting these variables turns a second Desktop launch
# into a Node CLI (and dsh://open becomes a nonexistent script), not a single-instance request.
$start = New-Object Diagnostics.ProcessStartInfo
$start.FileName = [DshChimeRaise]::ExecutablePath($ownerPid)
$start.Arguments = 'dsh://open'
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
foreach ($key in @('ELECTRON_RUN_AS_NODE', 'NODE_OPTIONS', 'NODE_CHANNEL_FD', 'NODE_CHANNEL_SERIALIZATION_MODE')) { $start.EnvironmentVariables.Remove($key) }
try {
  $launched = [Diagnostics.Process]::Start($start)
  $protocolRequested = $true
  $launched.Dispose()
} catch {
  [Console]::Error.WriteLine($_.Exception.Message)
  Finish-Raise $false 'protocol-error'; return
}
# 隐藏窗口要靠 Desktop 先 show 出来，给它更长的等待和更靠后的重试点；可见窗口按原节奏。
$waitMs = 1600
$retryAt = @(2, 5, 8)
if ($initialState -eq 'hidden') { $waitMs = 2500; $retryAt = @(4, 8, 12) }
$deadline = $timer.ElapsedMilliseconds + $waitMs
for ($i = 0; $i -lt 32 -and $timer.ElapsedMilliseconds -lt $deadline; $i++) {
  if (-not [DshChimeRaise]::Owned($target, $ownerPid)) { Finish-Raise $false 'not-found'; return }
  if (Test-Activated) { Finish-Raise $true 'activated'; return }
  # Do not steal focus later if a new input event has superseded this notification click.
  if (Test-Interrupted) { Finish-Raise $false 'interrupted'; return }
  # Bounded retries only after Electron has made the window visible; no Alt injection/input attachment.
  if ($i -in $retryAt -and [DshChimeRaise]::IsWindowVisible($target) -and -not [DshChimeRaise]::IsIconic($target)) {
    $script:attempts++
    [void][DshChimeRaise]::SetForegroundWindow($target)
  }
  Start-Sleep -Milliseconds 80
}
# 隐藏窗口显示出来之后只靠上面的普通前台 API 重试：最小化-恢复会把已经打开并置顶的
# 窗口压到最底层、看起来像失焦，所以这一档绝不做最小化。
$reason = if (-not [DshChimeRaise]::IsWindowVisible($target)) { 'hidden' } elseif ([DshChimeRaise]::IsIconic($target)) { 'restore-pending' } else { 'foreground-denied' }
Finish-Raise $false $reason
} catch {
  Finish-Raise $false 'helper-error'
  [Console]::Error.WriteLine($_.Exception.Message)
}
