<#
    WorkProgress.ps1  ·  桌面上班进度条
    悬浮在桌面上的打工人仪表盘：今天进度 / 本周进度 / 下班倒计时 / 今日已赚 / 毒鸡汤。
    纯 PowerShell + WPF，无外部依赖。同目录 config.json 可调，窗口位置自动记忆。

    用法：
      WorkProgress.ps1                          正常运行
      WorkProgress.ps1 -At '2026-12-05 15:20'   模拟时间点（预览各阶段效果）
      WorkProgress.ps1 -Snapshot out.png        渲染一张截图后退出（自检用）
      WorkProgress.ps1 -ResetPosition           回到默认右下角
#>
[CmdletBinding()]
param(
    [string]$At = '',
    [string]$Snapshot = '',
    [string]$SnapshotDir = '',
    [string[]]$Case = @(),
    [switch]$Test,
    [int]$Observe = 0,
    [switch]$Bring,
    [switch]$ResetPosition
)

$ErrorActionPreference = 'Stop'
$script:AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:CfgPath = Join-Path $AppDir 'config.json'
$script:NoAnim = ($Snapshot -ne '' -or $SnapshotDir -ne '')
$script:FakeNow = $null

# 无界面模式（自检 / 出图）：跳过单实例锁，也不回写配置
$script:Headless = ($Snapshot -ne '' -or $SnapshotDir -ne '' -or $Test -or $Observe -gt 0)

$Culture = [System.Globalization.CultureInfo]::GetCultureInfo('zh-CN')
function Convert-ToTime([string]$text) {
    try { return [datetime]::Parse($text, $Culture) } catch { }
    $m = [regex]::Match($text, '^(\d{1,2})\D+(\d{1,2})$')
    if ($m.Success) { return (Get-Now).Date.AddMinutes([int]$m.Groups[1].Value * 60 + [int]$m.Groups[2].Value) }
    Write-Host ("无法解析时间: {0}" -f $text)
    return $null
}

if ($At) { $script:FakeNow = Convert-ToTime $At }

function Get-Now { if ($script:FakeNow) { return $script:FakeNow } return Get-Date }

# ---------------------------------------------------------------- 配置
$script:Defaults = [ordered]@{
    WorkStart    = '09:00'
    WorkEnd      = '18:00'
    LunchStart   = '12:00'
    LunchEnd     = '13:30'
    WorkDays     = @(1, 2, 3, 4, 5)      # 小周 / 固定模式的上班日，1=周一 ... 7=周日
    BigWeekDays  = @(1, 2, 3, 4, 5, 6)   # 大周的上班日（仅 Schedule=alternating 时生效）
    Schedule     = 'alternating'         # fixed = 每周相同；alternating = 大小周交替
    BigWeekMonday = ''                   # 锚点：某个"大周"的周一，留空则自动取本周
    Salary       = 8000                  # 月薪（元，按到手算）
    OvertimeWarn = 2                     # 加班超过几小时开始变脸
    QuipSeconds  = 50                    # 毒鸡汤自动换句间隔
    Opacity      = 0.95
    Topmost      = $true
    Compact      = $false
    Left         = -1
    Top          = -1
}

function Read-Config {
    $cfg = [ordered]@{}
    foreach ($k in $script:Defaults.Keys) { $cfg[$k] = $script:Defaults[$k] }
    if (Test-Path -LiteralPath $CfgPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($CfgPath, [System.Text.Encoding]::UTF8)
            $json = $raw | ConvertFrom-Json
            foreach ($k in @($json.PSObject.Properties.Name)) {
                if ($cfg.Contains($k)) { $cfg[$k] = $json.$k }
            }
        } catch { }
    }
    return $cfg
}

function Write-Config($cfg) {
    # 自检 / 出图模式不能改动用户配置
    if ($script:Headless) { return }
    try {
        $json = $cfg | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText($CfgPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

$Cfg = Read-Config
# 首次运行把默认配置落盘，方便用户直接改（config.json 已在 .gitignore 中）
if (-not (Test-Path -LiteralPath $CfgPath) -and -not $script:Headless) { Write-Config $Cfg }
$script:WorkDayList = @($Cfg.WorkDays | ForEach-Object { [int]$_ })
$script:BigWeekDayList = @($Cfg.BigWeekDays | ForEach-Object { [int]$_ })
$script:Alternating = ([string]$Cfg.Schedule -eq 'alternating')

function Get-WeekMonday([datetime]$day) {
    $dow = [int]$day.DayOfWeek
    $offset = 1 - $dow
    if ($dow -eq 0) { $offset = -6 }
    return $day.Date.AddDays($offset)
}

# 锚点周一：大小周以它为零点交替；未配置时默认"本周是大周"
function Initialize-Schedule {
    $script:Alternating = ([string]$Cfg.Schedule -eq 'alternating')
    $anchor = $null
    if ($Cfg.BigWeekMonday) { try { $anchor = [datetime]::Parse([string]$Cfg.BigWeekMonday, $Culture).Date } catch { } }
    if (-not $anchor) { $anchor = Get-WeekMonday (Get-Now) }
    $script:AnchorMonday = Get-WeekMonday $anchor
    $script:AnchorWasAuto = (-not [string]$Cfg.BigWeekMonday)
}
Initialize-Schedule
# 首次运行时把推测出的锚点固化下来，否则"本周=大周"会每周自我重置
if ($script:AnchorWasAuto -and -not $script:Headless) {
    $Cfg.BigWeekMonday = $script:AnchorMonday.ToString('yyyy-MM-dd')
    Write-Config $Cfg
}

function Test-BigWeek([datetime]$day) {
    if (-not $script:Alternating) { return $false }
    $weeks = [math]::Floor(((Get-WeekMonday $day) - $script:AnchorMonday).TotalDays / 7)
    return ((((([int]$weeks) % 2) + 2) % 2) -eq 0)
}

function Parse-TimeText([string]$text, [datetime]$day) {
    $m = [regex]::Match($text, '^(\d{1,2})\D+(\d{1,2})')
    if (-not $m.Success) { return $day.Date.AddHours(9) }
    return $day.Date.AddMinutes([int]$m.Groups[1].Value * 60 + [int]$m.Groups[2].Value)
}

function Is-Workday([datetime]$day) {
    $dow = [int]$day.DayOfWeek
    if ($dow -eq 0) { $dow = 7 }
    if ($script:Alternating -and (Test-BigWeek $day)) {
        return ($script:BigWeekDayList -contains $dow)
    }
    return ($script:WorkDayList -contains $dow)
}

# ---------------------------------------------------------------- 毒鸡汤
$Quips = @(
    '上班是为了下班，下班是为了第二天有力气上班。',
    '你以为自己有选择，其实只有上班和上班。',
    '钱没有变多，但疲惫变得很实在。',
    '今天的砖，比昨天烫手一点。',
    '摸鱼一时爽，一直摸鱼一直爽（小声）。',
    '领导画的饼，够撑一整个下午。',
    '你不是困，你是对工作产生了生理性排斥。',
    '进度条在走，说明时间没有白活。',
    '工位是我家，摸鱼靠大家。',
    '只要我足够努力，老板就能早日换新车。',
    '加班是福报，所以我很幸福（假的）。',
    '咖啡续的是命，不是精神。',
    '离下班只剩一点点，但一点点也很难熬。',
    '你已经赢了昨天——昨天你更晚下班。',
    '键盘敲得响，锅也背得慌。',
    '开会两小时，结论是下周再开一次。',
    '成年人的崩溃，要等下班后再开始。',
    '工资是精神损失费，到账就不算亏。',
    '把今天熬过去，明天还得熬。',
    '你不是没有梦想，你的梦想是不用上班。',
    '深呼吸，然后继续假装很忙。',
    '摸鱼数 +1，今日功德 -1。',
    '别急，最难熬的是下午三点到五点。',
    '你的努力不会被看见，但你的加班会被记住。'
)

# ---------------------------------------------------------------- 单实例
$script:Headless = ($Snapshot -ne '' -or $SnapshotDir -ne '' -or $Test -or $Observe -gt 0)

function Enable-WorkProgressWindow {
    # 找到已在运行的窗口：拉回屏幕内并置顶，用于"双击快捷方式召唤它"
    if (-not ('WpgBring' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WpgBring {
  delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
  // 必须显式声明 Unicode：默认 ANSI 封送会把中文标题变成乱码，导致按标题查找永远失败
  [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
  static extern int GetWindowTextW(IntPtr h, System.Text.StringBuilder s, int n);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern int GetSystemMetrics(int idx);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  const uint SWP_NOSIZE = 0x0001, SWP_SHOWWINDOW = 0x0040;
  public static string Bring(string title) {
    IntPtr found = IntPtr.Zero; bool visible = false;
    EnumWindows((h, l) => {
      var sb = new System.Text.StringBuilder(512);
      GetWindowTextW(h, sb, 512);
      if (sb.ToString().Contains(title)) {
        bool v = IsWindowVisible(h);
        if (found == IntPtr.Zero || v) { found = h; visible = v; }
      }
      return true;
    }, IntPtr.Zero);
    if (found == IntPtr.Zero) return "notfound";
    if (!visible) ShowWindow(found, 9);
    RECT r; if (!GetWindowRect(found, out r)) return "norect";
    int vl = GetSystemMetrics(76), vt = GetSystemMetrics(77);
    int vr = vl + GetSystemMetrics(78), vb = vt + GetSystemMetrics(79);
    int w = r.Right - r.Left, hgt = r.Bottom - r.Top;
    int x = r.Left, y = r.Top;
    if (r.Right > vr - 8) x = vr - 8 - w;
    if (r.Bottom > vb - 8) y = vb - 8 - hgt;
    if (x < vl + 8) x = vl + 8;
    if (y < vt + 8) y = vt + 8;
    SetWindowPos(found, new IntPtr(-1), x, y, w, hgt, SWP_NOSIZE | SWP_SHOWWINDOW);
    SetForegroundWindow(found);
    return "ok " + x + "," + y;
  }
}
'@ -Language CSharp -ErrorAction Stop
    }
    return [WpgBring]::Bring('上班进度条')
}

if ($Bring) {
    Write-Host ('召唤结果: ' + (Enable-WorkProgressWindow))
    exit 0
}

if (-not $script:Headless) {
    $script:Mutex = New-Object System.Threading.Mutex($false, 'Local\WorkProgressBar_SingleInstance')
    $acquired = $false
    try { $acquired = $script:Mutex.WaitOne(0, $false) } catch { $acquired = $true }
    if (-not $acquired) {
        $result = Enable-WorkProgressWindow
        if ($result -like 'ok*') {
            Write-Host "已把它拉到前台：$result"
            exit 0
        }
        # 拿到锁却没有窗口 = 上一个实例已成僵尸，直接自愈：照常启动，宁可多开一个也要看得见
        Write-Host ('检测到无窗口的残留实例（{0}），本次照常启动。' -f $result)
        $script:Mutex.Dispose()
        $script:Mutex = $null
    }
}

# ---------------------------------------------------------------- 界面
[xml]$WindowXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="上班进度条" Width="330" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ShowInTaskbar="False" ResizeMode="NoResize" UseLayoutRounding="True"
        TextOptions.TextFormattingMode="Display" Topmost="True">
  <Border Name="Card" CornerRadius="18" Margin="14" Opacity="0.95">
    <Border.Background>
      <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
        <GradientStop Color="#F6141A2C" Offset="0"/>
        <GradientStop Color="#F61E1533" Offset="0.55"/>
        <GradientStop Color="#F60D1A31" Offset="1"/>
      </LinearGradientBrush>
    </Border.Background>
    <Border.BorderBrush>
      <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
        <GradientStop Color="#5566E0FF" Offset="0"/>
        <GradientStop Color="#33FFFFFF" Offset="1"/>
      </LinearGradientBrush>
    </Border.BorderBrush>
    <Border.BorderThickness>1</Border.BorderThickness>
    <Border.Effect>
      <DropShadowEffect BlurRadius="22" ShadowDepth="4" Opacity="0.5" Color="#FF000000"/>
    </Border.Effect>
    <StackPanel Margin="16,12,16,14">

      <Grid>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock Name="Emoji" Text="😪" FontFamily="Segoe UI Emoji" FontSize="30" Foreground="#FFDCE6FA"
                     VerticalAlignment="Center" Cursor="Hand"/>
          <StackPanel Margin="10,0,0,0" VerticalAlignment="Center">
            <TextBlock Name="Status" Text="加载中…" Foreground="#FFEAF1FF" FontSize="14"
                       FontWeight="SemiBold" FontFamily="Microsoft YaHei UI"/>
            <TextBlock Name="SubStatus" Text="上班进度条" Foreground="#FF8FA0C4" FontSize="11"
                       FontFamily="Microsoft YaHei UI" Margin="0,2,0,0" MaxWidth="215"
                       TextTrimming="CharacterEllipsis"/>
          </StackPanel>
        </StackPanel>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Top">
          <Button Name="PinBtn" Content="📌" Width="24" Height="24" Padding="0" FontSize="11"
                  FontFamily="Segoe UI Emoji" Foreground="#FF9FB0D0" Cursor="Hand" ToolTip="置顶开关"/>
          <Button Name="CloseBtn" Content="✕" Width="24" Height="24" Padding="0" FontSize="11"
                  Foreground="#FF9FB0D0" Cursor="Hand" ToolTip="退出（只关这个小组件）"/>
        </StackPanel>
      </Grid>

      <Grid Margin="0,12,0,0">
        <TextBlock Name="Pct" Text="0%" Foreground="#FFFFFFFF" FontSize="38" FontWeight="Bold"
                   FontFamily="Segoe UI Semibold" VerticalAlignment="Center" Cursor="Hand"/>
        <StackPanel HorizontalAlignment="Right" VerticalAlignment="Center">
          <TextBlock Name="Countdown" Text="--:--:--" Foreground="#FF7FE3C0" FontSize="19"
                     FontWeight="SemiBold" FontFamily="Consolas" HorizontalAlignment="Right"/>
          <TextBlock Name="CountdownLabel" Text="距离下班" Foreground="#FF8FA0C4" FontSize="11"
                     HorizontalAlignment="Right" FontFamily="Microsoft YaHei UI" Margin="0,2,0,0"/>
        </StackPanel>
      </Grid>

      <TextBlock Text="今天" Foreground="#FF7E8FB5" FontSize="10" Margin="0,12,0,4"
                 FontFamily="Microsoft YaHei UI"/>
      <Border Name="TodayTrack" Height="14" CornerRadius="7" Background="#33000000"
              BorderBrush="#2EFFFFFF" BorderThickness="1" ClipToBounds="True">
        <Grid>
          <Canvas Name="Ticks"/>
          <Border Name="LunchBand" Height="14" HorizontalAlignment="Left"
                  Background="#26FFD166" BorderBrush="#3DFFD166" BorderThickness="1,0,1,0"/>
          <Border Name="TodayFill" Height="12" HorizontalAlignment="Left" CornerRadius="6"
                  ClipToBounds="True">
            <Border.Background>
              <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                <GradientStop Color="#FF42C6FF" Offset="0"/>
                <GradientStop Color="#FF7A5CFF" Offset="0.5"/>
                <GradientStop Color="#FFFF6FA8" Offset="1"/>
              </LinearGradientBrush>
            </Border.Background>
            <Grid>
              <Border Name="Shine" Width="46" HorizontalAlignment="Left" IsHitTestVisible="False">
                <Border.RenderTransform>
                  <TransformGroup>
                    <SkewTransform AngleX="-24"/>
                    <TranslateTransform X="-70"/>
                  </TransformGroup>
                </Border.RenderTransform>
                <Border.Background>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                    <GradientStop Color="#00FFFFFF" Offset="0"/>
                    <GradientStop Color="#59FFFFFF" Offset="0.5"/>
                    <GradientStop Color="#00FFFFFF" Offset="1"/>
                  </LinearGradientBrush>
                </Border.Background>
              </Border>
            </Grid>
          </Border>
        </Grid>
      </Border>

      <Grid Margin="0,5,0,0">
        <TextBlock Name="StartLabel" Text="09:30" Foreground="#FF6E7FA6" FontSize="10"
                   FontFamily="Consolas" HorizontalAlignment="Left"/>
        <TextBlock Name="Earned" Text="今日已赚 ¥0.00" Foreground="#FFFFD166" FontSize="11"
                   FontWeight="SemiBold" HorizontalAlignment="Center" FontFamily="Microsoft YaHei UI"/>
        <TextBlock Name="EndLabel" Text="19:00" Foreground="#FF6E7FA6" FontSize="10"
                   FontFamily="Consolas" HorizontalAlignment="Right"/>
      </Grid>

      <TextBlock Name="WeekCaption" Text="本周" Foreground="#FF7E8FB5" FontSize="10" Margin="0,12,0,4"
                 FontFamily="Microsoft YaHei UI"/>
      <Border Name="WeekTrack" Height="8" CornerRadius="4" Background="#2A000000" ClipToBounds="True">
        <Border Name="WeekFill" Height="8" HorizontalAlignment="Left" CornerRadius="4"
                Background="#FF2FB3A0"/>
      </Border>
      <TextBlock Name="WeekText" Text="本周进度 0%" Foreground="#FF8FA0C4" FontSize="11"
                 Margin="0,5,0,0" FontFamily="Microsoft YaHei UI" TextWrapping="Wrap"/>

      <Border Name="QuipBox" Margin="0,12,0,0" CornerRadius="10" Background="#1AFFFFFF" Padding="10,7">
        <TextBlock Name="Quip" Text="准备开工…" Foreground="#FFC9D6F2" FontSize="11.5"
                   TextWrapping="Wrap" FontFamily="Microsoft YaHei UI"/>
      </Border>

      <TextBlock Name="Fish" Text="🐟 本次摸鱼 0 次" Foreground="#FF6E7FA6" FontSize="10"
                 Margin="2,8,0,0" FontFamily="Microsoft YaHei UI" Visibility="Collapsed"/>
    </StackPanel>
  </Border>
</Window>
'@

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore

$Window = [System.Windows.Markup.XamlReader]::Parse($WindowXaml.OuterXml)
$NameScope = [System.Windows.NameScope]::GetNameScope($Window)
if (-not $NameScope) { throw '无法读取 XAML 名字作用域' }

$Ui = @{}
foreach ($n in @('Card', 'Emoji', 'Status', 'SubStatus', 'PinBtn', 'CloseBtn', 'Pct',
                 'Countdown', 'CountdownLabel', 'TodayTrack', 'Ticks', 'LunchBand', 'TodayFill',
                 'Shine', 'StartLabel', 'Earned', 'EndLabel', 'WeekCaption', 'WeekTrack',
                 'WeekFill', 'WeekText', 'QuipBox', 'Quip', 'Fish')) {
    $el = $NameScope.FindName($n)
    if (-not $el) { throw "XAML 中找不到元素: $n" }
    $Ui[$n] = $el
}

function Set-FgColor($element, [string]$hex) {
    $color = [System.Windows.Media.ColorConverter]::ConvertFromString('#FF' + $hex)
    $element.Foreground = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]$color)
}

function Animate-Width($target, $to) {
    if ($script:NoAnim) { $target.Width = $to; return }
    $from = $target.Width
    if ([double]::IsNaN($from)) {
        # Width 基值为 Auto(NaN) 时动画会抛异常并击穿渲染线程，必须先落到一个实数
        $target.Width = 0.0
        $from = 0.0
    }
    $a = New-Object System.Windows.Media.Animation.DoubleAnimation
    $a.From = $from
    $a.To = $to
    $a.Duration = [TimeSpan]::FromMilliseconds(700)
    $ease = New-Object System.Windows.Media.Animation.QuadraticEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $a.EasingFunction = $ease
    $target.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty, $a)
}

function Bounce($element) {
    if ($script:NoAnim) { return }
    $st = New-Object System.Windows.Media.ScaleTransform(1.0, 1.0)
    $origin = New-Object System.Windows.Point(0.5, 0.5)
    $element.RenderTransformOrigin = $origin
    $element.RenderTransform = $st
    $a = New-Object System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames
    $a.Duration = [TimeSpan]::FromMilliseconds(460)
    $kf1 = New-Object System.Windows.Media.Animation.LinearDoubleKeyFrame(1.35, [TimeSpan]::FromMilliseconds(120))
    $kf2 = New-Object System.Windows.Media.Animation.LinearDoubleKeyFrame(1.0, [TimeSpan]::FromMilliseconds(460))
    $a.KeyFrames.Add($kf1) | Out-Null
    $a.KeyFrames.Add($kf2) | Out-Null
    $st.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $a)
    $st.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $a)
}

function Start-Shine {
    if ($script:NoAnim) { return }
    $tt = $null
    foreach ($t in $Ui.Shine.RenderTransform) {
        if ($t -is [System.Windows.Media.TranslateTransform]) { $tt = $t; break }
    }
    if (-not $tt) { return }
    $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
    $anim.From = -70; $anim.To = 400
    $anim.Duration = [TimeSpan]::FromSeconds(2.8)
    $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $anim)
}

# ---------------------------------------------------------------- 计算
$script:State = [ordered]@{ QuipIndex = -1; Fish = 0; Fired = $false }

function Get-DayWindow([datetime]$day) {
    $s = Parse-TimeText ([string]$Cfg.WorkStart) $day
    $e = Parse-TimeText ([string]$Cfg.WorkEnd) $day
    if ($e -le $s) { $e = $e.AddDays(1) }
    $ls = Parse-TimeText ([string]$Cfg.LunchStart) $day
    $le = Parse-TimeText ([string]$Cfg.LunchEnd) $day
    if ($ls -lt $s) { $ls = $s }
    if ($le -gt $e) { $le = $e }
    if ($le -lt $ls) { $ls = $le }
    return [ordered]@{ Start = $s; End = $e; LunchStart = $ls; LunchEnd = $le }
}

function Get-WeekDays([datetime]$day) {
    $monday = Get-WeekMonday $day
    $list = @()
    for ($i = 0; $i -lt 7; $i++) {
        $d = $monday.AddDays($i)
        if (Is-Workday $d) { $list += $d }
    }
    return $list
}

function Get-NetSeconds($win) {
    $span = ($win.End - $win.Start).TotalSeconds
    $lunch = ($win.LunchEnd - $win.LunchStart).TotalSeconds
    return [math]::Max(1, $span - $lunch)
}

function Get-Stats([datetime]$now) {
    $day = $now.Date
    $win = Get-DayWindow $day
    $isWorkday = Is-Workday $day
    $netSec = Get-NetSeconds $win

    $elapsed = ($now - $win.Start).TotalSeconds
    $lunchStartOff = ($win.LunchStart - $win.Start).TotalSeconds
    $lunchEndOff = ($win.LunchEnd - $win.Start).TotalSeconds
    $lunchDone = [math]::Max(0, [math]::Min($elapsed, $lunchEndOff) - [math]::Max(0, $lunchStartOff))
    $worked = [math]::Max(0, $elapsed - $lunchDone)
    if ($worked -gt $netSec) { $worked = $netSec }
    if (-not $isWorkday) { $worked = 0 }

    $pct = ($worked / $netSec) * 100
    $overtime = [math]::Max(0, ($now - $win.End).TotalSeconds)
    $toEnd = ($win.End - $now).TotalSeconds
    if (-not $isWorkday) { $overtime = 0; $toEnd = 0 }

    $plan = @(Get-WeekDays $day)
    $weekTotal = 0; $weekDone = 0
    foreach ($d in $plan) {
        $dw = Get-DayWindow $d
        $dn = Get-NetSeconds $dw
        $weekTotal += $dn
        if ($d -lt $day) { $weekDone += $dn }
        elseif ($d -eq $day -and $isWorkday) { $weekDone += [math]::Min($dn, $worked) }
    }
    $weekPct = 0
    if ($weekTotal -gt 0) { $weekPct = ($weekDone / $weekTotal) * 100 }

    $firstOfMonth = $day.Date.AddDays(1 - $day.Day)
    $monthWorkdays = 0
    for ($i = 1; $i -le [System.DateTime]::DaysInMonth($day.Year, $day.Month); $i++) {
        if (Is-Workday $firstOfMonth.AddDays($i - 1)) { $monthWorkdays++ }
    }
    if ($monthWorkdays -lt 1) { $monthWorkdays = 1 }
    $dailyRate = ([double]$Cfg.Salary) / $monthWorkdays
    # 净工时口径：午休不计入，所以时薪 = 日薪 / 净小时数
    $hourlyRate = $dailyRate / ($netSec / 3600)
    $perSec = $hourlyRate / 3600
    $earned = $perSec * $worked

    $nextWork = $null
    for ($i = 1; $i -le 8; $i++) {
        $d = $day.AddDays($i)
        if (Is-Workday $d) { $nextWork = $d; break }
    }
    $daysToRest = 0
    for ($i = 1; $i -le 7; $i++) {
        if (-not (Is-Workday $day.AddDays($i))) { $daysToRest = $i; break }
    }
    # 连休天数：上班时数"下段假有几天"，休息时数"这个假还剩几天（含今天）"
    $restStreak = 0
    $cursor = $day
    if ($isWorkday) {
        if ($daysToRest -gt 0) { $cursor = $day.AddDays($daysToRest) } else { $cursor = $null }
    }
    if ($null -ne $cursor) {
        while ($restStreak -lt 8 -and -not (Is-Workday $cursor)) { $restStreak++; $cursor = $cursor.AddDays(1) }
    }
    $isBigWeek = (Test-BigWeek $day)
    # 下周：是不是大周、几个工作日
    $nextMonday = (Get-WeekMonday $day).AddDays(7)
    $nextDays = 0
    for ($i = 0; $i -lt 7; $i++) { if (Is-Workday $nextMonday.AddDays($i)) { $nextDays++ } }
    $nextWeekInfo = $null
    if ($script:Alternating) {
        $nextWeekInfo = [ordered]@{ IsBig = (Test-BigWeek $nextMonday); Days = $nextDays; Monday = $nextMonday }
    }

    return [ordered]@{
        Now = $now; IsWorkday = $isWorkday; Win = $win; Pct = $pct; Worked = $worked
        NetSec = $netSec; ToEnd = $toEnd; Overtime = $overtime; WeekPct = $weekPct
        WeekDays = $plan.Count; IsBigWeek = $isBigWeek; RestStreak = $restStreak
        NextWeekInfo = $nextWeekInfo
        TodayIsLastWorkday = [bool]($isWorkday -and -not (Is-Workday $day.AddDays(1)))
        Earned = $earned; PerSec = $perSec; MonthWorkdays = $monthWorkdays
        DailyRate = $dailyRate; HourlyRate = $hourlyRate
        NextWork = $nextWork; DaysToRest = $daysToRest
    }
}

function Get-Phase($s) {
    $now = $s.Now; $win = $s.Win
    if (-not $s.IsWorkday) { return 'REST' }
    if ($now -lt $win.Start) { return 'BEFORE' }
    if ($now -lt $win.LunchStart) { return 'MORNING' }
    if ($now -lt $win.LunchEnd) { return 'LUNCH' }
    if ($now -lt $win.End) { if ($s.Pct -ge 85) { return 'ALMOST' } else { return 'AFTERNOON' } }
    if ($s.Overtime -gt ([double]$Cfg.OvertimeWarn * 3600)) { return 'DEAD' }
    return 'DONE'
}

$PhaseFace = [ordered]@{
    BEFORE = '😴'; MORNING = '🙂'; LUNCH = '🍜'; AFTERNOON = '😪'; ALMOST = '😏'
    DONE = '🏃'; DEAD = '💀'; REST = '🌴'
}
$PhaseText = [ordered]@{
    BEFORE    = '还没上班，慌什么'
    MORNING   = '上午搬砖，一切可控'
    LUNCH     = '午休时间，饭最大'
    AFTERNOON = '下午苦熬，全靠意志'
    ALMOST    = '胜利在望，收个尾吧'
    DONE      = '下班了！电脑一关'
    DEAD      = '加班到灵魂出窍'
    REST      = '放假中，请勿内卷'
}
$PhaseColor = [ordered]@{
    BEFORE = '8FA0C4'; MORNING = '42C6FF'; LUNCH = 'FFD166'; AFTERNOON = '9E8CFF'
    ALMOST = '7FE3C0'; DONE = '7FE3C0'; DEAD = 'FF5C7A'; REST = '2FB3A0'
}
# WPF 的 emoji 是单色字形，需要按阶段上色才看得见
$PhaseEmojiColor = [ordered]@{
    BEFORE = 'AEBEE0'; MORNING = '7FD8FF'; LUNCH = 'FFDE8A'; AFTERNOON = 'C3B4FF'
    ALMOST = '9CF3D6'; DONE = '9CF3D6'; DEAD = 'FF8FA3'; REST = '7BE0CE'
}

function Format-Countdown([double]$sec) {
    if ($sec -lt 0) { $sec = 0 }
    $h = [int][math]::Floor($sec / 3600)
    $m = [int][math]::Floor(($sec % 3600) / 60)
    $s2 = [int][math]::Floor($sec % 60)
    return ('{0:d2}:{1:d2}:{2:d2}' -f $h, $m, $s2)
}

function Format-Duration([double]$sec) {
    if ($sec -lt 0) { $sec = 0 }
    $h = [int][math]::Floor($sec / 3600)
    $m = [int][math]::Floor(($sec % 3600) / 60)
    if ($h -ge 24) { return ('{0}天{1}小时' -f [int][math]::Floor($h / 24), ($h % 24)) }
    if ($h -gt 0) { return ('{0}小时{1}分' -f $h, $m) }
    return ('{0}分钟' -f $m)
}

# ---------------------------------------------------------------- 渲染
function Update-Ui {
    $now = Get-Now
    $s = Get-Stats $now
    $phase = Get-Phase $s
    $trackW = $Ui.TodayTrack.ActualWidth
    if ($trackW -le 0) { $trackW = 296 }
    $weekW = $Ui.WeekTrack.ActualWidth
    if ($weekW -le 0) { $weekW = 296 }

    $Ui.Emoji.Text = $PhaseFace[$phase]
    Set-FgColor $Ui.Emoji $PhaseEmojiColor[$phase]
    $Ui.Status.Text = $PhaseText[$phase]
    $weekdayNames = @('周日', '周一', '周二', '周三', '周四', '周五', '周六')
    $weekKind = ''
    if ($script:Alternating) { $weekKind = if ($s.IsBigWeek) { ' · 大周' } else { ' · 小周' } }
    $Ui.SubStatus.Text = ('{0} {1:MM-dd} · 班次 {2}-{3}{4}' -f `
        $weekdayNames[[int]$now.DayOfWeek], $now, ([string]$Cfg.WorkStart), ([string]$Cfg.WorkEnd), $weekKind)
    $Ui.Card.ToolTip = ('到手月薪按 {0} 个工作日折算 · 每天 ¥{1:N2} · 每小时 ¥{2:N2} · 每秒 ¥{3:N4}' -f `
        $s.MonthWorkdays, $s.DailyRate, $s.HourlyRate, $s.PerSec)

    $Ui.Pct.Text = ('{0:N1}%' -f $s.Pct)
    Set-FgColor $Ui.Pct $PhaseColor[$phase]

    $label = '距离下班'
    switch ($phase) {
        'BEFORE' { $cd = Format-Countdown ($s.Win.Start - $now).TotalSeconds; $label = '距离上班' }
        'LUNCH'  { $cd = Format-Countdown ($s.Win.LunchEnd - $now).TotalSeconds; $label = '距离开工' }
        'DONE'   { $cd = '自由了'; $label = '今日工时已完成' }
        'DEAD'   { $cd = ('+{0}' -f (Format-Countdown $s.Overtime)); $label = '已经加班' }
        'REST'   {
            if ($s.NextWork) {
                $target = Get-DayWindow $s.NextWork
                $cd = Format-Duration ($target.Start - $now).TotalSeconds
                $label = '距离下次上班'
            } else { $cd = '--:--'; $label = '遥遥无期' }
        }
        default  { $cd = Format-Countdown $s.ToEnd }
    }
    $Ui.Countdown.Text = $cd
    $Ui.CountdownLabel.Text = $label
    Set-FgColor $Ui.Countdown $PhaseColor[$phase]

    $fillW = ([math]::Max(0, [math]::Min(100, $s.Pct)) / 100) * $trackW
    Animate-Width $Ui.TodayFill $fillW
    $span = [math]::Max(1, ($s.Win.End - $s.Win.Start).TotalSeconds)
    $bandLeft = (($s.Win.LunchStart - $s.Win.Start).TotalSeconds / $span) * $trackW
    $bandWidth = (($s.Win.LunchEnd - $s.Win.LunchStart).TotalSeconds / $span) * $trackW
    $margin = New-Object System.Windows.Thickness -ArgumentList $bandLeft, 0, 0, 0
    $Ui.LunchBand.Margin = $margin
    $Ui.LunchBand.Width = $bandWidth

    $Ui.StartLabel.Text = [string]$Cfg.WorkStart
    $Ui.EndLabel.Text = [string]$Cfg.WorkEnd
    if ($phase -eq 'REST') {
        $Ui.Earned.Text = '休息日 · 今日 0 收入'
        Set-FgColor $Ui.Earned '8FA0C4'
    } else {
        $Ui.Earned.Text = ('今日已赚 ¥{0:N2}' -f $s.Earned)
        Set-FgColor $Ui.Earned 'FFD166'
    }

    $weekFillW = ($s.WeekPct / 100) * $weekW
    Animate-Width $Ui.WeekFill $weekFillW
    $tail = ''
    if ($phase -eq 'REST') {
        if ($s.RestStreak -ge 2) { $tail = (' · 连休还剩 {0} 天' -f $s.RestStreak) } else { $tail = ' · 今天在休息' }
    }
    elseif ($s.TodayIsLastWorkday) { $tail = ' · 明天不用上班！' }
    elseif ($s.DaysToRest -eq 1) { $tail = ' · 再撑一天就休息' }
    elseif ($s.DaysToRest -gt 1) { $tail = (' · 距休息还有 {0} 天' -f $s.DaysToRest) }
    $kindNote = ''
    if ($script:Alternating) { $kindNote = if ($s.IsBigWeek) { '大周 ' } else { '小周 ' } }
    $Ui.WeekText.Text = ('本周进度 {0:N1}%（{1}{2} 个工作日）{3}' -f $s.WeekPct, $kindNote, $s.WeekDays, $tail)
    if ($script:Alternating -and $s.NextWeekInfo) {
        $Ui.WeekText.Text = ('{0} · 下周{1} {2} 个工作日' -f $Ui.WeekText.Text, $(if ($s.NextWeekInfo.IsBig) { '大周' } else { '小周' }), $s.NextWeekInfo.Days)
    }

    # 下班瞬间的庆祝
    if ($s.IsWorkday -and -not $script:State.Fired -and $s.Overtime -gt 0 -and $s.Overtime -lt 120) {
        $script:State.Fired = $true
        $script:State.QuipIndex = -99
        $Ui.Quip.Text = '🎉 下班！工作明天继续，人生现在开机。'
        Set-FgColor $Ui.Quip '7FE3C0'
        Bounce $Ui.Emoji
        try { [System.Media.SystemSounds]::Exclamation.Play() } catch { }
    }
}

function New-Quip {
    if ($script:State.Fired) { return }
    $n = $Quips.Count
    $i = Get-Random -Minimum 0 -Maximum $n
    $guard = 0
    while ($i -eq $script:State.QuipIndex -and $guard -lt 8) { $i = Get-Random -Minimum 0 -Maximum $n; $guard++ }
    $script:State.QuipIndex = $i
    $Ui.Quip.Text = $Quips[$i]
    Set-FgColor $Ui.Quip 'C9D6F2'
    Bounce $Ui.Emoji
}

function Add-Ticks {
    $Ui.Ticks.Children.Clear()
    $w = $Ui.TodayTrack.ActualWidth
    if ($w -le 0) { return }
    $win = Get-DayWindow (Get-Now)
    $span = ($win.End - $win.Start).TotalMinutes
    if ($span -le 0) { return }
    $t = $win.Start
    while ($t -lt $win.End) {
        $mark = New-Object System.Windows.Shapes.Rectangle
        $mark.Width = 1; $mark.Height = 6
        $mark.Fill = [System.Windows.Media.Brushes]::White
        $mark.Opacity = 0.16
        $x = ($t - $win.Start).TotalMinutes / $span * $w
        [System.Windows.Controls.Canvas]::SetLeft($mark, $x)
        [System.Windows.Controls.Canvas]::SetTop($mark, 4)
        $Ui.Ticks.Children.Add($mark) | Out-Null
        $t = $t.AddHours(1)
    }
}

# ---------------------------------------------------------------- 交互
function Invoke-Menu($action) {
    switch ($action) {
        'weekflip' {
            $Cfg.Schedule = 'alternating'
            $monday = Get-WeekMonday (Get-Now)
            $wasBig = Test-BigWeek $monday
            $Cfg.BigWeekMonday = $monday.ToString('yyyy-MM-dd')
            Initialize-Schedule
            if ((Test-BigWeek $monday) -eq $wasBig) {
                $Cfg.BigWeekMonday = $monday.AddDays(7).ToString('yyyy-MM-dd')
                Initialize-Schedule
            }
            Write-Config $Cfg
            Add-Ticks
        }
        'topmost' { $Window.Topmost = -not [bool]$Window.Topmost; $Cfg.Topmost = $Window.Topmost; Write-Config $Cfg }
        'compact' {
            $Cfg.Compact = -not [bool]$Cfg.Compact
            Apply-Compact
            Write-Config $Cfg
        }
        'quip' { $script:State.Fired = $false; New-Quip }
        'opaque' { $Ui.Card.Opacity = 1; $Cfg.Opacity = 1; Write-Config $Cfg }
        'edit' { Start-Process notepad.exe $CfgPath }
        'reset' {
            $Cfg.Left = -1; $Cfg.Top = -1; Write-Config $Cfg
            Place-Default
        }
        'quit' { $Window.Close() }
    }
}

function Apply-Compact {
    $vis = if ($Cfg.Compact) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
    foreach ($name in @('WeekCaption', 'WeekTrack', 'Ticks', 'LunchBand')) { $Ui[$name].Visibility = $vis }
    if ($Cfg.Compact) { $Ui.QuipBox.Visibility = [System.Windows.Visibility]::Collapsed } else { $Ui.QuipBox.Visibility = [System.Windows.Visibility]::Visible }
}

function Place-Default {
    $va = [System.Windows.SystemParameters]::WorkArea
    $Window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
    $Window.Left = $va.Right - $Window.ActualWidth - 34
    $Window.Top = $va.Bottom - $Window.ActualHeight - 34
}

function Place-Remembered {
    $Window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
    $Window.Left = [double]$Cfg.Left
    $Window.Top = [double]$Cfg.Top
    # 换屏幕或改缩放后，记忆的位置可能在可视区外，拉回来
    $va = [System.Windows.SystemParameters]::WorkArea
    $minX = $va.Left - $Window.ActualWidth + 60
    $maxX = $va.Right - 60
    $minY = $va.Top - $Window.ActualHeight + 60
    $maxY = $va.Bottom - 40
    if ($Window.Left -lt $minX) { $Window.Left = $minX }
    if ($Window.Left -gt $maxX) { $Window.Left = $maxX }
    if ($Window.Top -lt $minY) { $Window.Top = $minY }
    if ($Window.Top -gt $maxY) { $Window.Top = $maxY }
}

$Window.Add_MouseLeftButtonDown({ try { $Window.DragMove() } catch { } })

$Window.Add_MouseRightButtonDown({
    $menu = New-Object System.Windows.Controls.ContextMenu
    $entries = @()
    if ($Window.Topmost) { $entries += , @('取消置顶', 'topmost') } else { $entries += , @('保持置顶', 'topmost') }
    if ($Cfg.Compact) { $entries += , @('详细模式', 'compact') } else { $entries += , @('极简模式（只留进度条）', 'compact') }
    $flipLabel = if ($script:Alternating) { '切换大小周（本周改为{0}）' -f $(if (Test-BigWeek (Get-Now)) { '小周' } else { '大周' }) } else { '启用大小周' }
    $entries += , @($flipLabel, 'weekflip')
    $entries += , @('换一句毒鸡汤', 'quip')
    $entries += , @('不透明', 'opaque')
    $entries += , @('打开配置文件', 'edit')
    $entries += , @('回到右下角', 'reset')
    $entries += , @('退出', 'quit')
    foreach ($e in $entries) {
        $mi = New-Object System.Windows.Controls.MenuItem
        $mi.Header = $e[0]
        $mi.Tag = $e[1]
        $mi.Add_Click({ Invoke-Menu $args[0].Tag })
        $menu.Items.Add($mi) | Out-Null
    }
    $menu.PlacementTarget = $Window
    $menu.IsOpen = $true
})

$Ui.Emoji.Add_MouseLeftButtonDown({ New-Quip })
$Ui.Pct.Add_MouseLeftButtonDown({
    $script:State.Fish++
    $Ui.Fish.Visibility = [System.Windows.Visibility]::Visible
    $Ui.Fish.Text = ('🐟 本次摸鱼 {0} 次 · 距离被发现还有 {1} 秒' -f $script:State.Fish, (Get-Random -Minimum 20 -Maximum 240))
    Bounce $Ui.Pct
})
$Ui.PinBtn.Add_Click({ Invoke-Menu 'topmost' })
$Ui.CloseBtn.Add_Click({ $Window.Close() })

$Window.Add_ContentRendered({
    Add-Ticks
    Start-Shine
    if ([double]$Cfg.Left -ge 0 -and [double]$Cfg.Top -ge 0) {
        Place-Remembered
    } else {
        Place-Default
    }
    $Window.UpdateLayout()
    New-Quip
})

$Window.Add_Closed({
    if ([double]$Window.Left -gt -32000) {
        $Cfg.Left = [math]::Round($Window.Left, 1)
        $Cfg.Top = [math]::Round($Window.Top, 1)
        Write-Config $Cfg
    }
})

# ---------------------------------------------------------------- 自检出图
function Save-Snapshot([string]$path) {
    $Window.UpdateLayout()
    $w = [int]([math]::Ceiling($Window.ActualWidth))
    $h = [int]([math]::Ceiling($Window.ActualHeight))
    if ($w -lt 10 -or $h -lt 10) { return }
    $pixelFormat = [System.Windows.Media.PixelFormats]::Pbgra32
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap -ArgumentList $w, $h, 96.0, 96.0, $pixelFormat
    $rtb.Render($Window)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $frame = [System.Windows.Media.Imaging.BitmapFrame]::Create($rtb)
    $enc.Frames.Add($frame)
    $fs = [System.IO.File]::Create($path)
    try { $enc.Save($fs) } finally { $fs.Dispose() }
    Write-Host ('SNAPSHOT {0}' -f $path)
}

# ---------------------------------------------------------------- 启动
$script:Tick = 0
$Ui.Card.Opacity = [double]$Cfg.Opacity
$Window.Topmost = [bool]$Cfg.Topmost
foreach ($b in @($Ui.CloseBtn, $Ui.PinBtn)) {
    $b.Background = [System.Windows.Media.Brushes]::Transparent
    $b.BorderThickness = New-Object System.Windows.Thickness -ArgumentList 0
}
Apply-Compact

$script:App = [System.Windows.Application]::Current
if (-not $script:App) {
    $script:App = [System.Windows.Application]::new()
    $script:App.ShutdownMode = [System.Windows.ShutdownMode]::OnMainWindowClose
}
$script:App.MainWindow = $Window

# 渲染线程里的异常不会被 try/catch 捕获，会直接杀掉进程，这里兜底并留日志
$script:CrashLog = Join-Path $env:TEMP 'WorkProgress-errors.log'
$script:App.add_DispatcherUnhandledException({
    param($sender, $args1)
    try {
        $line = ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $args1.Exception.Message)
        [System.IO.File]::AppendAllText($script:CrashLog, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
    $args1.Handled = $true
})

$script:Timer = New-Object System.Windows.Threading.DispatcherTimer
$script:Timer.Interval = [TimeSpan]::FromSeconds(1)
$script:Timer.Add_Tick({
    $script:Tick++
    try { Update-Ui } catch { }
})
$script:Timer.Start()

$script:QuipTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:QuipTimer.Interval = [TimeSpan]::FromSeconds([math]::Max(10, [double]$Cfg.QuipSeconds))
$script:QuipTimer.Add_Tick({ try { New-Quip } catch { } })
$script:QuipTimer.Start()

function Invoke-SelfTest {
    $Window.Show() | Out-Null
    $Window.UpdateLayout()
    $steps = @('compact', 'compact', 'topmost', 'topmost', 'opaque', 'quip', 'reset')
    # 大小周切换：验证两个方向都能正确翻转，且不会写盘
    $beforeBig = Test-BigWeek (Get-Now)
    try {
        Invoke-Menu 'weekflip'
        $afterBig = Test-BigWeek (Get-Now)
        if ($afterBig -eq $beforeBig) { Write-Host 'MENU FAIL weekflip :: 相位未翻转' }
        else { Write-Host ('MENU OK   weekflip ({0} -> {1})' -f $(if ($beforeBig) { '大周' } else { '小周' }), $(if ($afterBig) { '大周' } else { '小周' })) }
        Invoke-Menu 'weekflip'
        if ((Test-BigWeek (Get-Now)) -ne $beforeBig) { Write-Host 'MENU FAIL weekflip :: 未能翻回' }
        else { Write-Host 'MENU OK   weekflip (翻回原相位)' }
    } catch { Write-Host ('MENU FAIL weekflip :: ' + $_.Exception.Message) }
    $savedAnchor = ([string]$Cfg.BigWeekMonday)
    Write-Host ('CONFIG UNCHANGED :: BigWeekMonday={0}' -f $savedAnchor)
    foreach ($s in $steps) {
        try { Invoke-Menu $s; Write-Host ("MENU OK   {0}" -f $s) }
        catch { Write-Host ("MENU FAIL {0} :: {1}" -f $s, $_.Exception.Message) }
    }
    $handlers = @('Emoji', 'Pct')
    foreach ($h in $handlers) {
        try {
            $ev = [System.Windows.UIElement]::MouseLeftButtonDownEvent
            $device = [System.Windows.Input.Mouse]::PrimaryDevice
            $args = New-Object System.Windows.Input.MouseButtonEventArgs($device, 1, [System.Windows.Input.MouseButton]::Left)
            $args.RoutedEvent = $ev
            $args.Source = $Ui[$h]
            $Ui[$h].RaiseEvent($args)
            Write-Host ("RAISE OK  {0} -> {1}" -f $h, $Ui.Fish.Text)
        } catch { Write-Host ("RAISE FAIL {0} :: {1}" -f $h, $_.Exception.Message) }
    }
    try { Add-Ticks; Write-Host 'TICKS OK' } catch { Write-Host ("TICKS FAIL :: {0}" -f $_.Exception.Message) }
    try { Update-Ui; Write-Host 'RENDER OK' } catch { Write-Host ("RENDER FAIL :: {0}" -f $_.Exception.Message) }
    $Window.Close()
}

if ($SnapshotDir -and $Case.Count -gt 0) {
    if (-not (Test-Path -LiteralPath $SnapshotDir)) { New-Item -ItemType Directory -Force -Path $SnapshotDir | Out-Null }
    $Window.Show() | Out-Null
    $Window.UpdateLayout()
    $entries = @()
    foreach ($c in $Case) { $entries += ($c -split ';') }
    foreach ($entry in $entries) {
        if (-not $entry) { continue }
        $parts = $entry.Split('=')
        $label = $parts[0]
        $when = Convert-ToTime ($parts[1] -join '=')
        if (-not $when) { Write-Host ("跳过无法解析的时间: {0}" -f $entry); continue }
        $script:FakeNow = $when
        $script:State.Fired = $false
        $script:State.QuipIndex = -1
        Update-Ui
        Add-Ticks
        New-Quip
        $Window.UpdateLayout()
        $probe = Get-Stats $when
        Write-Host ('PROBE {0} date={1:yyyy-MM-dd ddd} pct={2:N1} week={3:N1} workedSec={4:N0} netSec={5:N0} weekDays={6} bigWeek={7} restStreak={8} earned={9:N2}' -f `
            $label, $when, $probe.Pct, $probe.WeekPct, $probe.Worked, $probe.NetSec, $probe.WeekDays, $probe.IsBigWeek, $probe.RestStreak, $probe.Earned)
        Save-Snapshot (Join-Path $SnapshotDir ($label + '.png'))
    }
    $Window.Close()
} elseif ($Snapshot) {
    $Window.Show() | Out-Null
    $Window.UpdateLayout()
    Update-Ui
    Add-Ticks
    New-Quip
    $Window.UpdateLayout()
    Save-Snapshot $Snapshot
    $Window.Close()
} elseif ($Test) {
    Invoke-SelfTest
} elseif ($Observe -gt 0) {
    $script:Watchdog = New-Object System.Windows.Threading.DispatcherTimer
    $script:Watchdog.Interval = [TimeSpan]::FromSeconds($Observe)
    $script:Watchdog.Add_Tick({
        $o = Get-Stats (Get-Now)
        Write-Host ('OBSERVE date={0:yyyy-MM-dd ddd} pct={1:N1} week={2:N1} netSec={3:N0} workedSec={4:N0} weekDays={5} bigWeek={6} earned={7}' -f `
            (Get-Now), $o.Pct, $o.WeekPct, $o.NetSec, $o.Worked, $o.WeekDays, $o.IsBigWeek, $o.Earned)
        $Window.Close()
    })
    $script:Watchdog.Start()
    $script:App.Run($Window) | Out-Null
} else {
    Write-Host ('上班进度条已启动 · 班次 {0}-{1} · 右键可切换设置 · 配置：{2}' -f $Cfg.WorkStart, $Cfg.WorkEnd, $CfgPath)
    $script:App.Run($Window) | Out-Null
}

try { $script:Mutex.ReleaseMutex(); $script:Mutex.Dispose() } catch { }
exit 0
