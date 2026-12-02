# 鲸鱼娘桌面浮窗：真正的精灵动画本体（Windows PowerShell 5.1 + WPF）。
#
# 与宿主（DSH 的 pet 插件宿主半区）用行式 JSON 协议通信：
#   stdin  <- {"type":"state","phaseKey","phase","line","session","title","notice",
#              "affinity","level"}
#           {"type":"notice","text"} / {"type":"quit"}
#   stdout -> {"type":"ready"} / {"type":"prompt","text"} / {"type":"quit"}
#             {"type":"log","message"} / {"type":"error","message"}
#
# 没有宿主管道时（独立启动）从 -StatePath 指向的 state.json 轮询进度，仍会动；
# 只有对话需要宿主（重启 DSH Desktop 后可用）。
#
# 动画：whale-anim.json 给出 9 条轨道的行号/帧数/每帧时长与每个相位的轨道序列。
# 台词：-LinesPath 指向的词库（由 tools\build-whale-assets.mjs 从宠物插件自己的
# 文案池导出）。词库缺失/解析失败只是不说话，窗口照常显示。
param(
  [string]$SpritePath = '',
  [string]$AnimPath = '',
  [string]$AvatarPath = '',
  [string]$LinesPath = '',
  [string]$PositionPath = '',
  [string]$StatePath = '',
  [int]$HostPid = 0,
  # Force standalone mode (ignore an inherited stdin pipe): used for previews and
  # manual launches, where the parent's stdin is not this window's host.
  [switch]$Standalone,
  # Scripted self-check (tools\test-window.ps1): own mutex, own timings, and a
  # synthetic click sequence so the reaction path is exercised without a mouse.
  [switch]$SelfCheck
)

$ErrorActionPreference = 'Stop'

# --- 路径：默认都相对脚本自己，便于任意目录启动 ---
if ($SpritePath -eq '')   { $SpritePath   = Join-Path $PSScriptRoot 'float-pet-sheet.png' }
if ($AnimPath -eq '')     { $AnimPath     = Join-Path $PSScriptRoot 'float-pet-anim.json' }
if ($AvatarPath -eq '')   { $AvatarPath   = Join-Path $PSScriptRoot 'float-pet-avatar.png' }
if ($LinesPath -eq '')    { $LinesPath    = Join-Path $PSScriptRoot 'float-pet-lines.json' }
if ($PositionPath -eq '') { $PositionPath = Join-Path $env:USERPROFILE '.dsh\float-pet\position.json' }
if ($StatePath -eq '')    { $StatePath    = Join-Path $env:USERPROFILE '.dsh\float-pet\state.json' }


# --- 编码：node 用 UTF-8 读写管道，PS 5.1 默认走 OEM 代码页 ---
$utf8 = New-Object System.Text.UTF8Encoding($false)
try { [Console]::InputEncoding = $utf8 } catch { }
try { [Console]::OutputEncoding = $utf8 } catch { }

$hasHostPipe = $false
try { $hasHostPipe = [Console]::IsInputRedirected } catch { $hasHostPipe = $false }
if ($Standalone) { $hasHostPipe = $false }

$out = [Console]::Out
function Send-Line([string]$json) {
  if (-not $hasHostPipe) { return }
  try { $out.WriteLine($json); $out.Flush() } catch { }
}
# 独立预览没有宿主管道，日志只能落盘，否则出问题完全没法查。
$script:windowLogPath = ''
if (-not $hasHostPipe -and $StatePath -ne '') {
  try { $script:windowLogPath = Join-Path (Split-Path -Parent $StatePath) 'float-pet-window.log' } catch { $script:windowLogPath = '' }
}
function Send-Log([string]$message) {
  if ($hasHostPipe) {
    Send-Line (@{ type = 'log'; message = $message } | ConvertTo-Json -Compress)
    return
  }
  if ($script:windowLogPath -eq '') { return }
  try {
    $line = '[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $message + "`r`n"
    [System.IO.File]::AppendAllText($script:windowLogPath, $line, (New-Object System.Text.UTF8Encoding($false)))
  } catch { }
}

# --- 单实例：宿主窗口、独立预览、自检各用一个互斥名，互不遮挡 ---
$mutexName = 'Local\DshFloatPetWindow'
if ($Standalone) { $mutexName = 'Local\DshFloatPetPreviewWindow' }
if ($SelfCheck) { $mutexName = 'Local\DshFloatPetSelfCheckWindow' }
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
$owned = $false
try { $owned = $mutex.WaitOne(0) } catch { $owned = $true }
if (-not $owned) {
  Send-Log ('another window is already running: ' + $mutexName)
  exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
# System.Windows.Forms 只为拿鼠标真实屏幕坐标（区分单击/拖动、判方向）
try { Add-Type -AssemblyName System.Windows.Forms } catch { }

if (-not (Test-Path -LiteralPath $SpritePath)) { Send-Log ("sprite missing: " + $SpritePath); exit 1 }
$anim = [System.IO.File]::ReadAllText($AnimPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="鲸鱼娘" Width="160" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize"
        WindowStartupLocation="Manual" Left="24" Top="24"
        FontFamily="Microsoft YaHei UI">
  <Window.Resources>
    <Style x:Key="ChipButton" TargetType="Button">
      <Setter Property="Background" Value="#CC1F2633" />
      <Setter Property="Foreground" Value="#C7D0DC" />
      <Setter Property="BorderThickness" Value="0" />
      <Setter Property="FontSize" Value="10" />
      <Setter Property="Padding" Value="6,1" />
      <Setter Property="Cursor" Value="Hand" />
      <Setter Property="Margin" Value="3,0,0,0" />
    </Style>
    <Style x:Key="PrimaryButton" TargetType="Button">
      <Setter Property="Background" Value="#FF4C6EF5" />
      <Setter Property="Foreground" Value="#FFFFFF" />
      <Setter Property="BorderThickness" Value="0" />
      <Setter Property="FontSize" Value="10" />
      <Setter Property="Padding" Value="8,3" />
      <Setter Property="Cursor" Value="Hand" />
    </Style>
  </Window.Resources>
  <Grid x:Name="Root" Background="#01000000">
    <StackPanel x:Name="FullBox" VerticalAlignment="Bottom">
      <Border x:Name="Bubble" CornerRadius="12" Background="#E6161A23" BorderBrush="#4D7C8CF8" BorderThickness="1" Padding="9,6" Margin="6,0,6,4" Cursor="Hand" ToolTip="点这里输入一句话（等于在主界面发消息）">
        <StackPanel>
          <DockPanel>
            <TextBlock x:Name="LevelText" DockPanel.Dock="Right" Text="" Foreground="#7C8CF8" FontSize="10" Margin="6,0,0,0" VerticalAlignment="Center" Visibility="Collapsed" />
            <TextBlock x:Name="PhaseText" Text="空闲" Foreground="#E8ECF3" FontSize="11" FontWeight="SemiBold" />
          </DockPanel>
          <TextBlock x:Name="LineText" Text="等待会话活动…" TextWrapping="Wrap" Foreground="#9FB0C6" FontSize="10" Margin="0,2,0,0" />
          <Border x:Name="AskPanel" CornerRadius="8" Background="#33E05252" BorderBrush="#99E05252" BorderThickness="1" Padding="6,4" Margin="0,3,0,0" Visibility="Collapsed">
            <StackPanel>
              <DockPanel>
                <Button x:Name="AskToggle" DockPanel.Dock="Right" Content="▾" Width="18" Height="16" Padding="0" FontSize="10" Background="Transparent" BorderThickness="0" Foreground="#F08A8A" Cursor="Hand" ToolTip="收起/展开问题（收起来只剩一行）" />
                <TextBlock x:Name="AskTitle" Text="AI 在等你回答" Foreground="#F08A8A" FontSize="10" FontWeight="SemiBold" VerticalAlignment="Center" />
              </DockPanel>
              <StackPanel x:Name="AskBody">
                <TextBlock x:Name="AskText" Text="" TextWrapping="Wrap" MaxHeight="46" TextTrimming="CharacterEllipsis" Foreground="#F4F7FF" FontSize="10" Margin="0,2,0,0" />
                <WrapPanel x:Name="AskOptions" Orientation="Horizontal" Margin="0,3,0,0" />
              </StackPanel>
            </StackPanel>
          </Border>
          <TextBlock x:Name="ReplyText" Text="" TextWrapping="Wrap" TextTrimming="CharacterEllipsis" MaxHeight="54" Foreground="#C8D4E4" FontSize="10" Margin="0,2,0,0" Visibility="Collapsed" />
          <TextBlock x:Name="QuipText" Text="" TextWrapping="Wrap" Foreground="#6E7C90" FontSize="10" Margin="0,2,0,0" Visibility="Collapsed" />
          <TextBlock x:Name="SessionText" Text="" TextTrimming="CharacterEllipsis" Foreground="#5F6B7C" FontSize="10" Margin="0,2,0,0" />
          <TextBlock x:Name="NoticeText" Text="" TextWrapping="Wrap" Foreground="#E8B04B" FontSize="10" Margin="0,2,0,0" Visibility="Collapsed" />
        </StackPanel>
      </Border>
      <Grid>
        <Image x:Name="WhaleImage" Width="144" Height="156" Stretch="Fill" SnapsToDevicePixels="True" RenderOptions.BitmapScalingMode="HighQuality" />
        <StackPanel x:Name="HoverTools" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,2,8,0" Opacity="1">
          <Button x:Name="ChatButton" Style="{StaticResource ChipButton}" Content="✎ 对话" ToolTip="点这里输入一句话（点气泡也一样）" />
          <Button x:Name="CollapseButton" Style="{StaticResource ChipButton}" Content="—" ToolTip="收起成小球" />
        </StackPanel>
      </Grid>
      <Border x:Name="InputPanel" CornerRadius="10" Background="#E6161A23" BorderBrush="#4D7C8CF8" BorderThickness="1" Padding="6" Margin="6,4,6,2" Visibility="Collapsed">
        <DockPanel>
          <Button x:Name="SendButton" DockPanel.Dock="Right" Style="{StaticResource PrimaryButton}" Content="发送" Width="46" />
          <TextBox x:Name="InputBox" Height="22" Background="Transparent" Foreground="#E8ECF3" CaretBrush="#E8ECF3" BorderThickness="0" Padding="4,3" FontSize="11" VerticalContentAlignment="Center" />
        </DockPanel>
      </Border>
    </StackPanel>
    <Border x:Name="MiniBox" Width="48" Height="48" CornerRadius="24" Background="#E6161A23" BorderBrush="#4D7C8CF8" BorderThickness="1" Visibility="Collapsed" HorizontalAlignment="Left" VerticalAlignment="Top" Cursor="Hand" ToolTip="点一下展开鲸鱼娘">
      <Image x:Name="MiniImage" Stretch="UniformToFill" />
    </Border>
  </Grid>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader($xaml)))
Send-Log 'xaml loaded'

$root = $window.FindName('Root')
$fullBox = $window.FindName('FullBox')
$bubble = $window.FindName('Bubble')
$phaseText = $window.FindName('PhaseText')
$levelText = $window.FindName('LevelText')
$lineText = $window.FindName('LineText')
$askPanel = $window.FindName('AskPanel')
$askToggle = $window.FindName('AskToggle')
$askBody = $window.FindName('AskBody')
$askText = $window.FindName('AskText')
$askOptions = $window.FindName('AskOptions')
$replyText = $window.FindName('ReplyText')
$quipText = $window.FindName('QuipText')
$sessionText = $window.FindName('SessionText')
$noticeText = $window.FindName('NoticeText')
$whaleImage = $window.FindName('WhaleImage')
$hoverTools = $window.FindName('HoverTools')
$chatButton = $window.FindName('ChatButton')
$collapseButton = $window.FindName('CollapseButton')
$inputPanel = $window.FindName('InputPanel')
$inputBox = $window.FindName('InputBox')
$sendButton = $window.FindName('SendButton')
$miniBox = $window.FindName('MiniBox')
$miniImage = $window.FindName('MiniImage')

# --- 词库：宠物插件自己的文案池。缺失或解析失败只是不冒台词，窗口照常显示 ---
$script:linePools = @{}
$script:poolCursor = @{}
$script:linesSource = 'none'
function Import-Lines([string]$path) {
  if ($path -eq '') { Send-Log 'lines: no path, staying silent'; return }
  if (-not (Test-Path -LiteralPath $path)) { Send-Log 'lines: file missing, staying silent'; return }
  try {
    # 必须显式按 UTF-8 读：PS 5.1 的 Get-Content 会把无 BOM 的 UTF-8 当 ANSI
    $doc = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($null -eq $doc -or $null -eq $doc.pools) { Send-Log 'lines: document has no pools'; return }
    $total = 0
    foreach ($property in $doc.pools.PSObject.Properties) {
      $list = @($property.Value | Where-Object { $null -ne $_ -and ([string]$_).Trim() -ne '' })
      if ($list.Count -eq 0) { continue }
      $script:linePools[$property.Name] = $list
      $total += $list.Count
    }
    if ($total -eq 0) { Send-Log 'lines: every pool is empty'; return }
    if ($null -ne $doc.source) { $script:linesSource = [string]$doc.source }
    Send-Log ('lines loaded: source=' + $script:linesSource + ' pools=' + $script:linePools.Count + ' lines=' + $total)
  } catch {
    Send-Log ('lines load failed: ' + $_.Exception.Message)
  }
}
# 一条台词：按池轮转，池不存在就返回空串（调用方据此保持沉默）
function Get-PoolLine([string]$key) {
  if (-not $script:linePools.ContainsKey($key)) { return '' }
  $list = $script:linePools[$key]
  if ($null -eq $list -or $list.Count -eq 0) { return '' }
  $cursor = 0
  if ($script:poolCursor.ContainsKey($key)) { $cursor = [int]$script:poolCursor[$key] }
  $line = [string]$list[$cursor % $list.Count]
  $script:poolCursor[$key] = $cursor + 1
  return $line
}
# 相位 -> 池：相位键与池名一一对应，缺了就退回 idle
function Get-PhaseLine([string]$key) {
  $line = Get-PoolLine $key
  if ($line -eq '') { $line = Get-PoolLine 'idle' }
  return $line
}
function Set-Quip([string]$key) {
  $line = Get-PhaseLine $key
  if ($line -eq '') {
    $quipText.Text = ''
    $quipText.Visibility = 'Collapsed'
    return
  }
  $quipText.Text = $line
  $quipText.Visibility = 'Visible'
}
Import-Lines $LinesPath
Set-Quip 'idle'

# --- 精灵：整张 PNG 只读一次，按需裁剪并冻结缓存 ---
$sheet = New-Object System.Windows.Media.Imaging.BitmapImage
$sheet.BeginInit()
$sheet.UriSource = New-Object System.Uri($SpritePath)
$sheet.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
$sheet.EndInit()
$sheet.Freeze()
$script:cellW = [int]$anim.cellWidth
$script:cellH = [int]$anim.cellHeight
$script:frameCache = @{}
function Get-WhaleFrame([int]$row, [int]$col) {
  $key = "$row`_$col"
  if ($script:frameCache.ContainsKey($key)) { return $script:frameCache[$key] }
  # NOTE: compute first and pass via -ArgumentList; in argument mode PowerShell
  # mis-parses `New-Object T(a * $b, ...)` as arithmetic on an array.
  $x = $col * $script:cellW
  $y = $row * $script:cellH
  $rect = New-Object System.Windows.Int32Rect -ArgumentList $x, $y, $script:cellW, $script:cellH
  $crop = New-Object System.Windows.Media.Imaging.CroppedBitmap -ArgumentList $sheet, $rect
  $crop.Freeze()
  $script:frameCache[$key] = $crop
  return $crop
}
if (Test-Path -LiteralPath $AvatarPath) {
  try {
    $avatar = New-Object System.Windows.Media.Imaging.BitmapImage
    $avatar.BeginInit()
    $avatar.UriSource = New-Object System.Uri($AvatarPath)
    $avatar.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $avatar.EndInit()
    $miniImage.Source = $avatar
  } catch { Send-Log ('avatar load failed: ' + $_.Exception.Message) }
} else {
  try { $miniImage.Source = Get-WhaleFrame 0 0 } catch { Send-Log ('avatar fallback failed: ' + $_.Exception.Message) }
}

# --- 动画状态 ---
$script:phaseKey = 'idle'
$script:seqIndex = 0
$script:frameIndex = 0
$script:frameElapsed = 0
$script:lastTick = [Environment]::TickCount
$script:currentTrack = 'idle'
# 一次性/拖动动作会临时盖住相位序列（overrideTrack），播完自动回到相位序列
$script:overrideTrack = ''
$script:overrideLoop = $false

function Get-Sequence([string]$key) {
  $seq = $anim.sequences.$key
  if ($null -eq $seq -or $seq.Count -eq 0) { return @('idle') }
  return @($seq)
}
function Reset-Animation([string]$key) {
  $script:phaseKey = $key
  $script:seqIndex = 0
  $script:frameIndex = 0
  $script:frameElapsed = 0
  $script:currentTrack = (Get-Sequence $key)[0]
}
# 播一条指定轨道：loop=$false 表示单次播完自动回到相位序列
function Start-Track([string]$name, [bool]$loop) {
  if ($name -eq '' -or $null -eq $anim.tracks.$name) { return $false }
  $script:overrideTrack = $name
  $script:overrideLoop = $loop
  $script:frameIndex = 0
  $script:frameElapsed = 0
  return $true
}
function Stop-Track {
  $script:overrideTrack = ''
  $script:overrideLoop = $false
  $script:frameIndex = 0
  $script:frameElapsed = 0
  $script:currentTrack = (Get-Sequence $script:phaseKey)[0]
  $script:seqIndex = 0
}
Reset-Animation 'idle'

$animTimer = New-Object System.Windows.Threading.DispatcherTimer
$animTimer.Interval = [TimeSpan]::FromMilliseconds(70)
$animTimer.Add_Tick({
  $now = [Environment]::TickCount
  $delta = [int]($now - $script:lastTick)
  $script:lastTick = $now
  if ($delta -le 0) { return }
  $activeName = $script:currentTrack
  if ($script:overrideTrack -ne '') { $activeName = $script:overrideTrack }
  $track = $anim.tracks.$activeName
  if ($null -eq $track) { return }
  $frameCount = [int]$track.frames
  if ($frameCount -lt 1) { $frameCount = 1 }
  $script:frameElapsed += $delta
  $durations = @($track.durations)
  $duration = 140
  if ($script:frameIndex -lt $durations.Count -and $durations[$script:frameIndex]) { $duration = [int]$durations[$script:frameIndex] }
  if ($script:frameElapsed -ge $duration) {
    $script:frameElapsed = 0
    $script:frameIndex++
    if ($script:frameIndex -ge $frameCount) {
      $script:frameIndex = 0
      if ($script:overrideTrack -ne '') {
        # 单次动作播完就交还相位序列；拖动动作一直循环到松手
        if (-not $script:overrideLoop) { Stop-Track }
      } else {
        $sequence = Get-Sequence $script:phaseKey
        $script:seqIndex = ($script:seqIndex + 1) % $sequence.Count
        $script:currentTrack = $sequence[$script:seqIndex]
      }
    }
  }
  try { $whaleImage.Source = Get-WhaleFrame ([int]$track.row) $script:frameIndex } catch { }
})
$animTimer.Start()

function Save-Position {
  if ($PositionPath -eq '') { return }
  try {
    $dir = Split-Path -Parent $PositionPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    (@{ left = [Math]::Round($window.Left); top = [Math]::Round($window.Top) } | ConvertTo-Json -Compress) |
      Set-Content -LiteralPath $PositionPath -Encoding UTF8
  } catch { }
}

# --- 位置：上次存档，否则主屏工作区右下角 ---
function Get-UsableWorkArea {
  try {
    $wa = [System.Windows.SystemParameters]::WorkArea
    if ($wa.Width -gt 100 -and $wa.Height -gt 100) { return $wa }
  } catch { }
  try {
    $wa2 = [System.Windows.SystemParameters]::PrimaryScreenWidth
    $ha2 = [System.Windows.SystemParameters]::PrimaryScreenHeight
    if ($wa2 -gt 100 -and $ha2 -gt 100) {
      return New-Object System.Windows.Rect 0, 0, $wa2, $ha2
    }
  } catch { }
  return (New-Object System.Windows.Rect 0, 0, 1280, 800)
}

# 保证窗口至少有 MIN_VISIBLE 像素留在屏幕内。
# 以前直接套用存档坐标，所以一旦拖到屏幕外（left 为负）它就在也看不见了，
# 而且用户没有任何办法把它找回来。这里加载后立刻钳制到工作区内。
function Clamp-Position {
  try {
    $wa = Get-UsableWorkArea
    $MIN_VISIBLE = 56
    $w = if ($window.Width -gt 10) { $window.Width } else { 160 }
    $h = if ($window.ActualHeight -gt 10) { $window.ActualHeight } else { 180 }

    $left = [double]$window.Left
    $top = [double]$window.Top
    if ([double]::IsNaN($left) -or [double]::IsInfinity($left)) { $left = $wa.Right - $w - 24 }
    if ([double]::IsNaN($top) -or [double]::IsInfinity($top)) { $top = $wa.Bottom - $h - 24 }

    # 左/上越界：贴回工作区边
    if ($left -lt ($wa.Left - $w + $MIN_VISIBLE)) { $left = $wa.Left }
    if ($top -lt $wa.Top) { $top = $wa.Top }
    # 右/下越界：整体收回来
    if ($left -gt ($wa.Right - $MIN_VISIBLE)) { $left = $wa.Right - $w }
    if ($top -gt ($wa.Bottom - $MIN_VISIBLE)) { $top = $wa.Bottom - $h }

    $window.Left = $left
    $window.Top = $top
  } catch { Send-Log ('position clamp failed: ' + $_.Exception.Message) }
}

if (Test-Path -LiteralPath $PositionPath) {
  try {
    $saved = [System.IO.File]::ReadAllText($PositionPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($null -ne $saved.left) { $window.Left = [double]$saved.left }
    if ($null -ne $saved.top) { $window.Top = [double]$saved.top }
  } catch { Send-Log ('position load failed: ' + $_.Exception.Message) }
  Clamp-Position
} else {
  try {
    $workArea = Get-UsableWorkArea
    $window.Left = [Math]::Max(0, $workArea.Right - $window.Width - 24)
    $window.Top = [Math]::Max(0, $workArea.Bottom - 380)
  } catch { }
}

# --- 交互 ---
$script:collapsed = $false
$script:dragging = $false
$script:clickSuppressed = $false
$script:dragLastLeft = 0

function Set-Collapsed([bool]$value) {
  $script:collapsed = $value
  if ($value) {
    $fullBox.Visibility = 'Collapsed'
    $miniBox.Visibility = 'Visible'
    $window.Width = 48
    $window.Topmost = $true
  } else {
    $fullBox.Visibility = 'Visible'
    $miniBox.Visibility = 'Collapsed'
    $window.Width = 160
    $window.Topmost = $true
  }
}

# --- 亲密度：宿主在 state 里带 affinity（累计完成轮次）与 level ---
$script:affinityLabel = ''
function Set-Affinity($message) {
  # 两个字段都没有就什么都不说，保留上一次的显示（老宿主/局部推送）
  if ($null -eq $message.affinity -and $null -eq $message.level) { return }
  $turns = -1
  $level = -1
  if ($null -ne $message.affinity) { $turns = [int]$message.affinity }
  if ($null -ne $message.level)    { $level = [int]$message.level }
  if ($turns -le 0 -or $level -lt 0) {
    $script:affinityLabel = ''
    $levelText.Text = ''
    $levelText.Visibility = 'Collapsed'
    return
  }
  $script:affinityLabel = 'Lv.' + $level + ' · ' + $turns + ' 轮'
  $levelText.Text = $script:affinityLabel
  $levelText.Visibility = 'Visible'
}

# --- 互动：单击反应 / 拖动跑动 / 双击收起 ---
$script:hostLine = '等待会话活动…'
$script:reactionRestore = New-Object System.Windows.Threading.DispatcherTimer
$script:reactionRestore.Interval = [TimeSpan]::FromSeconds(3)
if ($SelfCheck) { $script:reactionRestore.Interval = [TimeSpan]::FromMilliseconds(900) }
$script:reactionRestore.Add_Tick({
  $script:reactionRestore.Stop()
  Restore-HostLine
})
# 点出来的台词退场：把进度文案放回气泡
function Restore-HostLine {
  $before = $lineText.Text
  $lineText.Text = $script:hostLine
  Send-Log ('react: line restored ok=' + ($before -ne $script:hostLine))
}
# 单击不是立刻反应，而是等一个双击窗口：双击要收起，不能被单击抢先
$script:clickWait = New-Object System.Windows.Threading.DispatcherTimer
$script:clickWait.Interval = [TimeSpan]::FromMilliseconds(260)
$script:clickWait.Add_Tick({
  $script:clickWait.Stop()
  Invoke-Pet-Reaction
})

function Get-ReactionTrack {
  switch ($script:phaseKey) {
    'thinking' { return 'jumping' }
    'tool'     { return 'jumping' }
    'review'   { return 'jumping' }
    'done'     { return 'jumping' }
    default    { return 'waving' }
  }
}
# 单击：按当前相位播一次 waving/jumping，并说一句 pet 池里的台词
function Invoke-Pet-Reaction {
  $track = Get-ReactionTrack
  $played = Start-Track $track $false
  $line = Get-PoolLine 'pet'
  if ($line -eq '') {
    Send-Log ('click: reaction=' + $track + ' played=' + $played + ' pet=no')
    return
  }
  $lineText.Text = $line
  $script:reactionRestore.Stop()
  $script:reactionRestore.Start()
  Send-Log ('click: reaction=' + $track + ' played=' + $played + ' pet=yes')
}
function Invoke-WhaleClick([int]$clickCount) {
  if ($clickCount -ge 2) {
    $script:clickWait.Stop()
    Set-Collapsed $true
    Send-Log 'click: double -> collapsed'
    return
  }
  $script:clickWait.Stop()
  $script:clickWait.Start()
}
# 拖动方向 -> 跑动轨道（阈值内不动，避免抖动）
function Get-DragTrack([double]$dx) {
  if ($dx -gt 0.6)  { return 'running-right' }
  if ($dx -lt -0.6) { return 'running-left' }
  return ''
}
# 自检用：把一次真实的 MouseLeftButtonUp 送到元素上，走真正的接线
function Invoke-SimulatedClick([System.Windows.FrameworkElement]$element) {
  try {
    $device = [System.Windows.Input.Mouse]::PrimaryDevice
    $buttonArgs = New-Object System.Windows.Input.MouseButtonEventArgs -ArgumentList $device, 0, ([System.Windows.Input.MouseButton]::Left)
    $buttonArgs.RoutedEvent = [System.Windows.UIElement]::MouseLeftButtonUpEvent
    $buttonArgs.Source = $element
    $element.RaiseEvent($buttonArgs)
    return $true
  } catch {
    Send-Log ('selfcheck: routed click failed: ' + $_.Exception.Message)
    Invoke-WhaleClick 1
    return $false
  }
}

function Send-Prompt {
  if (-not $hasHostPipe) {
    $noticeText.Text = '未连接宿主：重启 DSH Desktop 后可用对话'
    $noticeText.Visibility = 'Visible'
    return
  }
  $text = $inputBox.Text
  if ($null -eq $text -or $text.Trim() -eq '') { return }
  Send-Line (@{ type = 'prompt'; text = $text } | ConvertTo-Json -Compress)
  $inputBox.Text = ''
  $noticeText.Text = '已发送，等待模型…'
  $noticeText.Visibility = 'Visible'
}

function Toggle-Input {
  if ($script:collapsed) { Set-Collapsed $false }
  if ($inputPanel.Visibility -eq [System.Windows.Visibility]::Visible) {
    $inputPanel.Visibility = 'Collapsed'
  } else {
    $inputPanel.Visibility = 'Visible'
    $hoverTools.Opacity = 1
    $inputBox.Focus() | Out-Null
  }
}

# 气泡的点击改由 Register-Drag 的回调处理（DragMove 会吞 mouse-up，这里再挂 Up 会
# 在少数情况下变成"开→关"两次切换）。所以这里只保留 ✎ 按钮这一条显式路径。
$chatButton.Add_Click({ Toggle-Input })
$collapseButton.Add_Click({ Set-Collapsed $true })
$sendButton.Add_Click({ Send-Prompt })
$inputBox.Add_KeyDown({
  if ($_.Key -eq [System.Windows.Input.Key]::Enter) { Send-Prompt; $_.Handled = $true }
})
# 工具按钮（✎ 对话 / — 收起）常驻可见：以前是"悬停才显形"，用户根本找不到
# 输入框入口，还会误以为聊天功能没了。
$root.Add_MouseEnter({ if (-not $script:collapsed) { $hoverTools.Opacity = 1 } })
$root.Add_MouseLeave({ $hoverTools.Opacity = 1 })

# 拖动：用原生 DragMove（跟手、无拖影、DPI 正确），方向另用采样定时器判断，
# 单击/拖动用「指针真实屏幕移动距离」区分。
# 旧实现手动改 Left/Top 并用窗口内相对坐标算位移——窗口一移动相对坐标同步变化，
# 位移被抵消，所以越拖越跟不上（用户反馈的"不敏感/不好拖"就是它）。
$script:dragTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:dragTimer.Interval = [TimeSpan]::FromMilliseconds(80)
$script:dragTimer.Add_Tick({
  if (-not $script:dragging) { return }
  $now = $window.Left
  $step = $now - $script:dragLastLeft
  $script:dragLastLeft = $now
  if ([Math]::Abs($step) -ge 0.4) {
    $track = Get-DragTrack $step
    if ($track -ne '' -and $script:overrideTrack -ne $track) { $null = Start-Track $track $true }
  }
})

function Get-CursorPoint {
  try { return [System.Windows.Forms.Cursor]::Position } catch { return $null }
}

function Register-Drag([System.Windows.FrameworkElement]$element, [scriptblock]$OnClick = $null) {
  $element.Add_MouseLeftButtonDown({
    $startPoint = Get-CursorPoint
    $script:dragging = $true
    $script:clickSuppressed = $false
    $script:dragLastLeft = $window.Left
    $script:dragTimer.Start()
    # DragMove 是模态拖动循环：鼠标松开才返回，期间定时器照常触发
    try { $window.DragMove() } catch { }
    $script:dragTimer.Stop()
    $script:dragging = $false
    $endPoint = Get-CursorPoint
    $moved = 0
    if ($null -ne $startPoint -and $null -ne $endPoint) {
      $moved = [Math]::Max([Math]::Abs($endPoint.X - $startPoint.X), [Math]::Abs($endPoint.Y - $startPoint.Y))
    }
    if ($moved -ge 3) {
      $script:clickSuppressed = $true
      $script:clickWait.Stop()
      Stop-Track
      Save-Position
      Send-Log ('drag: moved ' + $moved + 'px, back to the phase sequence')
    } else {
      $script:clickSuppressed = $false
      # ⚠ DragMove() 是模态拖动循环，通常会**吞掉 mouse-up**，所以挂在同一个元素上的
      # Add_MouseLeftButtonUp 经常根本不触发 —— 这正是"点了气泡打不开输入框"的原因。
      # 这里在 DragMove 返回后自己判定：位移小于阈值就是一次点击，直接执行动作。
      if ($null -ne $OnClick) { & $OnClick }
    }
  })
}
Register-Drag $whaleImage
# 气泡：点击（非拖动）= 打开/收起输入框。走 DragMove 之后的回调，最可靠。
Register-Drag $bubble { Toggle-Input }
Register-Drag $miniBox
# 小球：单击展开（放在 up 上，和真实点击/自检的合成 up 事件都一致）
$miniBox.Add_MouseLeftButtonUp({ if (-not $script:clickSuppressed) { Set-Collapsed $false } })

# 单击鲸鱼娘 -> 反应动作 + 台词；双击 -> 收起成小球（与 — 等效）
$whaleImage.Add_MouseLeftButtonUp({
  if ($script:clickSuppressed) { return }
  Invoke-WhaleClick ([int]$_.ClickCount)
})

# 右键菜单（ContextMenu 是独立命名域，用索引接事件）
$menu = New-Object System.Windows.Controls.ContextMenu
$itemCollapse = New-Object System.Windows.Controls.MenuItem
$itemCollapse.Header = '收起成小球'
$itemCollapse.Add_Click({ Set-Collapsed $true })
$itemExpand = New-Object System.Windows.Controls.MenuItem
$itemExpand.Header = '展开'
$itemExpand.Add_Click({ Set-Collapsed $false })
$itemQuit = New-Object System.Windows.Controls.MenuItem
$itemQuit.Header = '退出浮窗'
$itemQuit.Add_Click({
  Save-Position
  Send-Line '{"type":"quit"}'
  $window.Close()
})
$null = $menu.Items.Add($itemCollapse)
$null = $menu.Items.Add($itemExpand)
$null = $menu.Items.Add((New-Object System.Windows.Controls.Separator))
$null = $menu.Items.Add($itemQuit)
$root.ContextMenu = $menu

$window.Add_Closing({ Save-Position })
# 没有 Application 对象时 Dispatcher::Run() 不会因窗口关闭而返回，必须显式停掉
$window.Add_Closed({ try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { } })

# --- 应用一条状态 ---
# 提问面板的收/展：收起后只剩一行标题，窗口不会被一直撑大。
$script:askExpanded = $true
$script:askShownId = ''
function Set-Ask-Expanded([bool]$expanded) {
  $script:askExpanded = $expanded
  if ($expanded) {
    $askBody.Visibility = 'Visible'
    $askToggle.Content = '▾'
  } else {
    $askBody.Visibility = 'Collapsed'
    $askToggle.Content = '▸'
  }
}
$askToggle.Add_Click({ Set-Ask-Expanded (-not $script:askExpanded) })

# 回答提问：把每个选项渲染成一个按钮，点一下就把 {type:'answer'} 回给宿主。
# 宿主再走官方 userQuestions.answer —— 等于在主界面点那个选项，不会多花 token。
$script:askOptionButtons = @()
function Build-Ask-Options($options) {
  foreach ($btn in $script:askOptionButtons) { $askOptions.Children.Remove($btn) | Out-Null }
  $script:askOptionButtons = @()
  if ($null -eq $options) { return }
  foreach ($option in @($options)) {
    $label = [string]$option
    if ($label -eq '') { continue }
    $button = New-Object System.Windows.Controls.Button
    $button.Content = $label
    $button.Margin = New-Object System.Windows.Thickness(0, 0, 4, 0)
    $button.Padding = New-Object System.Windows.Thickness(8, 1, 8, 1)
    $button.FontSize = 10
    $button.Cursor = [System.Windows.Input.Cursors]::Hand
    $captured = $label
    $button.Add_Click({
      Send-Line (@{ type = 'answer'; selected = @($captured) } | ConvertTo-Json -Compress)
      $askText.Text = '已提交：' + $captured
      foreach ($b in $script:askOptionButtons) { $b.IsEnabled = $false }
    })
    $askOptions.Children.Add($button) | Out-Null
    $script:askOptionButtons += $button
  }
}

function Apply-State($message) {
  $phaseChanged = $false
  if ($null -ne $message.phaseKey -and [string]$message.phaseKey -ne '' -and [string]$message.phaseKey -ne $script:phaseKey) {
    Reset-Animation ([string]$message.phaseKey)
    $phaseChanged = $true
  }
  if ($null -ne $message.phase) { $phaseText.Text = [string]$message.phase }
  if ($null -ne $message.line) {
    $script:hostLine = [string]$message.line
    # 点出来的台词占用几秒，期间到达的进度先记下，等它退场再显示
    if (-not $script:reactionRestore.IsEnabled) { $lineText.Text = $script:hostLine }
  }
  # 提问面板：有提问就亮出来（这是"切后台也知道 AI 在等我"的关键）。
  # 面板可以**收起来**（右上角 ▾/▸）：收起后只剩一行标题，窗口不会一直被撑大；
  # 来**新的**提问时会自动重新展开，不至于漏掉。
  $askValue = if ($null -eq $message.ask) { '' } else { [string]$message.ask }
  $callId = if ($null -eq $message.askCallId) { '' } else { [string]$message.askCallId }
  if ($askValue -ne '') {
    $askText.Text = $askValue
    $askPanel.Visibility = 'Visible'
    Build-Ask-Options $message.askOptions
    if ($callId -ne '' -and $callId -ne $script:askShownId) {
      $script:askShownId = $callId
      Set-Ask-Expanded $true
    }
  } else {
    $askPanel.Visibility = 'Collapsed'
    Build-Ask-Options @()
    $script:askShownId = ''
  }
  # 回复正文：把 AI 说的话显示出来，而不是只说"正在写回复…"
  $replyValue = if ($null -eq $message.reply) { '' } else { [string]$message.reply }
  if ($replyValue -ne '') {
    $replyText.Text = $replyValue
    $replyText.Visibility = 'Visible'
  } else {
    $replyText.Visibility = 'Collapsed'
  }
  Set-Affinity $message
  if ($phaseChanged) { Set-Quip ([string]$message.phaseKey) }
  if ($null -ne $message.session -and [string]$message.session -ne '') { $sessionText.Text = [string]$message.session }
  if ($null -ne $message.title -and [string]$message.title -ne '') { $window.Title = [string]$message.title }
  if ($null -ne $message.notice -and [string]$message.notice -ne '') {
    $noticeText.Text = [string]$message.notice
    $noticeText.Visibility = 'Visible'
  } else {
    $noticeText.Visibility = 'Collapsed'
  }
}

function Handle-Line([string]$line) {
  $message = $null
  try { $message = $line | ConvertFrom-Json } catch { Send-Log ('bad json from host: ' + $line); return }
  if ($null -eq $message) { return }
  switch ([string]$message.type) {
    'state' { Apply-State $message; Send-Log ('state applied: ' + $phaseText.Text + ' level=' + $script:affinityLabel) }
    'notice' {
      $noticeText.Text = [string]$message.text
      $noticeText.Visibility = 'Visible'
    }
    'quit' { $window.Close() }
    default { }
  }
}

# --- 进度来源 1：宿主管道（150ms 轮询 ReadLineAsync） ---
if ($hasHostPipe) {
  $stdin = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $utf8)
  $script:pending = $stdin.ReadLineAsync()
  $script:alive = $true
  $pipeTimer = New-Object System.Windows.Threading.DispatcherTimer
  $pipeTimer.Interval = [TimeSpan]::FromMilliseconds(120)
  $pipeTimer.Add_Tick({
    if (-not $script:alive -or -not $hasHostPipe) { return }
    if (-not $script:pending.IsCompleted) { return }
    $line = $null
    try { $line = $script:pending.Result } catch {
      Send-Log ('stdin read failed: ' + $_.Exception.Message)
      $script:alive = $false
      $window.Close()
      return
    }
    if ($null -eq $line) {
      Send-Log 'stdin eof - closing'
      $script:alive = $false
      Save-Position
      $window.Close()
      return
    }
    Handle-Line $line
    try { $script:pending = $stdin.ReadLineAsync() } catch {
      $script:alive = $false
      $window.Close()
    }
  })
  $pipeTimer.Start()
}

# --- 进度来源 2：state.json（独立启动 / 宿主不推时的兜底） ---
$script:lastStateWrite = [DateTime]::MinValue
$stateTimer = New-Object System.Windows.Threading.DispatcherTimer
$stateTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$stateTimer.Add_Tick({
  if (-not (Test-Path -LiteralPath $StatePath)) { return }
  try {
    $stamp = (Get-Item -LiteralPath $StatePath).LastWriteTimeUtc
    if ($stamp -eq $script:lastStateWrite) { return }
    $script:lastStateWrite = $stamp
    # 必须显式按 UTF-8 读：PS 5.1 的 Get-Content 会把无 BOM 的 UTF-8 当 ANSI，
    # 中文被打散后 ConvertFrom-Json 直接报“传入的对象无效”。
    $state = [System.IO.File]::ReadAllText($StatePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    Apply-State $state
    Send-Log ('state file applied: ' + $phaseText.Text)
  } catch { Send-Log ('state file error: ' + $_.Exception.Message) }
})
$stateTimer.Start()

# --- 宿主存活看门狗：宿主没了就收窗 ---
if ($HostPid -gt 0) {
  $script:hostPid = $HostPid
  $hostTimer = New-Object System.Windows.Threading.DispatcherTimer
  $hostTimer.Interval = [TimeSpan]::FromSeconds(2)
  $hostTimer.Add_Tick({
    $alive = $false
    try { $null = [System.Diagnostics.Process]::GetProcessById([int]$script:hostPid); $alive = $true } catch { $alive = $false }
    if (-not $alive) {
      Send-Log 'host process gone - closing'
      Save-Position
      $window.Close()
    }
  })
  $hostTimer.Start()
}

# --- 独立预览：宿主窗口一出现就自动让位，避免两个鲸鱼娘同时挂着 ---
if ($Standalone) {
  $hostWatch = New-Object System.Windows.Threading.DispatcherTimer
  $hostWatch.Interval = [TimeSpan]::FromSeconds(3)
  $hostWatch.Add_Tick({
    $hostWindowPresent = $false
    try {
      $existing = [System.Threading.Mutex]::OpenExisting('Local\DshFloatPetWindow')
      $hostWindowPresent = $true
      $existing.Dispose()
    } catch { $hostWindowPresent = $false }
    if ($hostWindowPresent) {
      $script:alive = $false
      Save-Position
      $window.Close()
    }
  })
  $hostWatch.Start()
}

if (-not $hasHostPipe) {
  $noticeText.Text = '独立预览：重启 DSH Desktop 后接入实时进度与对话'
  $noticeText.Visibility = 'Visible'
}

Send-Line '{"type":"ready"}'
try { $whaleImage.Source = Get-WhaleFrame 0 0 } catch { Send-Log ('first frame failed: ' + $_.Exception.Message) }
$null = $window.Show()
Send-Log ('window shown visible=' + $window.IsVisible + ' topmost=' + $window.Topmost + ' title=' + $window.Title)

# --- 自检（tools\test-window.ps1）：按脚本点一遍互动路径并打日志，正常启动不装 ---
if ($SelfCheck) {
  $script:selfCheckStage = 0
  $selfCheckTimer = New-Object System.Windows.Threading.DispatcherTimer
  $selfCheckTimer.Interval = [TimeSpan]::FromMilliseconds(400)
  $selfCheckTimer.Add_Tick({
    $script:selfCheckStage++
    switch ($script:selfCheckStage) {
      1 {
        $raised = Invoke-SimulatedClick $whaleImage
        Send-Log ('selfcheck: single click routed=' + $raised)
      }
      2 {
        Send-Log ('selfcheck: after click line=' + $lineText.Text)
        Send-Log ('selfcheck: level=' + $script:affinityLabel)
      }
      3 {
        Invoke-WhaleClick 2
        Send-Log ('selfcheck: mini collapsed=' + $script:collapsed)
      }
      4 {
        $null = Invoke-SimulatedClick $miniBox
        Send-Log ('selfcheck: mini expanded=' + (-not $script:collapsed))
      }
      5 {
        Send-Log ('selfcheck: drag right=' + (Get-DragTrack 24) + ' left=' + (Get-DragTrack -24))
        $selfCheckTimer.Stop()
      }
      default { }
    }
  })
  $selfCheckTimer.Start()
}

[System.Windows.Threading.Dispatcher]::Run()
