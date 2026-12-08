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
    Schedule     = 'double'              # double=双休  single=单休  alternating=大小周  custom=自定义
    WorkDays     = @(1, 2, 3, 4, 5)      # 小周 / 固定模式的上班日，1=周一 ... 7=周日
    BigWeekDays  = @(1, 2, 3, 4, 5, 6)   # 大周的上班日（仅 Schedule=alternating 时生效）
    CustomDays   = @(1, 2, 3, 4, 5)      # 自定义模式的上班日（仅 Schedule=custom 时生效）
    BigWeekMonday = ''                   # 锚点：某个"大周"的周一，留空则自动取本周
    Salary       = 8000                  # 月薪（元，按到手算）
    OvertimeWarn = 2                     # 加班超过几小时开始变脸
    Theme        = 'glass'               # glass = 玻璃拟态；solid = 深色面板
    GlassFrosted = $false                # 磨砂开关：true = 磨砂玻璃（模糊壁纸），false = 透明玻璃（看穿下层）
    GlassBlur    = 14                    # 磨砂强度（1-24），仅磨砂开启时生效
    GlassSat     = 1.55                  # 饱和度增益，玻璃靠提饱和保持通透
    GlassTint    = '#4D0E1622'           # 玻璃上的冷色蒙层（ARGB，前两位是浓度）
    BgOpacity    = 80                    # 界面透明度 0-100：100 = 纯透明，0 = 完全不透明
    TextOpacity  = 0                     # 文字透明度 0-100，独立于界面（0 = 文字完全不透明）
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
$script:CustomDayList = @($Cfg.CustomDays | ForEach-Object { [int]$_ })
$script:ScheduleMode = [string]$Cfg.Schedule
$script:Alternating = ($script:ScheduleMode -eq 'alternating')

function Get-WeekMonday([datetime]$day) {
    $dow = [int]$day.DayOfWeek
    $offset = 1 - $dow
    if ($dow -eq 0) { $offset = -6 }
    return $day.Date.AddDays($offset)
}

# 锚点周一：大小周以它为零点交替；未配置时默认"本周是大周"
function Initialize-Schedule {
    $script:ScheduleMode = [string]$Cfg.Schedule
    $script:Alternating = ($script:ScheduleMode -eq 'alternating')
    $script:WorkDayList = @($Cfg.WorkDays | ForEach-Object { [int]$_ })
    $script:BigWeekDayList = @($Cfg.BigWeekDays | ForEach-Object { [int]$_ })
    $script:CustomDayList = @($Cfg.CustomDays | ForEach-Object { [int]$_ })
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

# 当前排班模式的短标签，用于副标题
function Get-ScheduleLabel($stats) {
    switch ($script:ScheduleMode) {
        'double'      { return '双休' }
        'single'      { return '单休' }
        'alternating' { if ($stats.IsBigWeek) { return '大周' } else { return '小周' } }
        'custom'      { return ('自定义 {0} 天' -f $script:CustomDayList.Count) }
        default       { return '' }
    }
}

function Parse-TimeText([string]$text, [datetime]$day) {
    $m = [regex]::Match($text, '^(\d{1,2})\D+(\d{1,2})')
    if (-not $m.Success) { return $day.Date.AddHours(9) }
    return $day.Date.AddMinutes([int]$m.Groups[1].Value * 60 + [int]$m.Groups[2].Value)
}

function Is-Workday([datetime]$day) {
    $dow = [int]$day.DayOfWeek
    if ($dow -eq 0) { $dow = 7 }
    switch ($script:ScheduleMode) {
        'double'      { return ($dow -ge 1 -and $dow -le 5) }
        'single'      { return ($dow -eq 6) }        # 单休 = 只休周日
        'alternating' {
            if (Test-BigWeek $day) { return ($script:BigWeekDayList -contains $dow) }
            return ($script:WorkDayList -contains $dow)
        }
        'custom'      { return ($script:CustomDayList -contains $dow) }
        default {
            if ($script:Alternating -and (Test-BigWeek $day)) {
                return ($script:BigWeekDayList -contains $dow)
            }
            return ($script:WorkDayList -contains $dow)
        }
    }
}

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
# 磨砂玻璃：把壁纸按 Windows 桌面填充方式映射到窗口矩形，裁出那一块再模糊。
# 用壁纸文件而不是抓屏，是为了避免把窗口自己抓进背景（二次刷新会糊成平板色）。
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class GlassEngine
{
    static int Cl(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }

    public sealed class Result
    {
        public byte[] Pixels; public int Width; public int Height; public double Luminance;
    }

    static byte[] BoxPass(byte[] img, int w, int h, int r, bool horiz)
    {
        byte[] o = new byte[img.Length];
        int n = horiz ? w : h;
        int lines = horiz ? h : w;
        int cnt = 2 * r + 1;
        for (int line = 0; line < lines; line++)
        {
            int ab = 0, ag = 0, ar = 0, aa = 0;
            for (int k = -r; k <= r; k++)
            {
                int p = Cl(k, 0, n - 1);
                int idx = (horiz ? line * w + p : p * w + line) * 4;
                ab += img[idx]; ag += img[idx + 1]; ar += img[idx + 2]; aa += img[idx + 3];
            }
            for (int j = 0; j < n; j++)
            {
                int oi = (horiz ? line * w + j : j * w + line) * 4;
                o[oi] = (byte)(ab / cnt); o[oi + 1] = (byte)(ag / cnt);
                o[oi + 2] = (byte)(ar / cnt); o[oi + 3] = (byte)(aa / cnt);
                int rem = Cl(j - r, 0, n - 1), add = Cl(j + r + 1, 0, n - 1);
                int ri = (horiz ? line * w + rem : rem * w + line) * 4;
                int ai = (horiz ? line * w + add : add * w + line) * 4;
                ab += img[ai] - img[ri]; ag += img[ai + 1] - img[ri + 1];
                ar += img[ai + 2] - img[ri + 2]; aa += img[ai + 3] - img[ri + 3];
            }
        }
        return o;
    }

    // src: 壁纸 Bgra32 像素；(wx,wy,ww,wh): 窗口在屏幕物理像素中的矩形
    public static Result Render(byte[] src, int iw, int ih,
        int sw, int sh, int wx, int wy, int ww, int wh, int style,
        int blur, double sat, uint tint)
    {
        Result res = new Result(); res.Luminance = -1;
        if (src == null || iw < 2 || ih < 2 || ww < 8 || wh < 8) return res;
        if (blur < 0) blur = 0; if (blur > 24) blur = 24;

        double scale = 1.0, offx = 0, offy = 0;
        double sxr = 1.0, syr = 1.0;
        if (style == 4) { sxr = (double)iw / sw; syr = (double)ih / sh; }
        else if (style == 0)
        {
            offx = (sw - iw) / 2.0; offy = (sh - ih) / 2.0;
        }
        else
        {
            double a = (double)sw / iw, b = (double)sh / ih;
            scale = (style == 6) ? Math.Min(a, b) : Math.Max(a, b);
            double dw = iw * scale, dh = ih * scale;
            offx = (sw - dw) / 2.0; offy = (sh - dh) / 2.0;
            sxr = 1.0 / scale; syr = 1.0 / scale;
        }

        double fx = (wx - offx) * sxr, fy = (wy - offy) * syr;
        double fw = ww * sxr, fh = wh * syr;
        int x0 = Cl((int)Math.Floor(fx), 0, iw - 1), y0 = Cl((int)Math.Floor(fy), 0, ih - 1);
        int x1 = Cl((int)Math.Ceiling(fx + fw), 0, iw), y1 = Cl((int)Math.Ceiling(fy + fh), 0, ih);
        if (x1 <= x0 || y1 <= y0) return res;

        int ow = Math.Min(ww, 900); int oh = Math.Min(wh, 900);
        byte[] outBuf = new byte[ow * oh * 4];
        double spanx = (double)(x1 - x0) / ow, spany = (double)(y1 - y0) / oh;
        double total = 0;

        for (int y = 0; y < oh; y++)
        {
            int syv = Cl(y0 + (int)(y * spany), 0, ih - 1);
            for (int x = 0; x < ow; x++)
            {
                int sxv = Cl(x0 + (int)(x * spanx), 0, iw - 1);
                int si = (syv * iw + sxv) * 4, oi = (y * ow + x) * 4;
                outBuf[oi] = src[si]; outBuf[oi + 1] = src[si + 1];
                outBuf[oi + 2] = src[si + 2]; outBuf[oi + 3] = 255;
                total += 0.114 * src[si] + 0.587 * src[si + 1] + 0.299 * src[si + 2];
            }
        }
        double lum = total / (ow * oh);
        res.Width = ow; res.Height = oh; res.Luminance = lum;

        // blur <= 0 表示不磨砂：保留清晰玻璃，只做蒙层与边缘折射
        if (blur > 0)
        {
            // 三次盒式近似高斯，配合格降采样得到柔滑的磨砂
            outBuf = BoxPass(outBuf, ow, oh, blur, true);
            outBuf = BoxPass(outBuf, ow, oh, blur, false);
            outBuf = BoxPass(outBuf, ow, oh, Math.Max(1, blur / 2), true);
            outBuf = BoxPass(outBuf, ow, oh, Math.Max(1, blur / 2), false);
        }

        int ta = (int)((tint >> 24) & 0xFF), tr = (int)((tint >> 16) & 0xFF);
        int tg = (int)((tint >> 8) & 0xFF), tb = (int)(tint & 0xFF);
        // 壁纸偏亮时加深蒙层，保证白字可读
        double boost = lum > 120 ? Math.Min(1.7, 1.0 + (lum - 120) / 130.0) : 1.0;
        int alpha = Cl((int)(ta * boost), 0, 235);
        double af = alpha / 255.0;

        for (int y = 0; y < oh; y++)
        {
            for (int x = 0; x < ow; x++)
            {
                int i = (y * ow + x) * 4;
                // 边缘折射：靠近边框时向内压缩取样并提亮，模拟有一定厚度的玻璃
                double dx = Math.Min(x, ow - 1 - x);
                double dy = Math.Min(y, oh - 1 - y);
                double d = Math.Min(dx, dy);
                double edge = 1.0;
                double edgeGlow = 0;
                double band = 7.0;
                if (d < band)
                {
                    double k = 1.0 - d / band;
                    edgeGlow = k * k * 58.0;
                    edge = 1.0 + 0.06 * k * k;
                }
                double b0 = outBuf[i] * edge, g0 = outBuf[i + 1] * edge, r0 = outBuf[i + 2] * edge;
                double avg = (b0 + g0 + r0) / 3.0;
                if (sat != 1.0)
                {
                    b0 = Cl((int)(avg + (b0 - avg) * sat), 0, 255);
                    g0 = Cl((int)(avg + (g0 - avg) * sat), 0, 255);
                    r0 = Cl((int)(avg + (r0 - avg) * sat), 0, 255);
                }
                double u = (double)x / (ow - 1), v = (double)y / (oh - 1);
                // 冷色蒙层 + 左上高光，模拟玻璃的受光方向
                double sheen = (1.0 - (u * 0.5 + v * 0.5));
                sheen = sheen * sheen * 26.0;
                double glow = edgeGlow;
                outBuf[i]     = (byte)Cl((int)(b0 * (1 - af) + tb * af + sheen + glow), 0, 255);
                outBuf[i + 1] = (byte)Cl((int)(g0 * (1 - af) + tg * af + sheen + glow), 0, 255);
                outBuf[i + 2] = (byte)Cl((int)(r0 * (1 - af) + tr * af + sheen + glow), 0, 255);
                outBuf[i + 3] = 255;
            }
        }
        res.Pixels = outBuf;
        return res;
    }
}
'@ -Language CSharp

[xml]$WindowXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="上班进度条" Width="330" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ShowInTaskbar="False" ResizeMode="NoResize" UseLayoutRounding="True"
        TextOptions.TextFormattingMode="Display" Topmost="True">
  <Border Name="Card" CornerRadius="18" Margin="14" Background="Transparent">
    <Border.BorderBrush>
      <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
        <GradientStop Color="#80FFFFFF" Offset="0"/>
        <GradientStop Color="#3AFFFFFF" Offset="0.35"/>
        <GradientStop Color="#1FFFFFFF" Offset="0.7"/>
        <GradientStop Color="#4DFFFFFF" Offset="1"/>
      </LinearGradientBrush>
    </Border.BorderBrush>
    <Border.BorderThickness>1</Border.BorderThickness>
    <Border.Effect>
      <DropShadowEffect BlurRadius="22" ShadowDepth="4" Opacity="0.5" Color="#FF000000"/>
    </Border.Effect>
    <Grid>
      <!-- 背景层：承载玻璃位图或实色渐变，透明度独立于文字 -->
      <Border Name="BgLayer" CornerRadius="17" IsHitTestVisible="False">
        <Border.Background>
          <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
            <GradientStop Color="#F6141A2C" Offset="0"/>
            <GradientStop Color="#F61E1533" Offset="0.55"/>
            <GradientStop Color="#F60D1A31" Offset="1"/>
          </LinearGradientBrush>
        </Border.Background>
        <!-- 玻璃内部：顶部镜面反光 + 底部沉色，模拟受光方向 -->
        <Border Name="Gloss" CornerRadius="17" IsHitTestVisible="False">
          <Border.Background>
            <LinearGradientBrush StartPoint="0,0" EndPoint="0.3,1">
              <GradientStop Color="#2EFFFFFF" Offset="0"/>
              <GradientStop Color="#10FFFFFF" Offset="0.16"/>
              <GradientStop Color="#00FFFFFF" Offset="0.42"/>
              <GradientStop Color="#0A000000" Offset="0.78"/>
              <GradientStop Color="#1C000000" Offset="1"/>
            </LinearGradientBrush>
          </Border.Background>
        </Border>
      </Border>
      <StackPanel Name="Root" Margin="16,12,16,14">
      <!-- 内容层：文字透明度独立控制，不随背景变淡 -->
      <StackPanel Name="Content">

      <Grid>
        <TextBlock Name="SubStatus" Text="上班进度条" Foreground="#FF9FB0D0" FontSize="11"
                   FontFamily="Microsoft YaHei UI" VerticalAlignment="Center" Margin="0,0,54,0"
                   TextTrimming="CharacterEllipsis"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
          <Button Name="PinBtn" Content="📌" Width="24" Height="24" Padding="0" FontSize="11"
                  FontFamily="Segoe UI Emoji" Foreground="#FF9FB0D0" Cursor="Hand" ToolTip="置顶开关"/>
          <Button Name="CloseBtn" Content="✕" Width="24" Height="24" Padding="0" FontSize="11"
                  Foreground="#FF9FB0D0" Cursor="Hand" ToolTip="退出（只关这个小组件）"/>
        </StackPanel>
      </Grid>

      <Grid Margin="0,10,0,0">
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

      <Border Name="CelebrateBox" Margin="0,10,0,0" CornerRadius="10" Background="#227FE3C0"
              BorderBrush="#3D7FE3C0" BorderThickness="1" Padding="10,7" Visibility="Collapsed">
        <TextBlock Name="Celebrate" Text="" Foreground="#FF9CF3D6" FontSize="11.5"
                   TextWrapping="Wrap" FontFamily="Microsoft YaHei UI"/>
      </Border>

      <TextBlock Name="Fish" Text="🐟 本次摸鱼 0 次" Foreground="#FF6E7FA6" FontSize="10"
                 Margin="2,8,0,0" FontFamily="Microsoft YaHei UI" Visibility="Collapsed"/>
      </StackPanel>

      <!-- 透明度面板：始终不透明，否则调文字透明度时滑块自己会消失 -->
      <StackPanel Name="OpacityPanel" Margin="0,8,0,0" Visibility="Collapsed">
        <Grid Margin="0,2,0,0">
          <TextBlock Name="BgOpacityLabel" Text="界面" Foreground="#FF8FA0C4" FontSize="10.5"
                     VerticalAlignment="Center" FontFamily="Microsoft YaHei UI"/>
          <TextBlock Name="BgOpacityValue" Text="60%" Foreground="#FFB9C8E8" FontSize="10.5"
                     HorizontalAlignment="Right" FontFamily="Consolas"/>
        </Grid>
        <Slider Name="BgSlider" Minimum="0" Maximum="100" Value="60" Margin="0,2,0,0"
                Height="16" IsSnapToTickEnabled="True" TickFrequency="5"
                Foreground="#FF42C6FF" Cursor="Hand"/>
        <Grid Margin="0,6,0,0">
          <TextBlock Text="文字" Foreground="#FF8FA0C4" FontSize="10.5"
                     VerticalAlignment="Center" FontFamily="Microsoft YaHei UI"/>
          <TextBlock Name="TextOpacityValue" Text="0%" Foreground="#FFB9C8E8" FontSize="10.5"
                     HorizontalAlignment="Right" FontFamily="Consolas"/>
        </Grid>
        <Slider Name="TextSlider" Minimum="0" Maximum="100" Value="0" Margin="0,2,0,0"
                Height="16" IsSnapToTickEnabled="True" TickFrequency="5"
                Foreground="#FFFFD166" Cursor="Hand"/>
      </StackPanel>
      </StackPanel>
    </Grid>
  </Border>
</Window>
'@

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore

$Window = [System.Windows.Markup.XamlReader]::Parse($WindowXaml.OuterXml)
$NameScope = [System.Windows.NameScope]::GetNameScope($Window)
if (-not $NameScope) { throw '无法读取 XAML 名字作用域' }

$Ui = @{}
foreach ($n in @('Card', 'BgLayer', 'Content', 'OpacityPanel', 'BgSlider', 'TextSlider',
                 'BgOpacityValue', 'TextOpacityValue', 'SubStatus', 'PinBtn', 'CloseBtn', 'Pct',
                 'Countdown', 'CountdownLabel', 'TodayTrack', 'Ticks', 'LunchBand', 'TodayFill',
                 'Shine', 'StartLabel', 'Earned', 'EndLabel', 'WeekCaption', 'WeekTrack',
                 'WeekFill', 'WeekText', 'CelebrateBox', 'Celebrate', 'Fish')) {
    $el = $NameScope.FindName($n)
    if (-not $el) { throw "XAML 中找不到元素: $n" }
    $Ui[$n] = $el
}

function Set-FgColor($element, [string]$hex) {
    $color = [System.Windows.Media.ColorConverter]::ConvertFromString('#FF' + $hex)
    $element.Foreground = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]$color)
}

# ---------------------------------------------------------------- 毛玻璃
$script:SolidBackground = $Ui.BgLayer.Background
$script:WallPx = $null      # 壁纸 BGRA32 像素
$script:WallSize = @(0, 0)
$script:GlassFail = ''

function Get-WallpaperInfo {
    $path = ''
    $style = 10
    try {
        $path = [string](Get-ItemProperty 'HKCU:\Control Panel\Desktop' -Name Wallpaper -ErrorAction Stop).Wallpaper
        $s = [string](Get-ItemProperty 'HKCU:\Control Panel\Desktop' -Name WallpaperStyle -ErrorAction SilentlyContinue).WallpaperStyle
        if ($s -match '^\d+$') { $style = [int]$s }
    } catch { }
    return [ordered]@{ Path = $path; Style = $style }
}

function Load-WallpaperPixels {
    $info = Get-WallpaperInfo
    if (-not $info.Path -or -not (Test-Path -LiteralPath $info.Path)) { $script:GlassFail = '找不到壁纸文件'; return $info }
    try {
        $img = New-Object System.Windows.Media.Imaging.BitmapImage
        $img.BeginInit()
        $img.UriSource = New-Object System.Uri($info.Path, [System.UriKind]::Absolute)
        $img.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $img.CreateOptions = [System.Windows.Media.Imaging.BitmapCreateOptions]::IgnoreImageCache
        # 限制解码尺寸，避免大图吃内存；2560 足够覆盖常见单屏
        $img.DecodePixelWidth = 2560
        $img.EndInit()
        $fmt = [System.Windows.Media.PixelFormats]::Bgra32
        $stride = [int]$img.PixelWidth * 4
        $buf = New-Object 'byte[]' ($stride * [int]$img.PixelHeight)
        $img.CopyPixels($buf, $stride, 0)
        $script:WallPx = $buf
        $script:WallSize = @([int]$img.PixelWidth, [int]$img.PixelHeight)
        $script:GlassFail = ''
    } catch {
        $script:WallPx = $null
        $script:GlassFail = "壁纸解码失败: $($_.Exception.Message)"
    }
    return $info
}

# 透明玻璃用的一层极淡色调：颜色取自 GlassTint，浓度固定，最终可见度交给 BgLayer.Opacity
function Get-ClearTintBrush {
    $hex = ([string]$Cfg.GlassTint).Replace('#','')
    if ($hex.Length -lt 8) { $hex = 'FF' + $hex }
    $rgb = $hex.Substring(2)
    $color = [System.Windows.Media.ColorConverter]::ConvertFromString('#F0' + $rgb)
    return New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]$color)
}

function Update-Glass {
    if ([string]$Cfg.Theme -ne 'glass') { $Ui.BgLayer.Background = $script:SolidBackground; return $false }
    # 透明玻璃：不抓屏也不映射壁纸，只留一层薄色调。
    # 分层窗口的透明像素由 DWM 直接合成下层内容，所以能真正看穿到任何界面，零闪烁零开销。
    if (-not [bool]$Cfg.GlassFrosted) {
        $Ui.BgLayer.Background = Get-ClearTintBrush
        $script:GlassMode = 'clear'
        $script:GlassOk = $true
        return $true
    }
    try {
        $card = $Ui.Card
        if ($card.ActualWidth -lt 8 -or $card.ActualHeight -lt 8) { return $false }
        $dpi = [System.Windows.Media.VisualTreeHelper]::GetDpi($Window)
        $sx = [double]$dpi.DpiScaleX
        $sy = [double]$dpi.DpiScaleY
        # PointToScreen 返回物理像素；ActualWidth/Height 是 DIP，需按缩放换算
        $origin = $card.PointToScreen([System.Windows.Point]::new(0, 0))
        $wx = [int][math]::Round($origin.X)
        $wy = [int][math]::Round($origin.Y)
        $ww = [int][math]::Round($card.ActualWidth * $sx)
        $wh = [int][math]::Round($card.ActualHeight * $sy)
        if ($ww -lt 8 -or $wh -lt 8) { return $false }
        $tint = [Convert]::ToUInt32(([string]$Cfg.GlassTint).Replace('#',''), 16)
        # 磨砂玻璃：Win10 的分层窗口不支持"排除于屏幕抓取"，抓屏又必然闪烁，
        # 所以这里用壁纸做模糊源 —— 视觉上与真磨砂几乎一致，且完全不闪。
        if (-not $script:WallPx) { $Ui.BgLayer.Background = Get-ClearTintBrush; $script:GlassMode = 'clear'; return $true }
        $blur = [int]$Cfg.GlassBlur
        $res = [GlassEngine]::Render($script:WallPx, $script:WallSize[0], $script:WallSize[1],
            [int]($script:ScreenSize[0] * $sx), [int]($script:ScreenSize[1] * $sy),
            $wx, $wy, $ww, $wh, $script:WallStyle, $blur, [double]$Cfg.GlassSat, $tint)
        $script:GlassMode = 'frosted'
        if (-not $res -or -not $res.Pixels -or $res.Width -lt 2) { return $false }
        $ow = [int]$res.Width; $oh = [int]$res.Height
        $pixelFormat = [System.Windows.Media.PixelFormats]::Bgra32
        $wb = New-Object System.Windows.Media.Imaging.WriteableBitmap -ArgumentList $ow, $oh, 96.0, 96.0, $pixelFormat, $null
        $rect = New-Object System.Windows.Int32Rect -ArgumentList 0, 0, $ow, $oh
        $stride = $ow * 4
        $wb.WritePixels($rect, $res.Pixels, $stride, 0)
        $brush = New-Object System.Windows.Media.ImageBrush($wb)
        $brush.Stretch = [System.Windows.Media.Stretch]::Fill
        $Ui.BgLayer.Background = $brush
        $script:GlassLum = [double]$res.Luminance
        $script:GlassOk = $true
        return $true
    } catch {
        $script:GlassFail = $_.Exception.Message
        $script:GlassOk = $false
        $Ui.BgLayer.Background = $script:SolidBackground
        return $false
    }
}

# 窗口移动 / 缩放后需要重新抓一块；防抖避免拖动过程反复计算
$script:GlassTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:GlassTimer.Interval = [TimeSpan]::FromMilliseconds(80)
$script:GlassTimer.Add_Tick({
    $script:GlassTimer.Stop()
    try { Update-Glass | Out-Null } catch { }
})

function Request-Glass {
    if ([string]$Cfg.Theme -ne 'glass') { return }
    $script:GlassTimer.Stop()
    $script:GlassTimer.Start()
}

# 透明度只改 WPF 合成层的 Opacity，不重算像素，所以拖滑块很轻
function Apply-Opacity {
    $bgT = [double]$Cfg.BgOpacity / 100.0            # 0 = 不透明，1 = 纯透明
    $txT = [double]$Cfg.TextOpacity / 100.0
    $Ui.BgLayer.Opacity = [math]::Round(1.0 - $bgT, 3)
    $Ui.Content.Opacity = [math]::Round(1.0 - $txT, 3)
    $Ui.BgOpacityValue.Text = ('{0}%' -f [int]$Cfg.BgOpacity)
    $Ui.TextOpacityValue.Text = ('{0}%' -f [int]$Cfg.TextOpacity)
}

# 滑块拖动：Value 变化即生效；松手才写盘，避免疯狂 IO
$script:OpacitySaveTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:OpacitySaveTimer.Interval = [TimeSpan]::FromMilliseconds(500)
$script:OpacitySaveTimer.Add_Tick({
    $script:OpacitySaveTimer.Stop()
    Write-Config $Cfg
})

# 初始化赋值时不要触发写盘
$script:SuppressOpacityEvent = $true

$Ui.BgSlider.Add_ValueChanged({
    if ($script:SuppressOpacityEvent) { return }
    $Cfg.BgOpacity = [int][math]::Round([double]$Ui.BgSlider.Value)
    Apply-Opacity
    $script:OpacitySaveTimer.Stop()
    $script:OpacitySaveTimer.Start()
})
$Ui.TextSlider.Add_ValueChanged({
    if ($script:SuppressOpacityEvent) { return }
    $Cfg.TextOpacity = [int][math]::Round([double]$Ui.TextSlider.Value)
    Apply-Opacity
    $script:OpacitySaveTimer.Stop()
    $script:OpacitySaveTimer.Start()
})

# 把配置值灌进滑块（此时事件被抑制）
function Sync-OpacityControls {
    $script:SuppressOpacityEvent = $true
    $Ui.BgSlider.Value = [double]$Cfg.BgOpacity
    $Ui.TextSlider.Value = [double]$Cfg.TextOpacity
    Apply-Opacity
    $script:SuppressOpacityEvent = $false
}

$script:WallInfo = Load-WallpaperPixels
$script:WallStyle = [int]$script:WallInfo.Style
$script:ScreenSize = @([System.Windows.SystemParameters]::PrimaryScreenWidth, [System.Windows.SystemParameters]::PrimaryScreenHeight)
$script:GlassLum = -1
$script:GlassOk = $false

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
$script:State = [ordered]@{ Fish = 0; Fired = $false }

# 下班彩蛋文案（临时显示 8 秒后自动收起，不占常驻空间）
$CelebrateLines = @(
    '🎉 下班！工作明天继续，人生现在开机。',
    '🏃 到点就走，是对明天最基本的尊重。',
    '🌙 电脑一关，与工作无关。',
    '🍜 今天的砖搬完了，剩下的明天再烫。'
)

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

    $weekdayNames = @('周日', '周一', '周二', '周三', '周四', '周五', '周六')
    $weekKind = ''
    $modeLabel = Get-ScheduleLabel $s
    if ($modeLabel) { $weekKind = ' · ' + $modeLabel }
    $Ui.SubStatus.Text = ('{0} {1:MM-dd} · 班次 {2}-{3}{4}' -f `
        $weekdayNames[[int]$now.DayOfWeek], $now, ([string]$Cfg.WorkStart), ([string]$Cfg.WorkEnd), $weekKind)
    # 精简后不再显示表情与状态行，改为悬浮提示
    $Ui.Card.ToolTip = ('{0} {1} · 到手月薪按 {2} 个工作日折算 · 每天 ¥{3:N2} · 每小时 ¥{4:N2} · 每秒 ¥{5:N4}' -f `
        $PhaseFace[$phase], $PhaseText[$phase], $s.MonthWorkdays, $s.DailyRate, $s.HourlyRate, $s.PerSec)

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
    if ($script:ScheduleMode -eq 'alternating') { $kindNote = if ($s.IsBigWeek) { '大周 ' } else { '小周 ' } }
    $Ui.WeekText.Text = ('本周进度 {0:N1}%（{1}{2} 个工作日）{3}' -f $s.WeekPct, $kindNote, $s.WeekDays, $tail)
    if ($script:Alternating -and $s.NextWeekInfo) {
        $Ui.WeekText.Text = ('{0} · 下周{1} {2} 个工作日' -f $Ui.WeekText.Text, $(if ($s.NextWeekInfo.IsBig) { '大周' } else { '小周' }), $s.NextWeekInfo.Days)
    }

    # 下班瞬间的庆祝（一次性显示，几秒后自动收起）
    if ($s.IsWorkday -and -not $script:State.Fired -and $s.Overtime -gt 0 -and $s.Overtime -lt 120) {
        $script:State.Fired = $true
        Show-Celebrate '🎉 下班！工作明天继续，人生现在开机。'
        try { [System.Media.SystemSounds]::Exclamation.Play() } catch { }
    }
}

function Show-Celebrate([string]$text) {
    $Ui.Celebrate.Text = $text
    $Ui.CelebrateBox.Visibility = [System.Windows.Visibility]::Visible
    $Window.UpdateLayout()
    Bounce $Ui.Pct
    if (-not $script:CelebrateTimer) {
        $script:CelebrateTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:CelebrateTimer.Interval = [TimeSpan]::FromSeconds(8)
        $script:CelebrateTimer.Add_Tick({
            $script:CelebrateTimer.Stop()
            $Ui.CelebrateBox.Visibility = [System.Windows.Visibility]::Collapsed
            $Window.UpdateLayout()
        })
    }
    $script:CelebrateTimer.Stop()
    $script:CelebrateTimer.Start()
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
        { $_ -like 'sched:*' } {
            $mode = ($action -replace 'sched:', '')
            if ($mode -in @('double', 'single', 'alternating', 'custom')) {
                $Cfg.Schedule = $mode
                Initialize-Schedule
                Write-Config $Cfg
                Add-Ticks
                Update-Ui
            }
        }
        'topmost' { $Window.Topmost = -not [bool]$Window.Topmost; $Cfg.Topmost = $Window.Topmost; Write-Config $Cfg }
        'compact' {
            $Cfg.Compact = -not [bool]$Cfg.Compact
            Apply-Compact
            Write-Config $Cfg
        }
        'frostedflip' {
            $Cfg.GlassFrosted = -not [bool]$Cfg.GlassFrosted
            Write-Config $Cfg
            Update-Glass | Out-Null
        }
        'opacitypanel' {
            if ($Ui.OpacityPanel.Visibility -eq [System.Windows.Visibility]::Visible) {
                $Ui.OpacityPanel.Visibility = [System.Windows.Visibility]::Collapsed
            } else {
                $Ui.BgSlider.Value = [double]$Cfg.BgOpacity
                $Ui.TextSlider.Value = [double]$Cfg.TextOpacity
                $Ui.OpacityPanel.Visibility = [System.Windows.Visibility]::Visible
            }
            $Window.UpdateLayout()
            Request-Glass
        }
        'opacityreset' {
            $Cfg.BgOpacity = 60; $Cfg.TextOpacity = 0
            $Ui.BgSlider.Value = 60; $Ui.TextSlider.Value = 0
            Apply-Opacity
            Write-Config $Cfg
        }
        'themeflip' {
            $Cfg.Theme = if ([string]$Cfg.Theme -eq 'glass') { 'solid' } else { 'glass' }
            Write-Config $Cfg
            if ([string]$Cfg.Theme -eq 'solid') { $Ui.BgLayer.Background = $script:SolidBackground }
            else { Update-Glass | Out-Null }
            $Window.UpdateLayout()
        }
        'celebrate' { Show-Celebrate (Get-Random -InputObject @($CelebrateLines)) }
        'settings' { Open-Settings }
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

# ---------------------------------------------------------------- 设置窗口
# 可视化编辑时间 / 排班 / 薪资，避免新手手改 JSON
[xml]$SettingsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="上班进度条 · 设置" Width="420" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" ShowInTaskbar="False" UseLayoutRounding="True"
        TextOptions.TextFormattingMode="Display">
  <Border CornerRadius="16" Margin="12" Background="#F2151B2E" BorderBrush="#4DFFFFFF" BorderThickness="1">
    <Border.Effect>
      <DropShadowEffect BlurRadius="24" ShadowDepth="6" Opacity="0.55" Color="#FF000000"/>
    </Border.Effect>
    <StackPanel Margin="20,16,20,18">
      <Grid>
        <TextBlock Text="设置" Foreground="#FFFFFFFF" FontSize="16" FontWeight="SemiBold"
                   FontFamily="Microsoft YaHei UI" VerticalAlignment="Center"/>
        <Button Name="SettingsClose" Content="✕" Width="26" Height="26" FontSize="12"
                HorizontalAlignment="Right" Foreground="#FF9FB0D0" Background="Transparent"
                BorderThickness="0" Cursor="Hand" ToolTip="关闭（不保存）"/>
      </Grid>

      <TextBlock Text="上下班与午休" Foreground="#FF7E8FB5" FontSize="11" Margin="0,14,0,6"
                 FontFamily="Microsoft YaHei UI"/>
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/><ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" Margin="0,0,8,0">
          <TextBlock Text="上班" Foreground="#FF8FA0C4" FontSize="10.5" FontFamily="Microsoft YaHei UI"/>
          <TextBox Name="SetWorkStart" Margin="0,4,0,0" Padding="8,5" FontSize="13" FontFamily="Consolas"
                   Background="#33000000" Foreground="#FFFFFFFF" BorderBrush="#3DFFFFFF" BorderThickness="1"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Margin="8,0,0,0">
          <TextBlock Text="下班" Foreground="#FF8FA0C4" FontSize="10.5" FontFamily="Microsoft YaHei UI"/>
          <TextBox Name="SetWorkEnd" Margin="0,4,0,0" Padding="8,5" FontSize="13" FontFamily="Consolas"
                   Background="#33000000" Foreground="#FFFFFFFF" BorderBrush="#3DFFFFFF" BorderThickness="1"/>
        </StackPanel>
      </Grid>
      <Grid Margin="0,10,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/><ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" Margin="0,0,8,0">
          <TextBlock Text="午休开始" Foreground="#FF8FA0C4" FontSize="10.5" FontFamily="Microsoft YaHei UI"/>
          <TextBox Name="SetLunchStart" Margin="0,4,0,0" Padding="8,5" FontSize="13" FontFamily="Consolas"
                   Background="#33000000" Foreground="#FFFFFFFF" BorderBrush="#3DFFFFFF" BorderThickness="1"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Margin="8,0,0,0">
          <TextBlock Text="午休结束" Foreground="#FF8FA0C4" FontSize="10.5" FontFamily="Microsoft YaHei UI"/>
          <TextBox Name="SetLunchEnd" Margin="0,4,0,0" Padding="8,5" FontSize="13" FontFamily="Consolas"
                   Background="#33000000" Foreground="#FFFFFFFF" BorderBrush="#3DFFFFFF" BorderThickness="1"/>
        </StackPanel>
      </Grid>

      <TextBlock Text="排班" Foreground="#FF7E8FB5" FontSize="11" Margin="0,16,0,6"
                 FontFamily="Microsoft YaHei UI"/>
      <ComboBox Name="SetSchedule" Height="30" FontSize="13" FontFamily="Microsoft YaHei UI">
        <ComboBoxItem Content="双休（周一到周五）" Tag="double"/>
        <ComboBoxItem Content="单休（只休周日）" Tag="single"/>
        <ComboBoxItem Content="大小周交替" Tag="alternating"/>
        <ComboBoxItem Content="自定义" Tag="custom"/>
      </ComboBox>

      <StackPanel Name="CustomDaysBox" Margin="0,10,0,0" Visibility="Collapsed">
        <TextBlock Text="上班日（勾选）" Foreground="#FF8FA0C4" FontSize="10.5" FontFamily="Microsoft YaHei UI"/>
        <WrapPanel Margin="0,6,0,0">
          <CheckBox Name="Day1" Content="一" Margin="0,0,12,0" Foreground="#FFDCE6FA" FontFamily="Microsoft YaHei UI"/>
          <CheckBox Name="Day2" Content="二" Margin="0,0,12,0" Foreground="#FFDCE6FA" FontFamily="Microsoft YaHei UI"/>
          <CheckBox Name="Day3" Content="三" Margin="0,0,12,0" Foreground="#FFDCE6FA" FontFamily="Microsoft YaHei UI"/>
          <CheckBox Name="Day4" Content="四" Margin="0,0,12,0" Foreground="#FFDCE6FA" FontFamily="Microsoft YaHei UI"/>
          <CheckBox Name="Day5" Content="五" Margin="0,0,12,0" Foreground="#FFDCE6FA" FontFamily="Microsoft YaHei UI"/>
          <CheckBox Name="Day6" Content="六" Margin="0,0,12,0" Foreground="#FFDCE6FA" FontFamily="Microsoft YaHei UI"/>
          <CheckBox Name="Day7" Content="日" Foreground="#FFDCE6FA" FontFamily="Microsoft YaHei UI"/>
        </WrapPanel>
      </StackPanel>

      <TextBlock Text="薪资" Foreground="#FF7E8FB5" FontSize="11" Margin="0,16,0,6"
                 FontFamily="Microsoft YaHei UI"/>
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/><ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" Margin="0,0,8,0">
          <TextBlock Text="月薪（元）" Foreground="#FF8FA0C4" FontSize="10.5" FontFamily="Microsoft YaHei UI"/>
          <TextBox Name="SetSalary" Margin="0,4,0,0" Padding="8,5" FontSize="13" FontFamily="Consolas"
                   Background="#33000000" Foreground="#FFFFFFFF" BorderBrush="#3DFFFFFF" BorderThickness="1"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Margin="8,0,0,0">
          <TextBlock Text="加班几小时后变脸" Foreground="#FF8FA0C4" FontSize="10.5" FontFamily="Microsoft YaHei UI"/>
          <TextBox Name="SetOvertime" Margin="0,4,0,0" Padding="8,5" FontSize="13" FontFamily="Consolas"
                   Background="#33000000" Foreground="#FFFFFFFF" BorderBrush="#3DFFFFFF" BorderThickness="1"/>
        </StackPanel>
      </Grid>

      <TextBlock Name="SettingsError" Text="" Foreground="#FFFF8A8A" FontSize="11" Margin="0,10,0,0"
                 TextWrapping="Wrap" FontFamily="Microsoft YaHei UI" Visibility="Collapsed"/>

      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
        <Button Name="SettingsCancel" Content="取消" Width="76" Height="30" Margin="0,0,10,0"
                Background="#22FFFFFF" Foreground="#FFDCE6FA" BorderThickness="0"
                FontFamily="Microsoft YaHei UI" Cursor="Hand"/>
        <Button Name="SettingsSave" Content="保存" Width="76" Height="30"
                Background="#FF3D8BFF" Foreground="#FFFFFFFF" BorderThickness="0"
                FontFamily="Microsoft YaHei UI" FontWeight="SemiBold" Cursor="Hand"/>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
'@

$script:SettingsWindow = $null

# 校验并应用设置。纯逻辑，便于自测；返回 $null 表示成功，否则返回错误文案
function Set-SettingsFromValues($workStart, $workEnd, $lunchStart, $lunchEnd, $salary, $overtime, $modeTag, $customDays) {
    $times = @{}
    foreach ($pair in @(@('WorkStart', $workStart), @('WorkEnd', $workEnd),
                        @('LunchStart', $lunchStart), @('LunchEnd', $lunchEnd))) {
        $txt = [string]$pair[1]
        $m = [regex]::Match($txt, '^\s*(\d{1,2})\s*[:：]\s*(\d{1,2})\s*$')
        if (-not $m.Success) { return "时间格式应为 HH:mm，例如 09:00（当前：$txt）" }
        $h = [int]$m.Groups[1].Value; $mi = [int]$m.Groups[2].Value
        if ($h -gt 23 -or $mi -gt 59) { return "时间超出范围：$txt" }
        $times[$pair[0]] = ('{0:d2}:{1:d2}' -f $h, $mi)
    }
    $toMin = { param($t) $p = $t -split ':'; [int]$p[0] * 60 + [int]$p[1] }
    $ws = & $toMin $times.WorkStart; $we = & $toMin $times.WorkEnd
    $ls = & $toMin $times.LunchStart; $le = & $toMin $times.LunchEnd
    if ($we -le $ws) { return '下班时间必须晚于上班时间' }
    if ($ls -lt $ws -or $le -gt $we) { return '午休必须落在上下班区间内' }
    if ($le -le $ls) { return '午休结束必须晚于午休开始' }

    $sal = 0.0
    if (-not [double]::TryParse([string]$salary, [ref]$sal) -or $sal -le 0) { return '月薪必须是大于 0 的数字' }
    $ot = 0
    if (-not [int]::TryParse([string]$overtime, [ref]$ot) -or $ot -lt 0) { return '加班阈值必须是非负整数' }
    if ($modeTag -notin @('double', 'single', 'alternating', 'custom')) { return '排班模式无效' }
    $days = @($customDays | Where-Object { $_ -ge 1 -and $_ -le 7 } | ForEach-Object { [int]$_ })
    if ($modeTag -eq 'custom' -and $days.Count -eq 0) { return '自定义排班至少要选一天' }

    $Cfg.WorkStart = $times.WorkStart
    $Cfg.WorkEnd = $times.WorkEnd
    $Cfg.LunchStart = $times.LunchStart
    $Cfg.LunchEnd = $times.LunchEnd
    $Cfg.Salary = $sal
    $Cfg.OvertimeWarn = $ot
    $Cfg.Schedule = $modeTag
    if ($days.Count -gt 0) { $Cfg.CustomDays = $days }
    Initialize-Schedule
    Write-Config $Cfg
    return $null
}

function Open-Settings {
    if ($script:SettingsWindow) {
        $script:SettingsWindow.Activate()
        return
    }
    $w = [System.Windows.Markup.XamlReader]::Parse($SettingsXaml.OuterXml)
    $ns = [System.Windows.NameScope]::GetNameScope($w)
    $el = @{}
    foreach ($n in @('SettingsClose','SettingsCancel','SettingsSave','SetWorkStart','SetWorkEnd',
                     'SetLunchStart','SetLunchEnd','SetSchedule','CustomDaysBox',
                     'Day1','Day2','Day3','Day4','Day5','Day6','Day7',
                     'SetSalary','SetOvertime','SettingsError')) {
        $el[$n] = $ns.FindName($n)
    }
    # 填充当前值
    $el.SetWorkStart.Text = [string]$Cfg.WorkStart
    $el.SetWorkEnd.Text = [string]$Cfg.WorkEnd
    $el.SetLunchStart.Text = [string]$Cfg.LunchStart
    $el.SetLunchEnd.Text = [string]$Cfg.LunchEnd
    $el.SetSalary.Text = [string]$Cfg.Salary
    $el.SetOvertime.Text = [string]$Cfg.OvertimeWarn
    $modeIndex = switch ($script:ScheduleMode) { 'double' {0} 'single' {1} 'alternating' {2} 'custom' {3} default {0} }
    $el.SetSchedule.SelectedIndex = $modeIndex
    $customList = @($Cfg.CustomDays | ForEach-Object { [int]$_ })
    for ($i = 1; $i -le 7; $i++) {
        $el["Day$i"].IsChecked = ($customList -contains $i)
    }
    $el.CustomDaysBox.Visibility = if ($script:ScheduleMode -eq 'custom') {
        [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }

    $el.SetSchedule.Add_SelectionChanged({
        $el.CustomDaysBox.Visibility = if ($el.SetSchedule.SelectedIndex -eq 3) {
            [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
        $w.UpdateLayout()
    })

    # 窗口跟随主窗口，避免跑到屏幕外
    $w.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen
    $w.Topmost = $true
    $w.Add_MouseLeftButtonDown({ try { $w.DragMove() } catch { } })

    $close = { $script:SettingsWindow = $null; $w.Close() }
    $el.SettingsClose.Add_Click($close)
    $el.SettingsCancel.Add_Click($close)

    $el.SettingsSave.Add_Click({
        $custom = @()
        for ($i = 1; $i -le 7; $i++) { if ($el["Day$i"].IsChecked) { $custom += $i } }
        $modeTag = [string]($el.SetSchedule.SelectedItem).Tag
        $err = Set-SettingsFromValues $el.SetWorkStart.Text $el.SetWorkEnd.Text `
            $el.SetLunchStart.Text $el.SetLunchEnd.Text `
            $el.SetSalary.Text $el.SetOvertime.Text $modeTag $custom
        if ($err) {
            $el.SettingsError.Text = $err
            $el.SettingsError.Visibility = [System.Windows.Visibility]::Visible
            $w.UpdateLayout()
            return
        }
        $el.SettingsError.Visibility = [System.Windows.Visibility]::Collapsed
        Add-Ticks
        Update-Ui
        Request-Glass
        $script:SettingsWindow = $null
        $w.Close()
    })

    $w.Add_Closed({ $script:SettingsWindow = $null })
    $script:SettingsWindow = $w
    $w.ShowDialog() | Out-Null
}

$Window.Add_MouseRightButtonDown({
    $menu = New-Object System.Windows.Controls.ContextMenu
    $entries = @()
    if ($Window.Topmost) { $entries += , @('取消置顶', 'topmost') } else { $entries += , @('保持置顶', 'topmost') }
    if ($Cfg.Compact) { $entries += , @('详细模式', 'compact') } else { $entries += , @('极简模式（只留进度条）', 'compact') }
    $modeNames = @{ double = '双休'; single = '单休'; alternating = '大小周'; custom = '自定义' }
    $modeLabel = '排班：' + $modeNames[$script:ScheduleMode]
    $entries += , @($modeLabel, 'submenu:schedule')
    $themeLabel = if ([string]$Cfg.Theme -eq 'glass') { '换成实色面板' } else { '换成毛玻璃' }
    $entries += , @($themeLabel, 'themeflip')
    if ([string]$Cfg.Theme -eq 'glass') {
        $frostedLabel = if ([bool]$Cfg.GlassFrosted) { '关闭磨砂（清晰玻璃）' } else { '开启磨砂' }
        $entries += , @($frostedLabel, 'frostedflip')
    }
    $panelLabel = if ($Ui.OpacityPanel.Visibility -eq [System.Windows.Visibility]::Visible) { '收起透明度面板' } else { '透明度面板（滑杆调节）' }
    $entries += , @($panelLabel, 'opacitypanel')
    $entries += , @('透明度恢复默认', 'opacityreset')
    $entries += , @('看一次下班彩蛋', 'celebrate')
    $entries += , @('设置（时间 / 排班 / 薪资）', 'settings')
    $entries += , @('打开配置文件', 'edit')
    $entries += , @('回到右下角', 'reset')
    $entries += , @('退出', 'quit')
    foreach ($e in $entries) {
        $mi = New-Object System.Windows.Controls.MenuItem
        $mi.Header = $e[0]
        if ($e[1] -eq 'submenu:schedule') {
            $mi.Tag = $null
            foreach ($m in @('double', 'single', 'alternating', 'custom')) {
                $sub = New-Object System.Windows.Controls.MenuItem
                $sub.Header = $modeNames[$m]
                $sub.Tag = ('sched:' + $m)
                $sub.IsChecked = ($script:ScheduleMode -eq $m)
                $sub.Add_Click({ Invoke-Menu $args[0].Tag })
                $mi.Items.Add($sub) | Out-Null
            }
            $mi.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
            $flip = New-Object System.Windows.Controls.MenuItem
            $flip.Header = '大小周：翻转本周相位'
            $flip.Tag = 'weekflip'
            $flip.Add_Click({ Invoke-Menu $args[0].Tag })
            $mi.Items.Add($flip) | Out-Null
        } else {
            $mi.Tag = $e[1]
            $mi.Add_Click({ Invoke-Menu $args[0].Tag })
        }
        $menu.Items.Add($mi) | Out-Null
    }
    $menu.PlacementTarget = $Window
    # 供 -Test 校验菜单结构；无界面模式不真的弹出
    $script:LastMenu = $menu
    if (-not $script:Headless) { $menu.IsOpen = $true }
})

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
    # 首次上玻璃：此时才有 ActualWidth 与屏幕坐标
    Update-Glass | Out-Null
    if (-not $script:GlassOk -and $script:GlassFail) { Write-Host ("毛玻璃不可用，已回退实色面板：" + $script:GlassFail) }
})

$Window.Add_LocationChanged({ Request-Glass })
$Window.Add_SizeChanged({ Request-Glass })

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
$Window.Topmost = [bool]$Cfg.Topmost
foreach ($b in @($Ui.CloseBtn, $Ui.PinBtn)) {
    $b.Background = [System.Windows.Media.Brushes]::Transparent
    $b.BorderThickness = New-Object System.Windows.Thickness -ArgumentList 0
}
Apply-Compact
Sync-OpacityControls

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

function Invoke-SelfTest {
    $Window.Show() | Out-Null
    $Window.UpdateLayout()
    $steps = @('compact', 'compact', 'topmost', 'topmost', 'celebrate', 'themeflip', 'themeflip',
               'frostedflip', 'frostedflip', 'opacitypanel', 'opacitypanel', 'opacityreset', 'reset')
    # 滑块：透明度只改合成层，不重算像素
    $Ui.BgSlider.Value = 90
    Write-Host ('SLIDER bg=90 -> BgLayer.Opacity={0} cfg.BgOpacity={1}' -f $Ui.BgLayer.Opacity, $Cfg.BgOpacity)
    $Ui.TextSlider.Value = 40
    Write-Host ('SLIDER text=40 -> Content.Opacity={0} cfg.TextOpacity={1}' -f $Ui.Content.Opacity, $Cfg.TextOpacity)
    $Ui.BgSlider.Value = 0
    Write-Host ('SLIDER bg=0 -> BgLayer.Opacity={0}（应为 1，完全不透明）' -f $Ui.BgLayer.Opacity)
    Invoke-Menu 'frostedflip'
    Write-Host ('FROSTED off -> cfg.GlassFrosted={0}' -f $Cfg.GlassFrosted)
    Invoke-Menu 'frostedflip'
    Write-Host ('FROSTED on  -> cfg.GlassFrosted={0}' -f $Cfg.GlassFrosted)
    # 排班模式：逐个切换并校验工作日判定是否符合预期
    $origMode = [string]$Cfg.Schedule
    try {
        # 2026-12-07 是周一，12-12 是周六
        $mon = [datetime]'2026-12-07'
        $sat = [datetime]'2026-12-12'
        $sun = [datetime]'2026-12-13'
        Invoke-Menu 'sched:double'
        if (-not (Is-Workday $mon) -or (Is-Workday $sat)) { Write-Host 'MENU FAIL sched:double' }
        else { Write-Host 'MENU OK   sched:double（周一上班 / 周六休息）' }
        Invoke-Menu 'sched:single'
        if (-not (Is-Workday $sat) -or (Is-Workday $sun)) { Write-Host 'MENU FAIL sched:single' }
        else { Write-Host 'MENU OK   sched:single（周六上班 / 周日休息）' }
        Invoke-Menu 'sched:custom'
        $cfgCustom = @($Cfg.CustomDays | ForEach-Object { [int]$_ })
        if ($cfgCustom.Count -eq 0) { Write-Host 'MENU FAIL sched:custom :: CustomDays 为空' }
        else { Write-Host ('MENU OK   sched:custom（自定义 {0} 天）' -f $cfgCustom.Count) }
        Invoke-Menu 'sched:alternating'
        $beforeBig = Test-BigWeek (Get-Now)
        Invoke-Menu 'weekflip'
        if ((Test-BigWeek (Get-Now)) -eq $beforeBig) { Write-Host 'MENU FAIL weekflip :: 相位未翻转' }
        else { Write-Host 'MENU OK   weekflip（大小周相位翻转）' }
        Invoke-Menu 'weekflip'
        if ((Test-BigWeek (Get-Now)) -ne $beforeBig) { Write-Host 'MENU FAIL weekflip :: 未能翻回' }
        else { Write-Host 'MENU OK   weekflip（翻回原相位）' }
        Invoke-Menu ('sched:' + $origMode)
        Write-Host ('SCHED restored -> {0}' -f $Cfg.Schedule)
    } catch { Write-Host ('MENU FAIL sched :: ' + $_.Exception.Message) }
    $savedAnchor = ([string]$Cfg.BigWeekMonday)
    Write-Host ('CONFIG UNCHANGED :: BigWeekMonday={0}' -f $savedAnchor)
    foreach ($s in $steps) {
        try { Invoke-Menu $s; Write-Host ("MENU OK   {0}" -f $s) }
        catch { Write-Host ("MENU FAIL {0} :: {1}" -f $s, $_.Exception.Message) }
    }
    $handlers = @('Pct')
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
    # 设置窗口的输入校验：非法值必须被拒，合法值必须写回
    $origCfg = @{ WorkStart=$Cfg.WorkStart; WorkEnd=$Cfg.WorkEnd; Salary=$Cfg.Salary; Schedule=$Cfg.Schedule }
    $cases = @(
        @{ L='合法输入';        Exp=$false; Args=@('09:00','18:00','12:00','13:30','8000','2','double',@()) }
        @{ L='全角冒号';        Exp=$false; Args=@('09：00','18:00','12:00','13:30','8000','2','double',@()) }
        @{ L='时间格式错';      Exp=$true;  Args=@('9点','18:00','12:00','13:30','8000','2','double',@()) }
        @{ L='小时越界';        Exp=$true;  Args=@('25:00','18:00','12:00','13:30','8000','2','double',@()) }
        @{ L='下班早于上班';    Exp=$true;  Args=@('18:00','09:00','12:00','13:30','8000','2','double',@()) }
        @{ L='午休越界';        Exp=$true;  Args=@('09:00','18:00','12:00','19:00','8000','2','double',@()) }
        @{ L='薪资非数字';      Exp=$true;  Args=@('09:00','18:00','12:00','13:30','abc','2','double',@()) }
        @{ L='自定义空选';      Exp=$true;  Args=@('09:00','18:00','12:00','13:30','8000','2','custom',@()) }
        @{ L='自定义 1/3/5';    Exp=$false; Args=@('09:00','18:00','12:00','13:30','8000','2','custom',@(1,3,5)) }
    )
    $cfgFails = 0
    foreach ($c in $cases) {
        $r = Set-SettingsFromValues -workStart $c.Args[0] -workEnd $c.Args[1] -lunchStart $c.Args[2] `
             -lunchEnd $c.Args[3] -salary $c.Args[4] -overtime $c.Args[5] `
             -modeTag $c.Args[6] -customDays $c.Args[7]
        $got = [bool]$r
        if ($got -ne $c.Exp) { Write-Host ("SETTINGS FAIL :: {0} -> '{1}'" -f $c.L, $r); $cfgFails++ }
    }
    if ($cfgFails -eq 0) { Write-Host ('SETTINGS OK :: {0} 个校验用例全过' -f $cases.Count) }
    # 还原配置，避免自测污染
    $Cfg.WorkStart = $origCfg.WorkStart; $Cfg.WorkEnd = $origCfg.WorkEnd
    $Cfg.Salary = $origCfg.Salary; $Cfg.Schedule = $origCfg.Schedule
    Initialize-Schedule
    # 右键菜单构建：验证透明度面板项与磨砂项真的能生成
    try {
        $ev = [System.Windows.UIElement]::MouseRightButtonDownEvent
        $device = [System.Windows.Input.Mouse]::PrimaryDevice
        $mbArgs = New-Object System.Windows.Input.MouseButtonEventArgs($device, 1, [System.Windows.Input.MouseButton]::Right)
        $mbArgs.RoutedEvent = $ev
        $mbArgs.Source = $Ui.Card
        $Window.RaiseEvent($mbArgs)
        $built = $script:LastMenu
        if (-not $built) { Write-Host 'MENU BUILD FAIL :: 未生成 ContextMenu' }
        else {
            $names = @()
            foreach ($it in $built.Items) { $names += [string]$it.Header }
            Write-Host ('MENU BUILD OK :: ' + ($names -join ' | '))
            $tags = @()
            foreach ($it in $built.Items) { $tags += [string]$it.Tag }
            $need = @('opacitypanel', 'opacityreset', 'frostedflip', 'themeflip')
            $missing = $need | Where-Object { $tags -notcontains $_ }
            if ($missing) { Write-Host ('  MENU BUILD FAIL :: 缺少动作 ' + ($missing -join ',')) }
            else { Write-Host '  MENU BUILD OK :: 透明度面板 / 恢复默认 / 磨砂 / 主题 四项俱在' }
            # 排班子菜单：应有 4 个模式 + 1 个分隔符 + 1 个翻转项
            $sched = $built.Items | Where-Object { [string]$_.Header -like '排班：*' } | Select-Object -First 1
            if (-not $sched) { Write-Host '  MENU BUILD FAIL :: 没有排班子菜单' }
            else {
                $modeItems = @($sched.Items | Where-Object { $_.Tag -like 'sched:*' })
                if ($modeItems.Count -ne 4) { Write-Host ('  MENU BUILD FAIL :: 模式项 {0} 个，应为 4' -f $modeItems.Count) }
                else { Write-Host ('  MENU BUILD OK :: 排班 4 模式（{0}）' -f (($modeItems | ForEach-Object { $_.Header }) -join ' / ')) }
            }
            # 面板项不应再有子菜单（旧的透明度子菜单已废弃）
            $op = $built.Items | Where-Object { [string]$_.Tag -eq 'opacitypanel' } | Select-Object -First 1
            if ($op -and $op.Items.Count -gt 0) { Write-Host '  MENU BUILD FAIL :: opacitypanel 仍有子菜单' }
        }
    } catch { Write-Host ('MENU BUILD FAIL :: ' + $_.Exception.Message) }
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
        Update-Ui
        Add-Ticks
        $Window.UpdateLayout()
        Update-Glass | Out-Null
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
    Update-Glass | Out-Null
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
        # 玻璃诊断：clear = 真透明（可看穿下层窗口）；frosted = 磨砂；solid = 实色
        Write-Host ('GLASS mode={0} ok={1} bgOpacity={2}% textOpacity={3}% BgLayer.Opacity={4} Content.Opacity={5} fail={6}' -f `
            $script:GlassMode, $script:GlassOk, $Cfg.BgOpacity, $Cfg.TextOpacity, `
            $Ui.BgLayer.Opacity, $Ui.Content.Opacity, $script:GlassFail)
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
