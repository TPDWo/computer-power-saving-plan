[CmdletBinding()]
param(
  [string]$ProtocolUri,
  [Parameter(DontShow = $true)]
  [switch]$ValidateOnly,
  [Parameter(DontShow = $true)]
  [switch]$AnimationSelfTest,
  [Parameter(DontShow = $true)]
  [switch]$TrayHost,
  [Parameter(DontShow = $true)]
  [switch]$ShowRequest,
  [Parameter(DontShow = $true)]
  [switch]$ShowOnStart,
  [Parameter(DontShow = $true)]
  [switch]$UiLaunchRequested,
  [Parameter(DontShow = $true)]
  [switch]$StatusProbe,
  [Parameter(DontShow = $true)]
  [switch]$TrayMenuProbe
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PathConfig.ps1')
. (Join-Path $PSScriptRoot 'SettingsValidation.ps1')
. (Join-Path $PSScriptRoot 'ProcessMutex.ps1')
. (Join-Path $PSScriptRoot 'AtomicFileWrite.ps1')
. (Join-Path $PSScriptRoot 'Notifications.ps1')
. (Join-Path $PSScriptRoot 'SensorQuality.ps1')
. (Join-Path $PSScriptRoot 'WindowLayout.ps1')
. (Join-Path $PSScriptRoot 'LinkageMode.ps1')
. (Join-Path $PSScriptRoot 'UiLauncher.ps1')

if (-not $ValidateOnly -and -not $AnimationSelfTest -and -not $UiLaunchRequested -and -not $StatusProbe -and -not $TrayMenuProbe -and (Test-ProcessElevated)) {
  $deElevatedLauncher = if ($TrayHost) { Join-Path $PSScriptRoot 'StartPowerTray.vbs' } else { Join-Path $PSScriptRoot 'OpenPowerControl.vbs' }
  if (-not (Test-Path -LiteralPath $deElevatedLauncher)) {
    throw "找不到界面启动器：$deElevatedLauncher"
  }
  $null = Start-UserUiProcess -LauncherPath $deElevatedLauncher -ProjectRoot $PSScriptRoot -Description 'PowerSavingPlan 界面（普通权限）'
  exit 0
}

$probeDataRoot = ''
if ($StatusProbe -or $TrayMenuProbe) {
  # 探针只读：允许测试用环境变量隔离数据目录，即使当前进程是管理员。
  $probeDataRoot = [System.Environment]::GetEnvironmentVariable('POWER_SAVING_PLAN_DATA_ROOT', 'Process')
  if ([string]::IsNullOrWhiteSpace($probeDataRoot)) { $probeDataRoot = '' }
}
$AppPaths = Get-PowerSavingPlanPaths -ProgramRoot $PSScriptRoot -DataRoot $probeDataRoot
$SettingsPath = $AppPaths.SettingsPath
$LinkageSettingsPath = $AppPaths.LinkageSettingsPath
$LogoPath = $AppPaths.LogoPath
$StatePath = $AppPaths.StatePath
$SignalPath = $AppPaths.SignalPath
$ReadyPath = $AppPaths.ReadyPath
$StopPath = $AppPaths.StopPath
$TrayIconPath = $AppPaths.TrayIconPath
$LogPath = $AppPaths.LogPath
$TrayMutexName = 'Local\PowerSavingPlan.TrayHost'
$UiMutexName = 'Local\PowerSavingPlan.UiWindow'
$watts = $script:WattsDefault
$autoAdjust = $true
$isCustom = $false

if ($StatusProbe) {
  # 无窗口状态探针：供自动化测试核对首启与运行态文案，不创建任何 WPF 控件。
  $probeSettings = Read-PowerSettingsFile -Path $SettingsPath
  $probeStateExists = Test-Path -LiteralPath $StatePath
  $probeState = $null
  if ($probeStateExists) {
    try { $probeState = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $probeState = $null }
  }
  $probeAlive = $false
  if ($null -ne $probeState) { $probeAlive = Test-PowerSettingsWorkerAlive -State $probeState }
  $probeResult = Get-PowerSettingsReceiptStatus -Settings $probeSettings -State $probeState -StateExists $probeStateExists -WorkerAlive $probeAlive
  Write-Output ('SETTINGS_EXISTS=' + [bool]$probeSettings.FileExists)
  Write-Output ('WORKER_ALIVE=' + [bool]$probeAlive)
  Write-Output ('STATUS=' + [string]$probeResult.Status)
  Write-Output ('TEXT=' + [string]$probeResult.Text)
  exit 0
}

function Write-SignalFile {
  param([string]$Path, [string]$Content)
  try {
    Ensure-PowerSavingPlanParentDirectory -FilePath $Path
    Write-AtomicTextFile -Path $Path -Content $Content
  }
  catch { }
}

function Write-TrayHostLog {
  param([string]$Message)
  try {
    if ([string]::IsNullOrWhiteSpace($LogPath)) { return }
    $logDirectory = Split-Path -Parent $LogPath
    if (-not [string]::IsNullOrWhiteSpace($logDirectory) -and -not [System.IO.Directory]::Exists($logDirectory)) {
      [void][System.IO.Directory]::CreateDirectory($logDirectory)
    }
    $line = '{0}  [托盘] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    [System.IO.File]::AppendAllText($LogPath, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
  }
  catch { }
}

if ($ShowRequest) {
  # 先确认托盘宿主进程与心跳健康，而不是只看互斥锁；刚启动的宿主留出短暂初始化时间。
  if (-not (Test-TrayHostHealthy -ReadyPath $ReadyPath)) {
    $readyDeadline = (Get-Date).AddMilliseconds(1500)
    while (-not (Test-TrayHostHealthy -ReadyPath $ReadyPath) -and (Get-Date) -lt $readyDeadline) {
      Start-Sleep -Milliseconds 100
    }
  }
  if (Test-TrayHostHealthy -ReadyPath $ReadyPath) {
    if (Test-Path -LiteralPath $StatePath) {
      Write-SignalFile -Path $SignalPath -Content 'show'
    }
    exit 0
  }
  # 托盘宿主失联或半退出：结束已确认属于本程序的残留托盘进程，等待互斥锁释放后重建。
  try {
    $staleStopped = Stop-StalePowerSavingTrayHost -ReadyPath $ReadyPath -ScriptPath $PSCommandPath -MinimumAgeSeconds 1.0
    if ($staleStopped) {
      $mutexDeadline = (Get-Date).AddSeconds(2)
      while ((Test-NamedMutexHeld -Name $TrayMutexName) -eq $true -and (Get-Date) -lt $mutexDeadline) {
        Start-Sleep -Milliseconds 80
      }
    }
  }
  catch { }
  if (Test-Path -LiteralPath $StatePath) {
    $arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -TrayHost -ShowOnStart -UiLaunchRequested"
    Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -ArgumentList $arguments | Out-Null
    exit 0
  }
  # 没有运行状态时继续进入独立窗口，由下方窗口互斥锁防止重复窗口。
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public sealed class BatteryMenuMonitorData {
  public int Left;
  public int Top;
  public int Right;
  public int Bottom;
  public uint DpiX;
  public uint DpiY;
}
public static class BatteryMenuDpi {
  [StructLayout(LayoutKind.Sequential)]
  private struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  [StructLayout(LayoutKind.Sequential)]
  private struct POINT { public int X; public int Y; }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
  private struct MONITORINFO {
    public int cbSize;
    public RECT rcMonitor;
    public RECT rcWork;
    public uint dwFlags;
  }
  [DllImport("user32.dll", SetLastError = true)]
  private static extern bool SetProcessDpiAwarenessContext(IntPtr context);
  [DllImport("user32.dll")]
  private static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint flags);
  [DllImport("user32.dll")]
  private static extern IntPtr MonitorFromPoint(POINT pt, uint flags);
  [DllImport("user32.dll", CharSet = CharSet.Auto)]
  private static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);
  [DllImport("user32.dll")]
  private static extern bool GetCursorPos(out POINT lpPoint);
  [DllImport("shcore.dll")]
  private static extern int GetDpiForMonitor(IntPtr hmon, int dpiType, out uint dpiX, out uint dpiY);

  public static void Enable() {
    try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch { }
  }
  private static BatteryMenuMonitorData FromHandle(IntPtr hMonitor) {
    if (hMonitor == IntPtr.Zero) { return null; }
    MONITORINFO info = new MONITORINFO();
    info.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
    if (!GetMonitorInfo(hMonitor, ref info)) { return null; }
    uint dx = 96;
    uint dy = 96;
    try {
      if (GetDpiForMonitor(hMonitor, 0, out dx, out dy) != 0 || dx == 0 || dy == 0) {
        dx = 96;
        dy = 96;
      }
    }
    catch {
      dx = 96;
      dy = 96;
    }
    BatteryMenuMonitorData data = new BatteryMenuMonitorData();
    data.Left = info.rcWork.Left;
    data.Top = info.rcWork.Top;
    data.Right = info.rcWork.Right;
    data.Bottom = info.rcWork.Bottom;
    data.DpiX = dx;
    data.DpiY = dy;
    return data;
  }
  public static BatteryMenuMonitorData GetMonitorForPoint(int x, int y) {
    try {
      POINT point = new POINT();
      point.X = x;
      point.Y = y;
      return FromHandle(MonitorFromPoint(point, 2));
    }
    catch { return null; }
  }
  public static BatteryMenuMonitorData GetCursorMonitor() {
    try {
      POINT point;
      if (!GetCursorPos(out point)) { return null; }
      return FromHandle(MonitorFromPoint(point, 2));
    }
    catch { return null; }
  }
  public static BatteryMenuMonitorData GetMonitorForWindow(IntPtr hwnd) {
    try {
      if (hwnd == IntPtr.Zero) { return null; }
      return FromHandle(MonitorFromWindow(hwnd, 2));
    }
    catch { return null; }
  }
  public static BatteryMenuMonitorData GetPrimaryMonitor() {
    return GetMonitorForPoint(0, 0);
  }
}
'@
[BatteryMenuDpi]::Enable()
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

$script:InitialConfigResult = Read-PowerSettingsFile -Path $SettingsPath
if ($script:InitialConfigResult.Success) {
  $watts = [double]$script:InitialConfigResult.MaximumTargetWatts
  $autoAdjust = [bool]$script:InitialConfigResult.AutoAdjust
  $isCustom = [bool]$script:InitialConfigResult.IsCustom
}
else {
  $watts = $script:WattsDefault
  $autoAdjust = $true
  $isCustom = $false
}
$script:InitialLinkageResult = Read-LinkageSettingsFile -Path $LinkageSettingsPath
$selectedLinkageMode = if ($script:InitialLinkageResult.Success) { [string]$script:InitialLinkageResult.Mode } else { $script:LinkageModeManual }

$personalize = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction SilentlyContinue
$lightTheme = $null -eq $personalize -or $personalize.AppsUseLightTheme -ne 0
if ($lightTheme) {
  $windowBrush = '#FFF9F9F9'
  $cardBrush = '#FFFFFFFF'
  $buttonBrush = '#BFFFFFFF'
  $inputBrush = '#DFFFFFFF'
  $textBrush = '#FF1B1B1B'
  $secondaryBrush = '#FF616161'
  $borderBrush = '#26000000'
  $toggleOffBrush = '#52000000'
  $trackBrush = '#33000000'
}
else {
  $windowBrush = '#FF202020'
  $cardBrush = '#FF2D2D2D'
  $buttonBrush = '#18FFFFFF'
  $inputBrush = '#18FFFFFF'
  $textBrush = '#FFFFFFFF'
  $secondaryBrush = '#FFCFCFCF'
  $borderBrush = '#30FFFFFF'
  $toggleOffBrush = '#52FFFFFF'
  $trackBrush = '#40FFFFFF'
}
$accentBrush = '#FF0078D4'
$dwm = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\DWM' -ErrorAction SilentlyContinue
if ($null -ne $dwm -and $null -ne $dwm.AccentColor) {
  $accentValue = [uint32]$dwm.AccentColor
  $r = $accentValue -band 0xFF
  $g = ($accentValue -shr 8) -band 0xFF
  $b = ($accentValue -shr 16) -band 0xFF
  $accentBrush = '#FF{0:X2}{1:X2}{2:X2}' -f $r, $g, $b
}
$logoUri = ''
if (Test-Path -LiteralPath $LogoPath) { $logoUri = ([System.Uri]$LogoPath).AbsoluteUri }

$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="WidthAndHeight" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" ResizeMode="NoResize" ShowInTaskbar="False" Topmost="True"
        Opacity="0" WindowStartupLocation="Manual"
        UseLayoutRounding="True" SnapsToDevicePixels="True" TextOptions.TextFormattingMode="Display"
        FontFamily="Microsoft YaHei UI" Foreground="$textBrush">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="$textBrush"/>
      <Setter Property="Background" Value="$buttonBrush"/>
      <Setter Property="BorderBrush" Value="$borderBrush"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="12,0"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="ButtonBorder" CornerRadius="6" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="ButtonBorder" Property="Opacity" Value="0.78"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="ButtonBorder" Property="Opacity" Value="0.45"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="PrimaryButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="$accentBrush"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="BorderBrush" Value="$accentBrush"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style TargetType="Slider">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="$accentBrush"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Slider">
            <Grid Height="30" Background="Transparent">
              <Track x:Name="PART_Track" Height="20" VerticalAlignment="Center">
                <Track.DecreaseRepeatButton>
                  <RepeatButton Focusable="False" Command="{x:Static Slider.DecreaseLarge}">
                    <RepeatButton.Template>
                      <ControlTemplate TargetType="RepeatButton">
                        <Border Height="4" CornerRadius="2" VerticalAlignment="Center" Background="$accentBrush"/>
                      </ControlTemplate>
                    </RepeatButton.Template>
                  </RepeatButton>
                </Track.DecreaseRepeatButton>
                <Track.IncreaseRepeatButton>
                  <RepeatButton Focusable="False" Command="{x:Static Slider.IncreaseLarge}">
                    <RepeatButton.Template>
                      <ControlTemplate TargetType="RepeatButton">
                        <Border Height="4" CornerRadius="2" VerticalAlignment="Center" Background="$trackBrush"/>
                      </ControlTemplate>
                    </RepeatButton.Template>
                  </RepeatButton>
                </Track.IncreaseRepeatButton>
                <Track.Thumb>
                  <Thumb Width="20" Height="20" Focusable="False">
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb">
                        <Grid Width="20" Height="20" Background="Transparent">
                          <Ellipse x:Name="ThumbOuter" Width="20" Height="20" Fill="$accentBrush"/>
                          <Ellipse Width="8" Height="8" Fill="White"/>
                        </Grid>
                        <ControlTemplate.Triggers>
                          <Trigger Property="IsDragging" Value="True">
                            <Setter TargetName="ThumbOuter" Property="Opacity" Value="0.82"/>
                          </Trigger>
                        </ControlTemplate.Triggers>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <ScrollViewer x:Name="MenuScroll" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                Focusable="False" Background="Transparent">
  <Border x:Name="RootBorder" Width="388" CornerRadius="10" Background="$windowBrush" BorderBrush="$borderBrush" BorderThickness="1">
    <Border.LayoutTransform>
      <ScaleTransform x:Name="MenuScale" ScaleX="0.85" ScaleY="0.85"/>
    </Border.LayoutTransform>
    <Grid x:Name="RootGrid" Margin="18,14,18,18">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <Grid x:Name="HeaderGrid" Grid.Row="0" Height="34">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Image Grid.Column="0" Source="$logoUri" Width="28" Height="28" RenderOptions.BitmapScalingMode="HighQuality"/>
        <StackPanel Grid.Column="1" Margin="10,0,0,0" VerticalAlignment="Center">
          <TextBlock Text="PowerSavingPlan" FontSize="14" FontWeight="SemiBold"/>
        </StackPanel>
        <Button x:Name="CloseButton" Grid.Column="2" Width="32" Height="32" Padding="0" Background="Transparent" BorderThickness="0" ToolTip="关闭">
          <Viewbox Width="14" Height="14">
            <Path Data="M 2,2 L 10,10 M 10,2 L 2,10" Stroke="$textBrush" StrokeThickness="1.3"
                  StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
          </Viewbox>
        </Button>
      </Grid>

      <Border x:Name="SummaryCard" Grid.Row="1" Margin="0,12,0,0" Padding="14,12" CornerRadius="8" Background="$cardBrush" BorderBrush="$borderBrush" BorderThickness="1">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <TextBlock Grid.Row="0" Text="当前功耗软上限" FontSize="12" FontWeight="SemiBold" Foreground="$textBrush"/>
          <TextBlock x:Name="CapText" Grid.Row="1" Margin="0,2,0,0" Text="18 W" FontSize="34" FontWeight="SemiBold"/>
          <TextBlock x:Name="RuntimeText" Grid.Row="2" Margin="0,3,0,0" Text="设置将在下次开启省电时使用" FontSize="11" Foreground="$secondaryBrush" TextWrapping="Wrap"/>
          <TextBlock x:Name="ConfigStatusText" Grid.Row="3" Margin="0,3,0,0" Text="省电未运行，保存后将在下次开启生效" FontSize="11" Foreground="$secondaryBrush" TextWrapping="Wrap"/>
        </Grid>
      </Border>

      <Grid x:Name="WattSection" Grid.Row="2" Margin="14,12,14,0">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <Grid Grid.Row="0">
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <TextBlock Grid.Column="0" Text="功耗上限" FontSize="13" FontWeight="SemiBold" VerticalAlignment="Center"/>
          <Button x:Name="CustomButton" Grid.Column="1" Height="24" MinWidth="82" Padding="7,0" FontSize="10" VerticalAlignment="Center" Content="功耗自定义"/>
        </Grid>
        <Slider x:Name="WattSlider" Grid.Row="1" Margin="0,7,0,0" Minimum="12" Maximum="24" Value="18"
                TickFrequency="2" TickPlacement="None" IsSnapToTickEnabled="True" Height="30"/>
        <Canvas x:Name="TickCanvas" Grid.Row="2" Margin="0,-2,0,0" Height="16" ClipToBounds="False">
          <TextBlock Tag="12" Text="12" Width="30" TextAlignment="Center" FontSize="10" Foreground="$secondaryBrush"/>
          <TextBlock Tag="14" Text="14" Width="30" TextAlignment="Center" FontSize="10" Foreground="$secondaryBrush"/>
          <TextBlock Tag="16" Text="16" Width="30" TextAlignment="Center" FontSize="10" Foreground="$secondaryBrush"/>
          <TextBlock Tag="18" Text="18" Width="30" TextAlignment="Center" FontSize="10" Foreground="$secondaryBrush"/>
          <TextBlock Tag="20" Text="20" Width="30" TextAlignment="Center" FontSize="10" Foreground="$secondaryBrush"/>
          <TextBlock Tag="22" Text="22" Width="30" TextAlignment="Center" FontSize="10" Foreground="$secondaryBrush"/>
          <TextBlock Tag="24" Text="24" Width="30" TextAlignment="Center" FontSize="10" Foreground="$secondaryBrush"/>
        </Canvas>
      </Grid>

      <Border x:Name="CustomPanel" Grid.Row="3" Margin="0,10,0,0"
              Padding="10,9" CornerRadius="7" Background="$windowBrush" BorderBrush="$borderBrush" BorderThickness="1"
              Visibility="Collapsed">
        <Grid>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="52"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <TextBox x:Name="CustomWatts" Grid.Row="0" Grid.Column="0" Width="52" Height="30" Padding="2,0"
                   VerticalContentAlignment="Center" TextAlignment="Center" Focusable="True" IsTabStop="True"
                   Background="$inputBrush" Foreground="$textBrush" CaretBrush="$textBrush" BorderBrush="$borderBrush" FontSize="13"/>
          <TextBlock Grid.Row="0" Grid.Column="1" Margin="6,0,8,0" VerticalAlignment="Center" Text="W" FontSize="12" Foreground="$secondaryBrush"/>
          <Button x:Name="CustomAccept" Grid.Row="0" Grid.Column="2" Height="30" MinWidth="52" Padding="8,0" FontSize="11"
                  HorizontalAlignment="Right" VerticalAlignment="Center" Content="确定"/>
          <TextBlock x:Name="CustomError" Grid.Row="1" Grid.Column="0" Grid.ColumnSpan="3" Margin="0,6,0,0"
                     Foreground="#FFD13438" FontSize="10" Visibility="Collapsed" TextWrapping="Wrap" Text="请输入有效的瓦数。"/>
        </Grid>
      </Border>

      <Border x:Name="AutoCard" Grid.Row="4" Margin="0,12,0,0" Padding="14,11" CornerRadius="8" Background="$cardBrush" BorderBrush="$borderBrush" BorderThickness="1">
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <StackPanel Grid.Column="0" VerticalAlignment="Center">
            <TextBlock Text="自动调节" FontSize="13" FontWeight="SemiBold"/>
            <TextBlock Text="在所选瓦数以内，按电量和负载分配资源" Margin="0,3,10,0" FontSize="11" Foreground="$secondaryBrush"/>
          </StackPanel>
          <CheckBox x:Name="AutoToggle" Grid.Column="1" Width="44" Height="24" Cursor="Hand" VerticalAlignment="Center">
            <CheckBox.Template>
              <ControlTemplate TargetType="CheckBox">
                <Border x:Name="ToggleTrack" Width="44" Height="24" CornerRadius="12" Background="$toggleOffBrush">
                  <Ellipse x:Name="ToggleThumb" Width="16" Height="16" Margin="4" HorizontalAlignment="Left" Fill="White"/>
                </Border>
                <ControlTemplate.Triggers>
                  <Trigger Property="IsChecked" Value="True">
                    <Setter TargetName="ToggleTrack" Property="Background" Value="$accentBrush"/>
                    <Setter TargetName="ToggleThumb" Property="HorizontalAlignment" Value="Right"/>
                  </Trigger>
                </ControlTemplate.Triggers>
              </ControlTemplate>
            </CheckBox.Template>
          </CheckBox>
        </Grid>
      </Border>

      <Border x:Name="LinkageCard" Grid.Row="5" Margin="0,12,0,0" Padding="14,11" CornerRadius="8" Background="$cardBrush" BorderBrush="$borderBrush" BorderThickness="1">
        <StackPanel>
          <TextBlock Text="运行模式" FontSize="13" FontWeight="SemiBold"/>
          <TextBlock x:Name="LinkageHint" Margin="0,3,0,0" FontSize="11" Foreground="$secondaryBrush" TextWrapping="Wrap" Text="仅使用 -On / -Off 控制，不读取供电状态；外部切走方案时重新应用。"/>
          <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
            <RadioButton x:Name="ModeManualRadio" Content="纯手动" GroupName="LinkageMode" Margin="0,0,16,0" FontSize="12" Foreground="$textBrush" Cursor="Hand" IsChecked="True"/>
            <RadioButton x:Name="ModeToolboxRadio" Content="工具箱联动" GroupName="LinkageMode" FontSize="12" Foreground="$textBrush" Cursor="Hand"/>
          </StackPanel>
          <TextBlock x:Name="LinkageModeStatus" Margin="0,6,0,0" FontSize="10" Foreground="$secondaryBrush" TextWrapping="Wrap" Text="当前设置：纯手动（下次开启生效）"/>
        </StackPanel>
      </Border>
      <Grid x:Name="FooterGrid" Grid.Row="6" Margin="0,12,0,0" HorizontalAlignment="Right">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <Button x:Name="CancelButton" Grid.Column="0" Margin="0,0,8,0" Height="36" MinWidth="82" Padding="12,0" VerticalContentAlignment="Center" Content="取消"/>
        <Button x:Name="SaveButton" Grid.Column="1" Style="{StaticResource PrimaryButton}" Height="36" MinWidth="96" Padding="12,0" VerticalContentAlignment="Center" Content="保存设置"/>
      </Grid>
    </Grid>
  </Border>
  </ScrollViewer>
</Window>
"@

$window = [Windows.Markup.XamlReader]::Parse($xaml)
$menuScroll = $window.FindName('MenuScroll')
$rootBorder = $window.FindName('RootBorder')
$rootGrid = $window.FindName('RootGrid')
$menuScale = $window.FindName('MenuScale')
$summaryCard = $window.FindName('SummaryCard')
$capText = $window.FindName('CapText')
$runtimeText = $window.FindName('RuntimeText')
$configStatusText = $window.FindName('ConfigStatusText')
$wattSection = $window.FindName('WattSection')
$wattSlider = $window.FindName('WattSlider')
$tickCanvas = $window.FindName('TickCanvas')
$customButton = $window.FindName('CustomButton')
$customPanel = $window.FindName('CustomPanel')
$customWatts = $window.FindName('CustomWatts')
$customAccept = $window.FindName('CustomAccept')
$customError = $window.FindName('CustomError')
$autoCard = $window.FindName('AutoCard')
$autoToggle = $window.FindName('AutoToggle')
$linkageCard = $window.FindName('LinkageCard')
$linkageHint = $window.FindName('LinkageHint')
$modeManualRadio = $window.FindName('ModeManualRadio')
$modeToolboxRadio = $window.FindName('ModeToolboxRadio')
$linkageModeStatus = $window.FindName('LinkageModeStatus')
$footerGrid = $window.FindName('FooterGrid')
$saveButton = $window.FindName('SaveButton')
$cancelButton = $window.FindName('CancelButton')
$closeButton = $window.FindName('CloseButton')
$headerGrid = $window.FindName('HeaderGrid')
$script:windowHandle = [IntPtr]::Zero
$window.Add_SourceInitialized({
  try {
    $helper = New-Object System.Windows.Interop.WindowInteropHelper($window)
    $script:windowHandle = $helper.Handle
  }
  catch { $script:windowHandle = [IntPtr]::Zero }
})
$script:selectedWatts = $watts
$script:customMode = $isCustom
$script:selectedLinkageMode = $selectedLinkageMode
$script:savedLinkageMode = $selectedLinkageMode
$script:LinkageLoadErrorMessage = if ($script:InitialLinkageResult.Success) { '' } else { [string]$script:InitialLinkageResult.ErrorMessage }
$script:CurrentConfigResult = $script:InitialConfigResult
$script:PendingSaveActive = $false
$script:PendingSaveTimedOut = $false
$script:PendingSaveSince = $null
$script:PendingSaveTimeoutSeconds = 15
$script:AutoCloseDueAt = $null
$script:LoadingSettings = $true
$script:ConfigStatusTimer = $null

$customWatts.MaxLength = $script:WattsMaxTextLength
$wattSlider.Value = [math]::Max(12, [math]::Min(24, $watts))
$autoToggle.IsChecked = $autoAdjust
$customWatts.Text = Format-Watts $watts
if ($script:selectedLinkageMode -eq $script:LinkageModeToolbox) { $modeToolboxRadio.IsChecked = $true }
else { $modeManualRadio.IsChecked = $true }
$linkageHint.Text = Get-LinkageModeHint -Mode $script:selectedLinkageMode
$script:LoadingSettings = $false

function Update-Display {
  $capText.Text = (Format-Watts $script:selectedWatts) + ' W'
  $customError.Visibility = 'Collapsed'
}

function Update-TickPositions {
  if ($wattSlider.ActualWidth -le 20) { return }
  $thumbWidth = 20.0
  $usableWidth = $wattSlider.ActualWidth - $thumbWidth
  foreach ($label in $tickCanvas.Children) {
    $tickValue = [double]$label.Tag
    $fraction = ($tickValue - 12.0) / 12.0
    $center = ($thumbWidth / 2) + ($usableWidth * $fraction)
    [System.Windows.Controls.Canvas]::SetLeft($label, $center - ($label.Width / 2))
  }
}

function Load-PowerSettingsFromDisk {
  $result = Read-PowerSettingsFile -Path $SettingsPath
  $script:LoadingSettings = $true
  try {
    if ($result.Success) {
      $script:selectedWatts = [double]$result.MaximumTargetWatts
      $script:customMode = [bool]$result.IsCustom
      $wattSlider.Value = [math]::Max(12, [math]::Min(24, [double]$result.MaximumTargetWatts))
      $autoToggle.IsChecked = [bool]$result.AutoAdjust
      $customWatts.Text = Format-Watts ([double]$result.MaximumTargetWatts)
    }
    else {
      $script:selectedWatts = [double]$script:WattsDefault
      $script:customMode = $false
      $wattSlider.Value = [math]::Max(12, [math]::Min(24, [double]$script:WattsDefault))
      $autoToggle.IsChecked = $true
      $customWatts.Text = Format-Watts ([double]$script:WattsDefault)
    }
    $customPanel.Visibility = 'Collapsed'
    $customError.Visibility = 'Collapsed'
    $script:CurrentConfigResult = $result
    Update-Display
  }
  finally {
    $script:LoadingSettings = $false
  }
  return $result
}

function Load-LinkageSettingsFromDisk {
  $result = Read-LinkageSettingsFile -Path $LinkageSettingsPath
  $mode = if ($result.Success) { [string]$result.Mode } else { $script:LinkageModeManual }
  $script:LinkageLoadErrorMessage = if ($result.Success) { '' } else { [string]$result.ErrorMessage }
  $script:LoadingSettings = $true
  try {
    $script:selectedLinkageMode = $mode
    $script:savedLinkageMode = $mode
    if ($mode -eq $script:LinkageModeToolbox) { $modeToolboxRadio.IsChecked = $true }
    else { $modeManualRadio.IsChecked = $true }
    $linkageHint.Text = Get-LinkageModeHint -Mode $mode
    if (-not $result.Success) {
      $linkageModeStatus.Text = '联动设置无效，已按纯手动处理：' + [string]$result.ErrorMessage
    }
    else {
      $linkageModeStatus.Text = '当前设置：' + (Get-LinkageModeLabel -Mode $mode) + '（下次开启生效）'
    }
  }
  finally {
    $script:LoadingSettings = $false
  }
  return $result
}

function Get-StateLinkageMode {
  param([AllowNull()][object]$State)
  if ($null -eq $State) { return $script:LinkageModeManual }
  $prop = $State.PSObject.Properties['AppliedLinkageMode']
  if ($null -eq $prop -or $null -eq $prop.Value) { return $script:LinkageModeManual }
  $normalized = ConvertTo-LinkageMode -Mode $prop.Value
  if ($null -eq $normalized) { return $script:LinkageModeManual }
  return [string]$normalized
}

function Set-LinkageStatusText {
  param([string]$Text)
  $newText = [string]$Text
  if ($linkageModeStatus.Text -eq $newText) { return }
  $linkageModeStatus.Text = $newText
  if ($window.IsVisible -and -not $script:isClosing) {
    Request-MenuLayoutRefresh
  }
}

function Update-LinkageModeDisplay {
  param([AllowNull()][object]$Snapshot)
  if (-not [string]::IsNullOrWhiteSpace($script:LinkageLoadErrorMessage)) {
    Set-LinkageStatusText -Text ('联动设置无效，已按纯手动处理：' + $script:LinkageLoadErrorMessage)
    return
  }
  $selectedLabel = Get-LinkageModeLabel -Mode $script:selectedLinkageMode
  $savedLabel = Get-LinkageModeLabel -Mode $script:savedLinkageMode
  $unsaved = ($script:selectedLinkageMode -ne $script:savedLinkageMode)
  if ($null -ne $Snapshot -and $Snapshot.ReadOk -and $Snapshot.WorkerAlive -and $null -ne $Snapshot.State) {
    $appliedMode = Get-StateLinkageMode -State $Snapshot.State
    $appliedLabel = Get-LinkageModeLabel -Mode $appliedMode
    if ($unsaved) {
      Set-LinkageStatusText -Text ('已修改未保存：' + $selectedLabel + '（后台当前：' + $appliedLabel + '）')
    }
    elseif ($appliedMode -eq $script:selectedLinkageMode) {
      Set-LinkageStatusText -Text ('后台已生效：' + $selectedLabel)
    }
    else {
      Set-LinkageStatusText -Text ('已保存，等待后台应用：' + $selectedLabel + '（后台当前：' + $appliedLabel + '）')
    }
  }
  elseif ($unsaved) {
    Set-LinkageStatusText -Text ('已修改未保存：' + $selectedLabel + '（下次开启生效）')
  }
  else {
    Set-LinkageStatusText -Text ('当前设置：' + $savedLabel + '（下次开启生效）')
  }
}

function Get-UiRuntimeSnapshot {
  $exists = Test-Path -LiteralPath $StatePath
  $stateObject = $null
  $readOk = $false
  if ($exists) {
    # 后台状态由 worker 原子替换，读取遇到瞬时占用时短暂重试，避免界面闪烁为“未运行”。
    for ($attempt = 0; $attempt -lt 4 -and -not $readOk; $attempt++) {
      try {
        if (-not (Test-Path -LiteralPath $StatePath)) { $exists = $false; break }
        $stateObject = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $stateObject) { $readOk = $true }
      }
      catch { }
      if (-not $readOk -and $attempt -lt 3) { Start-Sleep -Milliseconds 30 }
    }
  }
  if (-not $exists -and -not $readOk) { $exists = Test-Path -LiteralPath $StatePath }
  $workerAlive = $false
  if ($readOk) {
    $workerAlive = Test-PowerSettingsWorkerAlive -State $stateObject
  }
  return [pscustomobject]@{
    Exists = $exists
    ReadOk = $readOk
    State = $stateObject
    WorkerAlive = $workerAlive
  }
}

function Update-ConfigStatusDisplay {
  $snapshot = Get-UiRuntimeSnapshot
  if ($snapshot.Exists -and -not $snapshot.ReadOk) {
    # 状态文件存在但暂时无法解析时保留上一次显示和保存等待状态，下一轮再刷新。
    return
  }
  if ($snapshot.ReadOk) {
    try {
      Set-RuntimeStatusText -Text (Get-RuntimeStatusText -State $snapshot.State)
    }
    catch { }
  }
  elseif (-not $script:PendingSaveActive) {
    Set-RuntimeStatusText -Text '省电未运行，设置将在下次开启时使用'
  }
  Update-LinkageModeDisplay -Snapshot $snapshot

  if ($null -eq $script:CurrentConfigResult) {
    $script:CurrentConfigResult = Read-PowerSettingsFile -Path $SettingsPath
  }

  $waitSeconds = 0.0
  if ($script:PendingSaveActive -and $null -ne $script:PendingSaveSince) {
    $waitSeconds = ((Get-Date) - $script:PendingSaveSince).TotalSeconds
  }
  if ($script:PendingSaveTimedOut) {
    $waitSeconds = $script:PendingSaveTimeoutSeconds
  }

  $statusResult = Get-PowerSettingsReceiptStatus -Settings $script:CurrentConfigResult -State $snapshot.State -StateExists $snapshot.Exists -WorkerAlive $snapshot.WorkerAlive -WaitSeconds $waitSeconds -TimeoutSeconds $script:PendingSaveTimeoutSeconds
  $statusText = [string]$statusResult.Text
  if ($script:PendingSaveActive -and $statusResult.Status -eq 'Idle' -and $snapshot.Exists -and -not $snapshot.WorkerAlive) {
    $statusText = '省电已停止，设置将在下次开启时生效'
  }
  $linkagePending = $false
  if ($snapshot.ReadOk -and $snapshot.WorkerAlive -and $null -ne $snapshot.State) {
    $appliedForPending = Get-StateLinkageMode -State $snapshot.State
    if ($appliedForPending -ne $script:selectedLinkageMode) { $linkagePending = $true }
  }
  if ($script:PendingSaveActive -and $linkagePending) {
    if ($waitSeconds -ge $script:PendingSaveTimeoutSeconds) {
      $statusText = '等待后台应用运行模式（设置已保存，可稍后重新打开查看）'
      $statusResult = [pscustomobject]@{ Status = 'Timeout'; Text = $statusText }
    }
    elseif ($statusResult.Status -eq 'Applied' -or $statusResult.Status -eq 'Waiting') {
      $statusText = '已保存，等待后台应用运行模式…'
      $statusResult = [pscustomobject]@{ Status = 'Waiting'; Text = $statusText }
    }
  }
  Set-ConfigStatusText -Text $statusText

  if ($script:PendingSaveActive) {
    if ($statusResult.Status -eq 'Applied') {
      if (-not $script:PendingSaveTimedOut -and $null -eq $script:AutoCloseDueAt) {
        $script:AutoCloseDueAt = (Get-Date).AddMilliseconds(800)
      }
    }
    elseif ($statusResult.Status -eq 'ApplyFailed' -or $statusResult.Status -eq 'UnknownLegacy') {
      $script:PendingSaveActive = $false
      $script:PendingSaveTimedOut = $false
      $script:PendingSaveSince = $null
      $saveButton.Content = '保存设置'
      $saveButton.IsEnabled = $true
    }
    elseif ($statusResult.Status -eq 'Timeout') {
      if (-not $script:PendingSaveTimedOut) {
        $script:PendingSaveTimedOut = $true
        $saveButton.Content = '保存设置'
        $saveButton.IsEnabled = $true
      }
    }
    elseif ($statusResult.Status -eq 'Idle') {
      $script:PendingSaveActive = $false
      $script:PendingSaveSince = $null
      $saveButton.Content = '保存设置'
      $saveButton.IsEnabled = $true
      if ($snapshot.Exists) {
        Set-ConfigStatusText -Text '省电已停止，设置将在下次开启时生效'
      }
    }
  }

  if ($null -ne $script:AutoCloseDueAt -and (Get-Date) -ge $script:AutoCloseDueAt) {
    $script:AutoCloseDueAt = $null
    Close-PowerMenu
  }
}

function Reset-ConfigSaveState {
  $script:PendingSaveActive = $false
  $script:PendingSaveTimedOut = $false
  $script:PendingSaveSince = $null
  $script:AutoCloseDueAt = $null
  $saveButton.Content = '保存设置'
  $saveButton.IsEnabled = $true
  $cancelButton.IsEnabled = $true
}

$script:isClosing = $false
$script:isOpen = $false
$script:suppressLayoutRefresh = $false
$script:finalLeft = 0.0
$script:finalTop = 0.0
$script:baseMenuWidth = $script:MenuLayoutBaseWidth
$script:normalBaseMenuHeight = 0.0
$script:compactBaseMenuHeight = 0.0
$script:menuMetricsReady = $false
$script:compactLayoutActive = $false
$script:compactLayoutApplied = $false
$script:currentMonitorInfo = $null
$script:currentLayoutMetrics = $null
$script:currentWindowBounds = $null
$script:customPanelAnchorLeft = $null
$script:customPanelAnchorBottom = $null

function Set-CompactLayout {
  param([bool]$Enabled)
  if ($script:compactLayoutApplied -and $script:compactLayoutActive -eq $Enabled) { return }
  if ($Enabled) {
    $rootGrid.Margin = [System.Windows.Thickness]::new(12.0, 10.0, 12.0, 12.0)
    $headerGrid.Height = 30.0
    $summaryCard.Margin = [System.Windows.Thickness]::new(0.0, 8.0, 0.0, 0.0)
    $summaryCard.Padding = [System.Windows.Thickness]::new(10.0, 10.0, 10.0, 10.0)
    $wattSection.Margin = [System.Windows.Thickness]::new(8.0, 8.0, 8.0, 0.0)
    $autoCard.Margin = [System.Windows.Thickness]::new(0.0, 8.0, 0.0, 0.0)
    $autoCard.Padding = [System.Windows.Thickness]::new(10.0, 9.0, 10.0, 9.0)
    $linkageCard.Margin = [System.Windows.Thickness]::new(0.0, 8.0, 0.0, 0.0)
    $linkageCard.Padding = [System.Windows.Thickness]::new(10.0, 9.0, 10.0, 9.0)
    $customPanel.Margin = [System.Windows.Thickness]::new(0.0, 8.0, 0.0, 0.0)
    $footerGrid.Margin = [System.Windows.Thickness]::new(0.0, 8.0, 0.0, 0.0)
  }
  else {
    $rootGrid.Margin = [System.Windows.Thickness]::new(18.0, 14.0, 18.0, 18.0)
    $headerGrid.Height = 34.0
    $summaryCard.Margin = [System.Windows.Thickness]::new(0.0, 12.0, 0.0, 0.0)
    $summaryCard.Padding = [System.Windows.Thickness]::new(14.0, 12.0, 14.0, 12.0)
    $wattSection.Margin = [System.Windows.Thickness]::new(14.0, 12.0, 14.0, 0.0)
    $autoCard.Margin = [System.Windows.Thickness]::new(0.0, 12.0, 0.0, 0.0)
    $autoCard.Padding = [System.Windows.Thickness]::new(14.0, 11.0, 14.0, 11.0)
    $linkageCard.Margin = [System.Windows.Thickness]::new(0.0, 12.0, 0.0, 0.0)
    $linkageCard.Padding = [System.Windows.Thickness]::new(14.0, 11.0, 14.0, 11.0)
    $customPanel.Margin = [System.Windows.Thickness]::new(0.0, 10.0, 0.0, 0.0)
    $footerGrid.Margin = [System.Windows.Thickness]::new(0.0, 12.0, 0.0, 0.0)
  }
  $script:compactLayoutApplied = $true
  $script:compactLayoutActive = $Enabled
}

function Initialize-MenuMetrics {
  if ($script:menuMetricsReady) { return }
  # 在窗口不可见时测量正常/紧凑两种100%布局高度，作为各种DPI和分辨率下的统一基准。
  $oldScaleX = $menuScale.ScaleX
  $oldScaleY = $menuScale.ScaleY
  $menuScale.ScaleX = 1.0
  $menuScale.ScaleY = 1.0
  $measureSize = [System.Windows.Size]::new($script:baseMenuWidth, [double]::PositiveInfinity)

  Set-CompactLayout -Enabled $false
  $window.UpdateLayout()
  $rootBorder.Measure($measureSize)
  $normalHeight = [double]$rootBorder.DesiredSize.Height
  if ($normalHeight -le 0) { $normalHeight = [double]$rootBorder.ActualHeight }
  if ($normalHeight -le 0) { $normalHeight = [double]$script:MenuLayoutDefaultHeight }

  Set-CompactLayout -Enabled $true
  $window.UpdateLayout()
  $rootBorder.Measure($measureSize)
  $compactHeight = [double]$rootBorder.DesiredSize.Height
  if ($compactHeight -le 0) { $compactHeight = [double]$rootBorder.ActualHeight }
  if ($compactHeight -le 0 -or $compactHeight -gt $normalHeight) { $compactHeight = $normalHeight }

  Set-CompactLayout -Enabled $false
  $menuScale.ScaleX = $oldScaleX
  $menuScale.ScaleY = $oldScaleY
  $script:normalBaseMenuHeight = $normalHeight
  $script:compactBaseMenuHeight = $compactHeight
  $script:menuMetricsReady = $true
  $window.UpdateLayout()
}

function Get-MenuMonitorInfo {
  param([ValidateSet('Open', 'Current')][string]$Mode = 'Open')
  $data = $null
  try {
    if ($Mode -eq 'Current' -and $script:windowHandle -ne [IntPtr]::Zero) {
      $data = [BatteryMenuDpi]::GetMonitorForWindow($script:windowHandle)
    }
    elseif ($Mode -eq 'Open') {
      $data = [BatteryMenuDpi]::GetCursorMonitor()
    }
    if ($null -eq $data) { $data = [BatteryMenuDpi]::GetPrimaryMonitor() }
  }
  catch { $data = $null }
  if ($null -ne $data) {
    $physicalLeft = [int]$data.Left
    $physicalTop = [int]$data.Top
    $physicalWidth = [int]$data.Right - [int]$data.Left
    $physicalHeight = [int]$data.Bottom - [int]$data.Top
    $dpiX = [double]$data.DpiX
    $dpiY = [double]$data.DpiY
    if ($physicalWidth -gt 0 -and $physicalHeight -gt 0) {
      $workArea = New-MenuDipWorkArea -Left ([double]$physicalLeft) -Top ([double]$physicalTop) -Width ([double]$physicalWidth) -Height ([double]$physicalHeight) -DpiX $dpiX -DpiY $dpiY
      return [pscustomobject]@{
        WorkArea = $workArea
        PhysicalLeft = $physicalLeft
        PhysicalTop = $physicalTop
        PhysicalWidth = $physicalWidth
        PhysicalHeight = $physicalHeight
        DpiX = $dpiX
        DpiY = $dpiY
        IsFallback = $false
      }
    }
  }
  $area = [System.Windows.SystemParameters]::WorkArea
  $fallbackArea = [pscustomobject]@{
    Left = [double]$area.Left
    Top = [double]$area.Top
    Width = [double]$area.Width
    Height = [double]$area.Height
    Right = [double]$area.Right
    Bottom = [double]$area.Bottom
    DpiX = 96.0
    DpiY = 96.0
  }
  return [pscustomobject]@{
    WorkArea = $fallbackArea
    PhysicalLeft = 0
    PhysicalTop = 0
    PhysicalWidth = 0
    PhysicalHeight = 0
    DpiX = 96.0
    DpiY = 96.0
    IsFallback = $true
  }
}

function Apply-MenuLayoutMetrics {
  param([Parameter(Mandatory = $true)][object]$Metrics)
  Set-CompactLayout -Enabled ([bool]$Metrics.UseCompact)
  $menuScale.ScaleX = [double]$Metrics.Scale
  $menuScale.ScaleY = [double]$Metrics.Scale
  $menuScroll.MaxWidth = [double]$Metrics.MaxWindowWidth
  $menuScroll.MaxHeight = [double]$Metrics.MaxWindowHeight
  $window.MaxWidth = [double]$Metrics.MaxWindowWidth
  $window.MaxHeight = [double]$Metrics.MaxWindowHeight
  $window.UpdateLayout()
  $actualWidth = [double]$window.ActualWidth
  $actualHeight = [double]$window.ActualHeight
  if ([double]::IsNaN($actualWidth) -or [double]::IsInfinity($actualWidth) -or $actualWidth -le 0) { $actualWidth = [double]$Metrics.WindowWidth }
  if ([double]::IsNaN($actualHeight) -or [double]::IsInfinity($actualHeight) -or $actualHeight -le 0) { $actualHeight = [double]$Metrics.WindowHeight }
  if ($actualWidth -gt [double]$Metrics.MaxWindowWidth) { $actualWidth = [double]$Metrics.MaxWindowWidth }
  if ($actualHeight -gt [double]$Metrics.MaxWindowHeight) { $actualHeight = [double]$Metrics.MaxWindowHeight }
  return [pscustomobject]@{ Width = $actualWidth; Height = $actualHeight }
}

function Update-MenuLayout {
  param(
    [ValidateSet('BottomRight', 'Preserve', 'PreserveBottom')][string]$PositionMode = 'Preserve',
    [ValidateSet('Open', 'Current')][string]$MonitorMode = 'Current'
  )
  Initialize-MenuMetrics
  $monitor = Get-MenuMonitorInfo -Mode $MonitorMode
  $metrics = Get-MenuLayoutMetrics -WorkArea $monitor.WorkArea -BaseWidth $script:baseMenuWidth -NormalBaseHeight $script:normalBaseMenuHeight -CompactBaseHeight $script:compactBaseMenuHeight
  $size = Apply-MenuLayoutMetrics -Metrics $metrics
  $effectiveMode = $PositionMode
  $currentLeft = $null
  $currentTop = $null
  $currentBottom = $null
  if ($window.IsVisible) {
    if ($effectiveMode -eq 'PreserveBottom') {
      if ($null -ne $script:customPanelAnchorLeft -and $null -ne $script:customPanelAnchorBottom) {
        $candidateLeft = [double]$script:customPanelAnchorLeft
        $candidateBottom = [double]$script:customPanelAnchorBottom
        if (-not [double]::IsNaN($candidateLeft) -and -not [double]::IsInfinity($candidateLeft) -and -not [double]::IsNaN($candidateBottom) -and -not [double]::IsInfinity($candidateBottom)) {
          $currentLeft = $candidateLeft
          $currentBottom = $candidateBottom
        }
        else {
          $effectiveMode = 'Preserve'
        }
      }
      else {
        $effectiveMode = 'Preserve'
      }
    }
    if ($effectiveMode -eq 'Preserve') {
      $candidateLeft = [double]$window.Left
      $candidateTop = [double]$window.Top
      if (-not [double]::IsNaN($candidateLeft) -and -not [double]::IsInfinity($candidateLeft) -and -not [double]::IsNaN($candidateTop) -and -not [double]::IsInfinity($candidateTop)) {
        $currentLeft = $candidateLeft
        $currentTop = $candidateTop
      }
      else {
        $effectiveMode = 'BottomRight'
      }
    }
  }
  else {
    $effectiveMode = 'BottomRight'
  }
  if ($PositionMode -eq 'PreserveBottom') {
    $script:customPanelAnchorLeft = $null
    $script:customPanelAnchorBottom = $null
  }
  if ($effectiveMode -eq 'BottomRight') {
    $currentLeft = $null
    $currentTop = $null
    $currentBottom = $null
  }
  $position = Get-MenuWindowPosition -WorkArea $monitor.WorkArea -WindowWidth ([double]$size.Width) -WindowHeight ([double]$size.Height) -EdgeMargin $script:MenuLayoutEdgeMargin -Mode $effectiveMode -CurrentLeft $currentLeft -CurrentTop $currentTop -CurrentBottom $currentBottom
  $script:finalLeft = [double]$position.Left
  $script:finalTop = [double]$position.Top
  $script:currentMonitorInfo = $monitor
  $script:currentLayoutMetrics = $metrics
  $script:currentWindowBounds = $position
}

function Refresh-MenuLayout {
  param(
    [ValidateSet('BottomRight', 'Preserve', 'PreserveBottom')][string]$PositionMode = 'Preserve',
    [ValidateSet('Open', 'Current')][string]$MonitorMode = 'Current'
  )
  if ($script:isClosing) { return }
  Update-MenuLayout -PositionMode $PositionMode -MonitorMode $MonitorMode
  Update-TickPositions
  if ($window.IsVisible) {
    $window.BeginAnimation([System.Windows.Window]::LeftProperty, $null)
    $window.BeginAnimation([System.Windows.Window]::TopProperty, $null)
    $window.Left = $script:finalLeft
    $window.Top = $script:finalTop
  }
}

function Request-MenuLayoutRefresh {
  param(
    [ValidateSet('Preserve', 'PreserveBottom')][string]$PositionMode = 'Preserve'
  )
  if ($script:suppressLayoutRefresh -or $script:isClosing -or -not $window.IsVisible -or -not $script:isOpen) { return }
  if ($PositionMode -eq 'PreserveBottom') {
    $window.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::Render, [System.Action]{
      Refresh-MenuLayout -PositionMode 'PreserveBottom' -MonitorMode 'Current'
    }) | Out-Null
    return
  }
  $window.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::Render, [System.Action]{
    Refresh-MenuLayout
  }) | Out-Null
}

function Set-RuntimeStatusText {
  param([string]$Text)
  $newText = [string]$Text
  if ($runtimeText.Text -eq $newText) { return }
  $runtimeText.Text = $newText
  if ($window.IsVisible -and -not $script:isClosing) {
    Request-MenuLayoutRefresh
  }
}

function Set-ConfigStatusText {
  param([string]$Text)
  $newText = [string]$Text
  if ($configStatusText.Text -eq $newText) { return }
  $configStatusText.Text = $newText
  if ($window.IsVisible -and -not $script:isClosing) {
    Request-MenuLayoutRefresh
  }
}

function Close-PowerMenu {
  if ($script:isClosing) { return }
  $script:isClosing = $true
  $window.Topmost = $false
  $startLeft = $window.Left
  $fadeOut = New-Object System.Windows.Media.Animation.DoubleAnimation
  $fadeOut.From = $window.Opacity
  $fadeOut.To = 0.0
  $fadeOut.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(100))
  $slideOut = New-Object System.Windows.Media.Animation.DoubleAnimation
  $slideOut.From = $startLeft
  $slideOut.To = $startLeft + 24
  $slideOut.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(100))
  $ease = New-Object System.Windows.Media.Animation.QuadraticEase
  $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseIn
  $fadeOut.EasingFunction = $ease
  $slideOut.EasingFunction = $ease
  $fadeOut.Add_Completed({
    $customPanel.Visibility = 'Collapsed'
    if ($null -ne $script:ConfigStatusTimer) { $script:ConfigStatusTimer.Stop() }
    Reset-ConfigSaveState
    if ($TrayHost) {
      $window.Hide()
      $window.Opacity = 0
      $script:isOpen = $false
      $script:isClosing = $false
    }
    else {
      $window.Close()
    }
  })
  $window.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeOut)
  $window.BeginAnimation([System.Windows.Window]::LeftProperty, $slideOut)
}

$script:ConfigStatusTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:ConfigStatusTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$script:ConfigStatusTimer.Add_Tick({
  if ($window.IsVisible -and -not $script:isClosing) {
    Update-ConfigStatusDisplay
  }
})

function Set-LinkageSelectionFromUi {
  param([string]$Mode)
  $normalized = ConvertTo-LinkageMode -Mode $Mode
  if ($null -eq $normalized) { return }
  $script:selectedLinkageMode = $normalized
  $linkageHint.Text = Get-LinkageModeHint -Mode $normalized
  Request-MenuLayoutRefresh
  Update-LinkageModeDisplay -Snapshot (Get-UiRuntimeSnapshot)
}
$modeManualRadio.Add_Checked({
  if ($script:LoadingSettings -or $modeManualRadio.IsChecked -ne $true) { return }
  Set-LinkageSelectionFromUi -Mode $script:LinkageModeManual
})
$modeToolboxRadio.Add_Checked({
  if ($script:LoadingSettings -or $modeToolboxRadio.IsChecked -ne $true) { return }
  Set-LinkageSelectionFromUi -Mode $script:LinkageModeToolbox
})

$wattSlider.Add_ValueChanged({
  if ($script:LoadingSettings) { return }
  # 移动滑块会放弃尚未确认的自定义输入。
  [void](Set-CustomPanelExpanded -Expanded $false)
  Request-MenuLayoutRefresh
  $script:selectedWatts = [double]$wattSlider.Value
  $script:customMode = $false
  $customWatts.Text = Format-Watts $script:selectedWatts
  Update-Display
})

$wattSlider.Add_PreviewMouseLeftButtonDown({
  param($sender, $eventArgs)
  if ($eventArgs.ChangedButton -ne [System.Windows.Input.MouseButton]::Left) { return }
  $track = $wattSlider.Template.FindName('PART_Track', $wattSlider)
  if ($null -eq $track -or $null -eq $track.Thumb) { return }
  # 按在滑块圆点上时交给它自己拖动。
  $thumbPoint = $eventArgs.GetPosition($track.Thumb)
  if ($thumbPoint.X -ge 0 -and $thumbPoint.X -le $track.Thumb.ActualWidth -and $thumbPoint.Y -ge 0 -and $thumbPoint.Y -le $track.Thumb.ActualHeight) { return }
  # 按在滑轨其它位置时直接跳到所点档位（12~24W，每档 2W），不再一次只挪一档。
  $sliderWidth = $wattSlider.ActualWidth
  if ($sliderWidth -le 20) { return }
  $point = $eventArgs.GetPosition($wattSlider)
  $wattSlider.Value = ConvertTo-SliderSnappedWatts -X $point.X -TrackWidth $sliderWidth -ThumbWidth 20.0 -Minimum 12.0 -Maximum 24.0 -Step 2.0
  $eventArgs.Handled = $true
})

function ConvertTo-CustomWatts {
  param([string]$Text, [ref]$Value, [ref]$Reason)
  $parsedValue = 0.0
  $reasonText = ''
  if (ConvertTo-ValidWatts -Text $Text -Value ([ref]$parsedValue) -Reason ([ref]$reasonText)) {
    $Value.Value = $parsedValue
    return $true
  }
  if ($null -ne $Reason) { $Reason.Value = $reasonText }
  return $false
}

function Get-ProposedText {
  param([string]$Current, [int]$Start, [int]$Length, [string]$Insert)
  if ($null -eq $Current) { $Current = '' }
  if ($null -eq $Insert) { $Insert = '' }
  if ($Start -lt 0) { $Start = 0 }
  if ($Start -gt $Current.Length) { $Start = $Current.Length }
  if ($Length -lt 0) { $Length = 0 }
  if (($Start + $Length) -gt $Current.Length) { $Length = $Current.Length - $Start }
  return $Current.Substring(0, $Start) + $Insert + $Current.Substring($Start + $Length)
}

function Set-CustomPanelExpanded {
  param([bool]$Expanded)
  $isVisible = ($customPanel.Visibility -eq 'Visible')
  if ($isVisible -eq $Expanded) { return $false }
  if ($window.IsVisible -and $null -ne $script:currentWindowBounds) {
    $anchor = $script:currentWindowBounds
    $script:customPanelAnchorLeft = [double]$anchor.Left
    $script:customPanelAnchorBottom = [double]$anchor.Top + [double]$anchor.Height
  }
  else {
    $script:customPanelAnchorLeft = $null
    $script:customPanelAnchorBottom = $null
  }
  $script:suppressLayoutRefresh = $true
  try {
    if ($Expanded) {
      $customPanel.Visibility = 'Visible'
    }
    else {
      $customPanel.Visibility = 'Collapsed'
    }
    if ($window.IsVisible -and -not $script:isClosing) {
      Refresh-MenuLayout -PositionMode 'PreserveBottom' -MonitorMode 'Current'
    }
  }
  finally {
    $script:suppressLayoutRefresh = $false
  }
  return $true
}

function Confirm-CustomWatts {
  $parsedValue = 0.0
  $reason = ''
  if (-not (ConvertTo-CustomWatts -Text $customWatts.Text -Value ([ref]$parsedValue) -Reason ([ref]$reason))) {
    $customError.Text = if ([string]::IsNullOrWhiteSpace($reason)) { Get-WattsFormatHint } else { $reason }
    $customError.Visibility = 'Visible'
    Request-MenuLayoutRefresh
    [void][System.Windows.Input.Keyboard]::Focus($customWatts)
    $customWatts.SelectAll()
    return $false
  }
  $script:selectedWatts = $parsedValue
  $script:customMode = $true
  [void](Set-CustomPanelExpanded -Expanded $false)
  $window.Activate()
  Update-Display
  return $true
}

$customButton.Add_Click({
  if ($customPanel.Visibility -eq 'Visible') {
    [void](Set-CustomPanelExpanded -Expanded $false)
    return
  }
  $customWatts.Text = Format-Watts $script:selectedWatts
  $customError.Text = Get-WattsFormatHint
  $customError.Visibility = 'Collapsed'
  [void](Set-CustomPanelExpanded -Expanded $true)
  $window.Activate()
  $window.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::Input, [System.Action]{
    if ($customPanel.Visibility -eq 'Visible') {
      [void]$customWatts.Focus()
      [void][System.Windows.Input.Keyboard]::Focus($customWatts)
      $customWatts.SelectAll()
      try {
        if ($menuScroll.ScrollableHeight -gt 0) { $customPanel.BringIntoView() }
      } catch { }
    }
  }) | Out-Null
})
$customWatts.Add_TextChanged({
  if ($customPanel.Visibility -ne 'Visible') { return }
  # 输入过程只编辑文本，不更新主界面功耗或待保存值；点击“确定”后才确认。
  if ($customError.Visibility -ne 'Collapsed') {
    $customError.Visibility = 'Collapsed'
    Request-MenuLayoutRefresh
  }
})
$customWatts.Add_PreviewTextInput({
  param($sender, $eventArgs)
  if ($null -eq $eventArgs.Text -or $eventArgs.Text.Length -eq 0) { $eventArgs.Handled = $true; return }
  $proposed = Get-ProposedText -Current $sender.Text -Start $sender.SelectionStart -Length $sender.SelectionLength -Insert $eventArgs.Text
  if (-not (Test-WattsTypingText -Text $proposed)) { $eventArgs.Handled = $true }
})
$customWatts.AddHandler(
  [System.Windows.DataObject]::PastingEvent,
  [System.Windows.DataObjectPastingEventHandler]{
    param($sender, $eventArgs)
    try {
      if (-not $eventArgs.DataObject.GetDataPresent([System.Windows.DataObject]::UnicodeText)) { return }
      $pastedText = [string]$eventArgs.DataObject.GetData([System.Windows.DataObject]::UnicodeText)
      $proposed = Get-ProposedText -Current $sender.Text -Start $sender.SelectionStart -Length $sender.SelectionLength -Insert $pastedText
      $parsedValue = 0.0
      $reason = ''
      if (-not (ConvertTo-ValidWatts -Text $proposed -Value ([ref]$parsedValue) -Reason ([ref]$reason))) {
        $eventArgs.CancelCommand()
        $customError.Text = if ([string]::IsNullOrWhiteSpace($reason)) { Get-WattsFormatHint } else { $reason }
        $customError.Visibility = 'Visible'
        Request-MenuLayoutRefresh
      }
    }
    catch {
      $eventArgs.CancelCommand()
      $customError.Text = Get-WattsFormatHint
      $customError.Visibility = 'Visible'
      Request-MenuLayoutRefresh
    }
  }
)
$customAccept.Add_Click({ [void](Confirm-CustomWatts) })
$customWatts.Add_KeyDown({
  param($sender, $eventArgs)
  if ($eventArgs.Key -eq [System.Windows.Input.Key]::Enter) {
    [void](Confirm-CustomWatts)
    $eventArgs.Handled = $true
  }
  elseif ($eventArgs.Key -eq [System.Windows.Input.Key]::Escape) {
    [void](Set-CustomPanelExpanded -Expanded $false)
    $eventArgs.Handled = $true
  }
})
$cancelButton.Add_Click({ Close-PowerMenu })
$closeButton.Add_Click({ Close-PowerMenu })
$headerGrid.Add_MouseLeftButtonDown({
  if ($customPanel.Visibility -eq 'Visible') { [void](Set-CustomPanelExpanded -Expanded $false) }
  if ($_.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
    $window.DragMove()
    if ($window.IsVisible -and -not $script:isClosing) {
      Refresh-MenuLayout -PositionMode Preserve -MonitorMode Current
    }
  }
  else {
    Request-MenuLayoutRefresh
  }
})
$window.Add_KeyDown({
  param($sender, $eventArgs)
  if ($eventArgs.Key -eq [System.Windows.Input.Key]::Escape) {
    if ($customPanel.Visibility -eq 'Visible') {
      [void](Set-CustomPanelExpanded -Expanded $false)
      $eventArgs.Handled = $true
    }
    else {
      Close-PowerMenu
    }
  }
})
$window.Add_Deactivated({
  if ($script:isOpen -and -not $script:isClosing) { Close-PowerMenu }
})
function Save-PowerSettings {
  param(
    [string]$Path = $SettingsPath,
    [string]$LinkagePath = '',
    [string]$LinkageMode = 'Manual'
  )
  $value = if ($script:customMode) { $script:selectedWatts } else { [double]$wattSlider.Value }
  $reason = ''
  if (-not (Test-ValidWattsValue -Value $value -Reason ([ref]$reason))) {
    throw ('功耗设置无效：' + $reason)
  }
  $normalized = [math]::Round($value, $script:WattsMaxDecimals, [System.MidpointRounding]::AwayFromZero)
  Ensure-PowerSavingPlanParentDirectory -FilePath $Path -Label '配置目录'
  if ([string]::Equals($Path, $SettingsPath, [System.StringComparison]::OrdinalIgnoreCase)) {
    Ensure-PowerSavingPlanParentDirectory -FilePath $LinkageSettingsPath -Label '配置目录'
  }
  # 单独指定临时功耗路径时保持纯功耗保存，避免自检触碰正式联动配置。
  if ([string]::IsNullOrWhiteSpace($LinkagePath)) {
    return (Save-PowerSettingsFile -Path $Path -MaximumTargetWatts $normalized -AutoAdjust ([bool]$autoToggle.IsChecked) -IsCustom ([bool]$script:customMode))
  }
  $result = Save-UserPreferenceSettings -PowerPath $Path -MaximumTargetWatts $normalized -AutoAdjust ([bool]$autoToggle.IsChecked) -IsCustom ([bool]$script:customMode) -LinkagePath $LinkagePath -LinkageMode $LinkageMode
  return $result.Power
}

$saveButton.Add_Click({
  if ($customPanel.Visibility -eq 'Visible') {
    $customError.Text = '请先点击“确定”应用输入。'
    $customError.Visibility = 'Visible'
    Request-MenuLayoutRefresh
    return
  }
  try {
    $null = Save-PowerSettings -Path $SettingsPath -LinkagePath $LinkageSettingsPath -LinkageMode $script:selectedLinkageMode
    $script:savedLinkageMode = $script:selectedLinkageMode
    $script:LinkageLoadErrorMessage = ''
  }
  catch {
    Set-ConfigStatusText -Text ('保存失败：' + $_.Exception.Message)
    return
  }

  $script:CurrentConfigResult = Read-PowerSettingsFile -Path $SettingsPath
  if (-not $script:CurrentConfigResult.Success) {
    Set-ConfigStatusText -Text ('保存失败：' + [string]$script:CurrentConfigResult.ErrorMessage)
    return
  }

  $script:PendingSaveTimedOut = $false
  $script:PendingSaveSince = $null
  $script:AutoCloseDueAt = $null
  $snapshot = Get-UiRuntimeSnapshot
  if ($snapshot.WorkerAlive) {
    $script:PendingSaveActive = $true
    $script:PendingSaveSince = Get-Date
    $saveButton.Content = '已保存，等待应用…'
    $saveButton.IsEnabled = $false
    Update-ConfigStatusDisplay
    if ($null -ne $script:ConfigStatusTimer -and -not $script:ConfigStatusTimer.IsEnabled) {
      $script:ConfigStatusTimer.Start()
    }
  }
  else {
    $script:PendingSaveActive = $false
    $saveButton.Content = '已保存'
    $saveButton.IsEnabled = $false
    Update-ConfigStatusDisplay
    Set-ConfigStatusText -Text '已保存，省电未运行，下次开启时生效'
    $script:AutoCloseDueAt = (Get-Date).AddMilliseconds(1000)
    if ($null -ne $script:ConfigStatusTimer -and -not $script:ConfigStatusTimer.IsEnabled) {
      $script:ConfigStatusTimer.Start()
    }
  }
})

function Start-OpenAnimation {
  $script:isClosing = $false
  $customPanel.Visibility = 'Collapsed'
  $window.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
  $window.BeginAnimation([System.Windows.Window]::LeftProperty, $null)
  $window.BeginAnimation([System.Windows.Window]::TopProperty, $null)
  $window.Opacity = 0
  Update-MenuLayout -PositionMode BottomRight -MonitorMode Open
  Update-TickPositions
  $window.Left = $script:finalLeft + 24
  $window.Top = $script:finalTop
  $window.Topmost = $true
  $window.Activate()
  $fadeIn = New-Object System.Windows.Media.Animation.DoubleAnimation
  $fadeIn.From = 0.0
  $fadeIn.To = 1.0
  $fadeIn.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(130))
  $slideIn = New-Object System.Windows.Media.Animation.DoubleAnimation
  $slideIn.From = $script:finalLeft + 24
  $slideIn.To = $script:finalLeft
  $slideIn.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(130))
  $ease = New-Object System.Windows.Media.Animation.QuadraticEase
  $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
  $fadeIn.EasingFunction = $ease
  $slideIn.EasingFunction = $ease
  $window.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeIn)
  $window.BeginAnimation([System.Windows.Window]::LeftProperty, $slideIn)
  $script:isOpen = $true
  if ($null -ne $script:ConfigStatusTimer -and -not $script:ConfigStatusTimer.IsEnabled) {
    $script:ConfigStatusTimer.Start()
  }
  Update-ConfigStatusDisplay
  if ($AnimationSelfTest) {
    $customPanel.Visibility = 'Visible'
    $customWatts.Text = '19.5'
    if (-not (Confirm-CustomWatts)) { throw '自定义输入面板自测失败。' }
    if ($script:selectedWatts -ne 19.5 -or -not $script:customMode) { throw '自定义瓦数未正确进入保存状态。' }
    Close-PowerMenu
  }
}

$window.Add_IsVisibleChanged({
  if ($window.IsVisible -and -not $script:isOpen -and -not $script:isClosing) {
    Start-OpenAnimation
  }
})
$window.Add_SizeChanged({
  Request-MenuLayoutRefresh
})
$wattSlider.Add_SizeChanged({ Update-TickPositions })
Update-Display
Update-ConfigStatusDisplay

function Unregister-DisplayHandlers {
  if ($null -ne $script:displaySettingsHandler) {
    [Microsoft.Win32.SystemEvents]::remove_DisplaySettingsChanged($script:displaySettingsHandler)
    $script:displaySettingsHandler = $null
  }
}

$script:displaySettingsHandler = [System.EventHandler]{
  param($sender, $eventArgs)
  Request-MenuLayoutRefresh
}
[Microsoft.Win32.SystemEvents]::add_DisplaySettingsChanged($script:displaySettingsHandler)
# Windows 10 1607+ 的WPF窗口支持DpiChanged；旧系统由DisplaySettingsChanged兜底。
if ($null -ne $window.GetType().GetEvent('DpiChanged')) {
  $window.Add_DpiChanged({
    param($sender, $eventArgs)
    Request-MenuLayoutRefresh
  })
}
$window.Add_Closed({
  if ($null -ne $script:ConfigStatusTimer) { $script:ConfigStatusTimer.Stop() }
  Unregister-DisplayHandlers
})

if ($ValidateOnly) {
  function Assert-SyntheticMenuLayout {
    param(
      [string]$Name,
      [double]$Left,
      [double]$Top,
      [double]$Width,
      [double]$Height,
      [double]$DpiX,
      [double]$DpiY,
      [ValidateSet('Normal', 'Shrink', 'Compact')][string]$ExpectMode
    )
    $dip = New-MenuDipWorkArea -Left $Left -Top $Top -Width $Width -Height $Height -DpiX $DpiX -DpiY $DpiY
    $metrics = Get-MenuLayoutMetrics -WorkArea $dip -BaseWidth $script:baseMenuWidth -NormalBaseHeight $script:normalBaseMenuHeight -CompactBaseHeight $script:compactBaseMenuHeight
    if ($metrics.Scale -lt 0.699 -or $metrics.Scale -gt 0.851) { throw "$Name 缩放超出 70%–85% 范围。" }
    if ($ExpectMode -eq 'Normal') {
      if ($metrics.UseCompact) { throw "$Name 不应启用紧凑布局。" }
      if ([math]::Abs($metrics.Scale - 0.85) -gt 0.001) { throw "$Name 未保持 85% 正常尺寸。" }
    }
    elseif ($ExpectMode -eq 'Shrink') {
      if ($metrics.UseCompact) { throw "$Name 不应启用紧凑布局。" }
      if ($metrics.Scale -ge 0.85 -or $metrics.Scale -le 0.70) { throw "$Name 没有在 70%–85% 之间自动缩小。" }
    }
    else {
      if (-not $metrics.UseCompact) { throw "$Name 未启用紧凑布局。" }
      if ([math]::Abs($metrics.Scale - 0.70) -gt 0.001) { throw "$Name 未固定到 70% 最小可读缩放。" }
    }
    $position = Get-MenuWindowPosition -WorkArea $dip -WindowWidth $metrics.WindowWidth -WindowHeight $metrics.WindowHeight -EdgeMargin $script:MenuLayoutEdgeMargin -Mode BottomRight
    if (-not (Test-MenuRectWithinWorkArea -WorkArea $dip -Left $position.Left -Top $position.Top -Width $position.Width -Height $position.Height -EdgeMargin $script:MenuLayoutEdgeMargin)) {
      throw "$Name 窗口未完整位于工作区四边内。"
    }
    if ([math]::Abs(($position.Left + $position.Width) - ($dip.Right - $script:MenuLayoutEdgeMargin)) -gt 0.01 -or
        [math]::Abs(($position.Top + $position.Height) - ($dip.Bottom - $script:MenuLayoutEdgeMargin)) -gt 0.01) {
      throw "$Name 未定位到工作区右下角安全边距内。"
    }
    return [pscustomobject]@{ Dip = $dip; Metrics = $metrics; Position = $position }
  }

  $realMonitor = Get-MenuMonitorInfo -Mode 'Open'
  if ($null -eq $realMonitor -or $null -eq $realMonitor.WorkArea) { throw '无法获取当前显示器工作区。' }
  if (((Get-UserUiLaunchCandidates) -join ',') -ne 'Explorer,ScheduledTask') {
    throw '界面普通权限启动顺序不正确。'
  }
  Update-MenuLayout -PositionMode 'BottomRight' -MonitorMode 'Open'
  $realMetrics = $script:currentLayoutMetrics
  if ($null -eq $realMetrics) { throw '未生成当前显示器布局计划。' }
  if ([math]::Abs($menuScale.ScaleX - $realMetrics.Scale) -gt 0.001 -or [math]::Abs($menuScale.ScaleY - $realMetrics.Scale) -gt 0.001) {
    throw '主菜单缩放与当前显示器工作区不匹配。'
  }
  if ($realMetrics.Scale -lt 0.699 -or $realMetrics.Scale -gt 0.851) { throw '主菜单缩放超出 70%–85% 范围。' }
  $realBounds = $script:currentWindowBounds
  if (-not (Test-MenuRectWithinWorkArea -WorkArea $realMonitor.WorkArea -Left $realBounds.Left -Top $realBounds.Top -Width $realBounds.Width -Height $realBounds.Height -EdgeMargin $script:MenuLayoutEdgeMargin)) {
    throw '窗口位置超出当前显示器工作区四边。'
  }
  if ($customWatts.Width -ne 52) { throw '自定义功耗输入框宽度不是52。' }
  if ($menuScroll.Content -ne $rootBorder) { throw '主面板未置于滚动容器中。' }
  if ($menuScroll.VerticalScrollBarVisibility -ne [System.Windows.Controls.ScrollBarVisibility]::Auto -or
      $menuScroll.HorizontalScrollBarVisibility -ne [System.Windows.Controls.ScrollBarVisibility]::Auto) {
    throw '滚动容器未设置为按需显示滚动条。'
  }
  if ([System.Windows.Controls.Grid]::GetRow($customPanel) -ne 3 -or [System.Windows.Controls.Grid]::GetRow($autoCard) -ne 4 -or [System.Windows.Controls.Grid]::GetRow($linkageCard) -ne 5 -or $customPanel.Margin.Top -lt 0 -or $customPanel.Margin.Left -lt 0) {
    throw '自定义功耗面板应位于自动调节卡片上方，运行模式卡片或面板边距不正确。'
  }
  if ($null -eq $modeManualRadio -or $null -eq $modeToolboxRadio -or $null -eq $linkageHint -or $null -eq $linkageModeStatus) {
    throw '运行模式卡片控件未正确加载。'
  }
  if ([string]$modeManualRadio.Content -ne '纯手动' -or [string]$modeToolboxRadio.Content -ne '工具箱联动') {
    throw '运行模式选项文案不正确。'
  }

  $scenario1080 = Assert-SyntheticMenuLayout -Name '1080p 100%' -Left 0 -Top 0 -Width 1920 -Height 1040 -DpiX 96 -DpiY 96 -ExpectMode Normal
  $scenario4k = Assert-SyntheticMenuLayout -Name '4K 150%' -Left 0 -Top 0 -Width 3840 -Height 2080 -DpiX 144 -DpiY 144 -ExpectMode Normal
  if ([math]::Abs($scenario4k.Dip.Width - 2560.0) -gt 0.01) { throw '4K 150% DPI 工作区换算不正确。' }
  $scenarioNegative = Assert-SyntheticMenuLayout -Name '左侧副屏 125%' -Left -1920 -Top 0 -Width 1920 -Height 1040 -DpiX 120 -DpiY 120 -ExpectMode Normal
  if ($scenarioNegative.Dip.Left -ge 0) { throw '负坐标副屏工作区未正确换算。' }
  $null = Assert-SyntheticMenuLayout -Name '480x440 小工作区' -Left 0 -Top 0 -Width 480 -Height 440 -DpiX 96 -DpiY 96 -ExpectMode Shrink
  $tiny = Assert-SyntheticMenuLayout -Name '320x240 极小工作区' -Left 0 -Top 0 -Width 320 -Height 240 -DpiX 96 -DpiY 96 -ExpectMode Compact
  if (-not $tiny.Metrics.NeedsVerticalScroll) { throw '极小工作区未启用垂直滚动。' }
  if ($tiny.Metrics.NeedsHorizontalScroll) { throw '320x240 工作区不应出现横向滚动。' }
  $narrow = Assert-SyntheticMenuLayout -Name '260x600 极窄工作区' -Left 0 -Top 0 -Width 260 -Height 600 -DpiX 96 -DpiY 96 -ExpectMode Compact
  if (-not $narrow.Metrics.NeedsHorizontalScroll) { throw '极窄工作区未启用横向滚动。' }
  $preservePosition = Get-MenuWindowPosition -WorkArea $scenario1080.Dip -WindowWidth $scenario1080.Metrics.WindowWidth -WindowHeight $scenario1080.Metrics.WindowHeight -EdgeMargin $script:MenuLayoutEdgeMargin -Mode Preserve -CurrentLeft 5000 -CurrentTop -5000
  if (-not (Test-MenuRectWithinWorkArea -WorkArea $scenario1080.Dip -Left $preservePosition.Left -Top $preservePosition.Top -Width $preservePosition.Width -Height $preservePosition.Height -EdgeMargin $script:MenuLayoutEdgeMargin)) {
    throw '保留位置模式未按四边夹紧。'
  }
  if ([math]::Abs(($preservePosition.Left + $preservePosition.Width) - ($scenario1080.Dip.Right - $script:MenuLayoutEdgeMargin)) -gt 0.01 -or
      [math]::Abs($preservePosition.Top - ($scenario1080.Dip.Top + $script:MenuLayoutEdgeMargin)) -gt 0.01) {
    throw '保留位置模式夹紧结果不正确。'
  }
  $bottomBase = Get-MenuWindowPosition -WorkArea $scenario1080.Dip -WindowWidth $scenario1080.Metrics.WindowWidth -WindowHeight $scenario1080.Metrics.WindowHeight -EdgeMargin $script:MenuLayoutEdgeMargin -Mode BottomRight
  $bottomExpanded = Get-MenuWindowPosition -WorkArea $scenario1080.Dip -WindowWidth $scenario1080.Metrics.WindowWidth -WindowHeight ($scenario1080.Metrics.WindowHeight + 80) -EdgeMargin $script:MenuLayoutEdgeMargin -Mode PreserveBottom -CurrentLeft $bottomBase.Left -CurrentBottom ($bottomBase.Top + $bottomBase.Height)
  $bottomRestored = Get-MenuWindowPosition -WorkArea $scenario1080.Dip -WindowWidth $scenario1080.Metrics.WindowWidth -WindowHeight $scenario1080.Metrics.WindowHeight -EdgeMargin $script:MenuLayoutEdgeMargin -Mode PreserveBottom -CurrentLeft $bottomExpanded.Left -CurrentBottom ($bottomExpanded.Top + $bottomExpanded.Height)
  if ([math]::Abs($bottomExpanded.Top + $bottomExpanded.Height - ($bottomBase.Top + $bottomBase.Height)) -gt 0.01 -or
      [math]::Abs($bottomRestored.Top - $bottomBase.Top) -gt 0.01 -or
      [math]::Abs($bottomRestored.Left - $bottomBase.Left) -gt 0.01) {
    throw '自定义栏展开后收起未恢复原位置。'
  }

  $null = Apply-MenuLayoutMetrics -Metrics $tiny.Metrics
  if (-not $script:compactLayoutActive) { throw '紧凑布局未实际启用。' }
  if ([math]::Abs($window.MaxWidth - $tiny.Metrics.MaxWindowWidth) -gt 0.01 -or [math]::Abs($window.MaxHeight - $tiny.Metrics.MaxWindowHeight) -gt 0.01) {
    throw '紧凑模式未限制窗口最大尺寸。'
  }
  $customPanel.Visibility = 'Visible'
  $null = Apply-MenuLayoutMetrics -Metrics $tiny.Metrics
  if ($customWatts.Width -ne 52) { throw '紧凑模式下自定义输入框宽度不是52。' }
  if ($customPanel.Margin.Top -lt 0 -or $customPanel.Margin.Left -lt 0) { throw '紧凑模式下自定义面板出现负边距。' }
  $customPanel.Visibility = 'Collapsed'
  Update-MenuLayout -PositionMode 'BottomRight' -MonitorMode 'Open'
  if ($script:compactLayoutActive -and -not $script:currentLayoutMetrics.UseCompact) { throw '恢复常规布局时紧凑模式未关闭。' }

  if ($runtimeText.TextWrapping -ne [System.Windows.TextWrapping]::Wrap) { throw '运行状态说明未启用自动换行。' }
  $abnormalRuntimeText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; DataQuality = 'PluggedNoDischarge'; DataQualitySuffix = '插电中，无放电数据' })
  if ($abnormalRuntimeText -ne '当前目标 15.5 W · CPU 上限 60% · 插电中，无放电数据') { throw '异常传感器后缀未正确拼接到运行状态文案。' }
  $normalRuntimeText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60 })
  if ($normalRuntimeText -ne '当前目标 15.5 W · CPU 上限 60%') { throw '正常状态运行文案发生变化。' }
  $basePowerRuntimeText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 20; BasePowerExceedsLimit = $true })
  if ($basePowerRuntimeText -ne '当前目标 15.5 W · CPU 上限 20% · 基础功耗超限') { throw '基础功耗超限后缀未正确拼接到运行状态文案。' }
  $combinedRuntimeText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 20; DataQuality = 'PluggedNoDischarge'; DataQualitySuffix = '插电中，无放电数据'; BasePowerExceedsLimit = $true })
  if ($combinedRuntimeText -ne '当前目标 15.5 W · CPU 上限 20% · 插电中，无放电数据 · 基础功耗超限') { throw '异常传感器与基础功耗超限后缀组合不正确。' }
  $linkageWaitingText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; LinkageMode = 'Toolbox'; LinkagePhase = 'WaitingStable' })
  if ($linkageWaitingText -ne '当前目标 15.5 W · CPU 上限 60% · 联动等待稳定') { throw '联动等待状态后缀未正确拼接到运行状态文案。' }
  $linkageActiveText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; LinkageMode = 'Toolbox'; LinkagePhase = 'Active' })
  if ($linkageActiveText -ne '当前目标 15.5 W · CPU 上限 60%') { throw '联动反馈控制阶段不应追加等待后缀。' }
  $manualWaitingText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; LinkageMode = 'Manual'; LinkagePhase = 'WaitingStable' })
  if ($manualWaitingText -ne '当前目标 15.5 W · CPU 上限 60%') { throw '纯手动模式不应追加联动等待后缀。' }
  if ((Get-LinkageModeLabel -Mode 'Toolbox') -ne '工具箱联动' -or (Get-LinkageModeLabel -Mode 'Manual') -ne '纯手动') { throw '运行模式中文标签不正确。' }
  if ((Get-StateLinkageMode -State ([pscustomobject]@{ AppliedLinkageMode = 'Toolbox' })) -ne 'Toolbox') { throw '未按后台实际生效值解析联动模式。' }
  if ((Get-StateLinkageMode -State ([pscustomobject]@{ CurrentMax = 60 })) -ne 'Manual') { throw '旧运行状态缺少联动字段时未按纯手动处理。' }
  $missingLinkagePath = Join-Path $env:TEMP ('联动设置缺失_' + [guid]::NewGuid().ToString('N') + '.json')
  $missingLinkage = Read-LinkageSettingsFile -Path $missingLinkagePath
  if (-not $missingLinkage.Success -or -not $missingLinkage.IsDefault -or $missingLinkage.FileExists -or $missingLinkage.Mode -ne 'Manual') {
    throw '联动设置缺失时未回退为纯手动默认值。'
  }
  $testLinkagePath = Join-Path $env:TEMP ('联动设置自测_' + [guid]::NewGuid().ToString('N') + '.json')
  try {
    $savedLinkage = Save-LinkageSettingsFile -Path $testLinkagePath -Mode 'Toolbox'
    if ($savedLinkage.SchemaVersion -ne 1 -or $savedLinkage.Mode -ne 'Toolbox') { throw '联动模式保存对象不正确。' }
    $readLinkage = Read-LinkageSettingsFile -Path $testLinkagePath
    if (-not $readLinkage.Success -or $readLinkage.Mode -ne 'Toolbox' -or $readLinkage.SchemaVersion -ne 1) {
      throw '联动模式保存后读取结果不正确。'
    }
    [System.IO.File]::WriteAllText($testLinkagePath, '{"SchemaVersion":1,"Mode":"Auto"}', (New-Object System.Text.UTF8Encoding($false)))
    $badLinkage = Read-LinkageSettingsFile -Path $testLinkagePath
    if ($badLinkage.Success -or $badLinkage.Mode -ne 'Manual' -or [string]::IsNullOrWhiteSpace($badLinkage.ErrorMessage)) {
      throw '非法联动模式未回退为纯手动并返回错误说明。'
    }
  }
  finally {
    Remove-Item -LiteralPath $testLinkagePath -Force -ErrorAction SilentlyContinue
  }
  $digitComposition = [System.Windows.Input.TextComposition]::new([System.Windows.Input.InputManager]::Current, $customWatts, '7')
  $digitArgs = [System.Windows.Input.TextCompositionEventArgs]::new([System.Windows.Input.Keyboard]::PrimaryDevice, $digitComposition)
  $digitArgs.RoutedEvent = [System.Windows.UIElement]::PreviewTextInputEvent
  $customWatts.RaiseEvent($digitArgs)
  if ($digitArgs.Handled) { throw '数字输入事件仍被拦截。' }
  $letterComposition = [System.Windows.Input.TextComposition]::new([System.Windows.Input.InputManager]::Current, $customWatts, 'a')
  $letterArgs = [System.Windows.Input.TextCompositionEventArgs]::new([System.Windows.Input.Keyboard]::PrimaryDevice, $letterComposition)
  $letterArgs.RoutedEvent = [System.Windows.UIElement]::PreviewTextInputEvent
  $customWatts.RaiseEvent($letterArgs)
  if (-not $letterArgs.Handled) { throw '非数字输入未被拦截。' }
  $customPanel.Visibility = 'Visible'
  $beforeConfirmWatts = $script:selectedWatts
  $beforeConfirmText = $capText.Text
  $customWatts.Text = '19.5'
  if ($script:selectedWatts -ne $beforeConfirmWatts -or $capText.Text -ne $beforeConfirmText) {
    throw '输入尚未确认就修改了功耗显示或待保存值。'
  }
  if (-not (Confirm-CustomWatts)) { throw '有效自定义功耗19.5W未通过。' }
  if ($script:selectedWatts -ne 19.5 -or -not $script:customMode) { throw '自定义功耗未进入保存状态。' }
  $testSettingsPath = Join-Path $env:TEMP ('功耗设置自测_' + [guid]::NewGuid().ToString('N') + '.json')
  $formalLinkageExisted = [System.IO.File]::Exists($LinkageSettingsPath)
  $formalLinkageBytes = if ($formalLinkageExisted) { [System.IO.File]::ReadAllBytes($LinkageSettingsPath) } else { $null }
  try {
    $autoToggle.IsChecked = $false
    $null = Save-PowerSettings -Path $testSettingsPath
    $testSaved = Get-Content -LiteralPath $testSettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([double]$testSaved.MaximumTargetWatts -ne 19.5 -or $testSaved.AutoAdjust -or -not $testSaved.IsCustom) {
      throw '自定义功耗保存后的内容不正确。'
    }
    if ([int]$testSaved.SchemaVersion -ne 2 -or [int]$testSaved.Revision -ne 1) {
      throw '配置未写入正确的架构版本或修订号。'
    }
    $formalLinkageExistsAfter = [System.IO.File]::Exists($LinkageSettingsPath)
    if ($formalLinkageExistsAfter -ne $formalLinkageExisted) { throw '临时功耗自测改变了正式联动配置是否存在。' }
    if ($formalLinkageExisted) {
      $formalLinkageBytesAfter = [System.IO.File]::ReadAllBytes($LinkageSettingsPath)
      if ([Convert]::ToBase64String($formalLinkageBytesAfter) -ne [Convert]::ToBase64String($formalLinkageBytes)) {
        throw '临时功耗自测修改了正式联动配置。'
      }
    }
  }
  finally {
    Remove-Item -LiteralPath $testSettingsPath -Force -ErrorAction SilentlyContinue
  }
  $customPanel.Visibility = 'Visible'
  $customWatts.Text = 'abc'
  if (Confirm-CustomWatts) { throw '无效功耗被错误接受。' }
  if ($customError.Visibility -ne 'Visible') { throw '无效功耗未显示错误提示。' }

  $sharedInvalidCases = @('1e2', '1,5', '0.001', '24.999', '12.', '.5', '+5', '-1', '4.9', '100.1', '１２', '', '1 5', '19.55')
  foreach ($invalidText in $sharedInvalidCases) {
    $parsedTest = 0.0
    $reasonTest = ''
    if (ConvertTo-ValidWatts -Text $invalidText -Value ([ref]$parsedTest) -Reason ([ref]$reasonTest)) {
      throw "非法输入 [$invalidText] 被统一校验错误接受。"
    }
    if ([string]::IsNullOrWhiteSpace($reasonTest)) { throw "非法输入 [$invalidText] 未返回错误原因。" }
  }
  $sharedValidCases = @(
    @{ Text = '5'; Expected = 5.0 },
    @{ Text = '12'; Expected = 12.0 },
    @{ Text = '18'; Expected = 18.0 },
    @{ Text = '19.5'; Expected = 19.5 },
    @{ Text = '24'; Expected = 24.0 },
    @{ Text = '100'; Expected = 100.0 },
    @{ Text = '019.5'; Expected = 19.5 },
    @{ Text = ' 19.5 '; Expected = 19.5 }
  )
  foreach ($validCase in $sharedValidCases) {
    $parsedTest = 0.0
    $reasonTest = ''
    if (-not (ConvertTo-ValidWatts -Text $validCase.Text -Value ([ref]$parsedTest) -Reason ([ref]$reasonTest))) {
      throw "合法输入 [$($validCase.Text)] 被拒绝：$reasonTest"
    }
    if ([math]::Abs($parsedTest - [double]$validCase.Expected) -gt 1e-9) {
      throw "合法输入 [$($validCase.Text)] 解析结果不正确。"
    }
  }
  if ((Format-Watts 19.5) -ne '19.5' -or (Format-Watts 18) -ne '18') { throw '功耗显示格式不正确。' }

  $typingValidCases = @('', '1', '19', '19.', '19.5', '100', '100.0')
  foreach ($typingText in $typingValidCases) {
    if (-not (Test-WattsTypingText -Text $typingText)) { throw "输入过程文本 [$typingText] 被错误拦截。" }
  }
  $typingInvalidCases = @('.', '.5', '1e', '1,', '19.55', '1234', '+5')
  foreach ($typingText in $typingInvalidCases) {
    if (Test-WattsTypingText -Text $typingText) { throw "输入过程非法文本 [$typingText] 未被拦截。" }
  }

  $pasteInvalid = Get-ProposedText -Current '18' -Start 0 -Length 2 -Insert '1e2'
  $parsedTest = 0.0
  $reasonTest = ''
  if (ConvertTo-ValidWatts -Text $pasteInvalid -Value ([ref]$parsedTest) -Reason ([ref]$reasonTest)) {
    throw '粘贴非法文本 1e2 未被拒绝。'
  }
  $pasteValid = Get-ProposedText -Current '18' -Start 0 -Length 2 -Insert '19.5'
  if (-not (ConvertTo-ValidWatts -Text $pasteValid -Value ([ref]$parsedTest) -Reason ([ref]$reasonTest)) -or [math]::Abs($parsedTest - 19.5) -gt 1e-9) {
    throw '粘贴合法文本 19.5 未通过校验。'
  }

  $beforeConfirmWatts = $script:selectedWatts
  foreach ($invalidText in $sharedInvalidCases) {
    $customPanel.Visibility = 'Visible'
    $customWatts.Text = $invalidText
    if (Confirm-CustomWatts) { throw "界面确认错误接受了非法输入 [$invalidText]。" }
    if ($script:selectedWatts -ne $beforeConfirmWatts) { throw "非法输入 [$invalidText] 修改了待保存值。" }
    if ($customError.Visibility -ne 'Visible') { throw "非法输入 [$invalidText] 未显示错误提示。" }
  }
  $customPanel.Visibility = 'Visible'
  $customWatts.Text = '019.5'
  if (-not (Confirm-CustomWatts)) { throw '合法格式 019.5 未通过确认。' }
  if ([math]::Abs($script:selectedWatts - 19.5) -gt 1e-9 -or $capText.Text -ne '19.5 W') {
    throw '合法格式 019.5 未正确规范化显示。'
  }
  $customPanel.Visibility = 'Visible'
  $customWatts.Text = '100.1'
  if (Confirm-CustomWatts) { throw '超出上限的输入 100.1 未被拒绝。' }
  if ($customError.Text -notmatch '超出范围') { throw '超出范围输入未返回明确提示。' }

  $customPanel.Visibility = 'Collapsed'
  $window.Close()
  Write-Output '验证通过：多显示器和DPI适配（85%正常尺寸、70%最小缩放、紧凑布局与按需滚动、四边定位夹紧），运行模式卡片与联动状态文案，输入框宽52，输入时不更新功耗，19.5W确认后可正确保存，统一瓦数校验会拦截非法、超范围及超小数位输入。'
  exit 0
}
if ($TrayHost) {
  $trayLock = Enter-NamedMutex -Name $TrayMutexName -TimeoutSeconds 0
  if ($null -eq $trayLock) {
    if (Test-Path -LiteralPath $StatePath) {
      Write-SignalFile -Path $SignalPath -Content 'show'
    }
    exit 0
  }
  try {
  $script:TraySessionExited = $false
  function Exit-TraySession {
    param([string]$Reason = '')
    if ($script:TraySessionExited) { return }
    $script:TraySessionExited = $true
    $script:isClosing = $true
    Write-TrayHostLog ('托盘宿主退出：' + $Reason + ' PID=' + $PID)
    try { if ($null -ne $script:HostTimer) { $script:HostTimer.Stop() } } catch { }
    try { if ($null -ne $script:ConfigStatusTimer) { $script:ConfigStatusTimer.Stop() } } catch { }
    try { if ($null -ne $script:HostTray) { $script:HostTray.Visible = $false } } catch { }
    try { if ($null -ne $script:HostTray) { $script:HostTray.Dispose() } } catch { }
    $script:HostTray = $null
    try { if ($null -ne $script:HostTrayMenu) { $script:HostTrayMenu.Dispose() } } catch { }
    $script:HostTrayMenu = $null
    try { Remove-Item -LiteralPath $ReadyPath, $SignalPath -Force -ErrorAction SilentlyContinue } catch { }
    try { if ($null -ne $window) { $window.Hide() } } catch { }
    try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { }
  }
  function Stop-TrayProcessNow {
    param([string]$Reason = '')
    # 先完成日志、文件与托盘资源清理，再由操作系统立即结束当前进程，避免 PowerShell/WPF 退出收尾拖慢。
    try { Write-TrayHostLog ('托盘宿主结束进程：' + $Reason + ' PID=' + $PID) } catch { }
    try { [System.Diagnostics.Process]::GetCurrentProcess().Kill() } catch { }
    [System.Environment]::Exit(0)
  }
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing

  # 托盘右键只保留两个操作项，视觉沿用主窗口：同色卡片、圆角、细边框和轻量悬停高亮。
  $trayMenuStyleCode = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

public class PspTrayColorTable : ProfessionalColorTable
{
    private Color bg;
    private Color border;
    private Color hover;
    public PspTrayColorTable(Color background, Color borderColor, Color hoverColor)
    {
        bg = background;
        border = borderColor;
        hover = hoverColor;
    }
    public override Color ToolStripDropDownBackground { get { return bg; } }
    public override Color MenuBorder { get { return border; } }
    public override Color MenuItemBorder { get { return hover; } }
    public override Color MenuItemSelected { get { return hover; } }
    public override Color MenuItemSelectedGradientBegin { get { return hover; } }
    public override Color MenuItemSelectedGradientEnd { get { return hover; } }
    public override Color ImageMarginGradientBegin { get { return bg; } }
    public override Color ImageMarginGradientMiddle { get { return bg; } }
    public override Color ImageMarginGradientEnd { get { return bg; } }
    public override Color SeparatorDark { get { return border; } }
    public override Color SeparatorLight { get { return bg; } }
    public override Color ToolStripBorder { get { return border; } }
}

public class PspTrayRenderer : ToolStripProfessionalRenderer
{
    private Color bg;
    private Color border;
    private Color text;
    private Color hover;

    public PspTrayRenderer(PspTrayColorTable table, Color background, Color borderColor, Color textColor, Color hoverColor)
        : base(table)
    {
        bg = background;
        border = borderColor;
        text = textColor;
        hover = hoverColor;
        RoundedEdges = false;
    }

    private static GraphicsPath RoundRect(Rectangle bounds, int radius)
    {
        int d = radius * 2;
        GraphicsPath path = new GraphicsPath();
        if (radius <= 0)
        {
            path.AddRectangle(bounds);
            return path;
        }
        path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
        path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
        path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
        path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e)
    {
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        Rectangle bounds = new Rectangle(0, 0, e.ToolStrip.Width - 1, e.ToolStrip.Height - 1);
        using (GraphicsPath path = RoundRect(bounds, 10))
        using (SolidBrush brush = new SolidBrush(bg))
        {
            e.Graphics.FillPath(brush, path);
        }
    }

    protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e)
    {
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        Rectangle bounds = new Rectangle(0, 0, e.ToolStrip.Width - 1, e.ToolStrip.Height - 1);
        using (GraphicsPath path = RoundRect(bounds, 10))
        using (Pen pen = new Pen(border, 1f))
        {
            e.Graphics.DrawPath(pen, path);
        }
    }

    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
    {
        ToolStripMenuItem item = e.Item as ToolStripMenuItem;
        if (item == null || !item.Selected || !item.Enabled)
        {
            return;
        }
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        Rectangle row = new Rectangle(3, 2, e.Item.Width - 6, e.Item.Height - 4);
        using (GraphicsPath path = RoundRect(row, 6))
        using (SolidBrush brush = new SolidBrush(hover))
        {
            e.Graphics.FillPath(brush, path);
        }
    }

    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
    {
        // 文字在菜单项内水平、垂直居中，四边留白一致；+1px 抵消字形左侧留白偏差。
        Color color = e.Item.Enabled ? text : Color.FromArgb(130, text);
        Rectangle bounds = new Rectangle(1, 0, e.Item.Width, e.Item.Height);
        TextRenderer.DrawText(e.Graphics, e.Item.Text, e.Item.Font, bounds, color,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
    }
}
'@
  Add-Type -TypeDefinition $trayMenuStyleCode -ReferencedAssemblies System.Windows.Forms, System.Drawing

  $trayMenuBackground = [System.Drawing.ColorTranslator]::FromHtml($cardBrush)
  $trayMenuBorder = [System.Drawing.ColorTranslator]::FromHtml($borderBrush)
  $trayMenuText = [System.Drawing.ColorTranslator]::FromHtml($textBrush)
  $trayMenuAccent = [System.Drawing.ColorTranslator]::FromHtml($accentBrush)
  $trayMenuHover = [System.Drawing.Color]::FromArgb(20, $trayMenuAccent)
  $trayMenuColorTable = New-Object PspTrayColorTable($trayMenuBackground, $trayMenuBorder, $trayMenuHover)
  $script:TrayMenuRenderer = New-Object PspTrayRenderer($trayMenuColorTable, $trayMenuBackground, $trayMenuBorder, $trayMenuText, $trayMenuHover)

  function Set-TrayMenuRegion {
    param([System.Windows.Forms.ContextMenuStrip]$Menu)
    if ($null -eq $Menu -or $Menu.Width -le 0 -or $Menu.Height -le 0) { return }
    $diameter = 20
    $width = $Menu.Width - 1
    $height = $Menu.Height - 1
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    try {
      $path.AddArc(0, 0, $diameter, $diameter, 180, 90)
      $path.AddArc($width - $diameter, 0, $diameter, $diameter, 270, 90)
      $path.AddArc($width - $diameter, $height - $diameter, $diameter, $diameter, 0, 90)
      $path.AddArc(0, $height - $diameter, $diameter, $diameter, 90, 90)
      $path.CloseFigure()
      $oldRegion = $Menu.Region
      $Menu.Region = New-Object System.Drawing.Region($path)
      if ($null -ne $oldRegion) { $oldRegion.Dispose() }
    }
    finally { $path.Dispose() }
  }

  function Show-PreloadedMenu {
    if ($script:isClosing) { return }
    if (-not $window.IsVisible) {
      [void](Load-PowerSettingsFromDisk)
      [void](Load-LinkageSettingsFromDisk)
      Reset-ConfigSaveState
      Update-ConfigStatusDisplay
      $window.Show()
    }
    else {
      Update-ConfigStatusDisplay
      Refresh-MenuLayout
      $window.Activate()
    }
  }

  $script:HostTray = New-Object System.Windows.Forms.NotifyIcon
  if (Test-Path -LiteralPath $TrayIconPath) {
    $traySize = [System.Windows.Forms.SystemInformation]::SmallIconSize
    $script:HostTray.Icon = New-Object System.Drawing.Icon($TrayIconPath, $traySize)
  }
  else {
    $script:HostTray.Icon = [System.Drawing.SystemIcons]::Information
  }
  $script:HostTray.Text = 'PowerSavingPlan｜点击调整功耗'
  $trayMenuFont = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
  $script:HostTrayMenu = New-Object System.Windows.Forms.ContextMenuStrip
  $script:HostTrayMenu.Renderer = $script:TrayMenuRenderer
  $script:HostTrayMenu.Font = $trayMenuFont
  $script:HostTrayMenu.ShowImageMargin = $false
  $script:HostTrayMenu.ShowCheckMargin = $false
  $script:HostTrayMenu.DropShadowEnabled = $false
  $script:HostTrayMenu.AutoSize = $false
  $script:HostTrayMenu.BackColor = $trayMenuBackground
  $script:HostTrayMenu.ForeColor = $trayMenuText
  $script:HostTrayMenu.Add_HandleCreated({ Set-TrayMenuRegion -Menu $script:HostTrayMenu })
  $script:HostTrayMenu.Add_SizeChanged({ Set-TrayMenuRegion -Menu $script:HostTrayMenu })

  # 按文字实际尺寸定菜单项大小，四边留出相同空白，文字在菜单项里水平、垂直居中。
  $trayMenuTextWidth = 0
  $trayMenuTextHeight = 0
  foreach ($trayMenuLabel in @('调整功耗', '关闭程序')) {
    $measuredSize = [System.Windows.Forms.TextRenderer]::MeasureText($trayMenuLabel, $trayMenuFont, (New-Object System.Drawing.Size(0, 0)), [System.Windows.Forms.TextFormatFlags]::NoPadding)
    if ($measuredSize.Width -gt $trayMenuTextWidth) { $trayMenuTextWidth = $measuredSize.Width }
    if ($measuredSize.Height -gt $trayMenuTextHeight) { $trayMenuTextHeight = $measuredSize.Height }
  }
  # 文字绘制框比字形墨迹略大（左右各含约 5px 字距、上下各含约 3px 行距），按此补偿后四边留白约 14px：
  # 水平：textWidth + 18；垂直：textHeight + 21。悬停高亮内缩 (3,2) 后四边留白基本一致。
  $trayMenuItemWidth = $trayMenuTextWidth + 18
  $trayMenuItemHeight = $trayMenuTextHeight + 21

  $hostMenuItem = New-Object System.Windows.Forms.ToolStripMenuItem
  $hostMenuItem.Text = '调整功耗'
  $hostMenuItem.AutoSize = $false
  $hostMenuItem.Size = New-Object System.Drawing.Size($trayMenuItemWidth, $trayMenuItemHeight)
  $hostMenuItem.Padding = New-Object System.Windows.Forms.Padding(0)
  $hostMenuItem.Margin = New-Object System.Windows.Forms.Padding(0)
  $hostMenuItem.Add_Click({ Show-PreloadedMenu })
  [void]$script:HostTrayMenu.Items.Add($hostMenuItem)

  $hostExitMenuItem = New-Object System.Windows.Forms.ToolStripMenuItem
  $hostExitMenuItem.Text = '关闭程序'
  $hostExitMenuItem.AutoSize = $false
  $hostExitMenuItem.Size = New-Object System.Drawing.Size($trayMenuItemWidth, $trayMenuItemHeight)
  $hostExitMenuItem.Padding = New-Object System.Windows.Forms.Padding(0)
  $hostExitMenuItem.Margin = New-Object System.Windows.Forms.Padding(0)
  $hostExitMenuItem.Add_Click({
    if ($script:TraySessionExited) { return }
    # 若后台省电仍在运行，先写停止请求让 worker 恢复原电源方案，再退出托盘与窗口。
    $stopRequested = $false
    try { $stopRequested = [bool](Request-PowerSavingWorkerStop -StatePath $StatePath -StopPath $StopPath) } catch { }
    if ($stopRequested) {
      # worker 已改为 200ms 分段等待停止请求；最多等待 3 秒确认运行状态被清理。
      $stopDeadline = (Get-Date).AddSeconds(3)
      while ((Get-Date) -lt $stopDeadline) {
        if (-not (Test-Path -LiteralPath $StatePath)) { break }
        Start-Sleep -Milliseconds 100
      }
    }
    try { [void](Complete-NotificationQueue -TrayIcon $script:HostTray -QueueDir $NotificationQueueDir -LogPath $LogPath) } catch { }
    Write-TrayHostLog ('托盘菜单关闭程序：stopRequested=' + [string]$stopRequested)
    Exit-TraySession -Reason '菜单关闭程序'
    Stop-TrayProcessNow -Reason '菜单关闭程序'
    [System.Environment]::Exit(0)
  })
  [void]$script:HostTrayMenu.Items.Add($hostExitMenuItem)
  # ContextMenuStrip 默认自动宽度至少 128 且不随菜单项收缩，外包一层左侧 8px 空白导致文字偏左；
  # 关闭自动尺寸并把菜单宽度固定为菜单项宽度，使左右留白与上下留白一致。
  $trayMenuHeight = ($trayMenuItemHeight * $script:HostTrayMenu.Items.Count) + $script:HostTrayMenu.Padding.Top + $script:HostTrayMenu.Padding.Bottom
  $script:HostTrayMenu.Size = New-Object System.Drawing.Size($trayMenuItemWidth, $trayMenuHeight)
  $script:HostTray.Add_MouseClick({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-PreloadedMenu }
  })
  $script:HostTray.ContextMenuStrip = $script:HostTrayMenu
  if ($TrayMenuProbe) {
    # 隐藏探针：只构造菜单并输出结构，不显示托盘图标，供自动化测试校验。
    $probeItems = @($script:HostTrayMenu.Items | ForEach-Object { [string]$_.Text })
    $probeExitCount = @($script:HostTrayMenu.Items | Where-Object { $_.Text -eq '关闭程序' }).Count
    Write-Output ('TRAY_MENU_ITEMS=' + ($probeItems -join '|'))
    Write-Output ('TRAY_MENU_MIN_WIDTH=' + $script:HostTrayMenu.MinimumSize.Width)
    Write-Output ('TRAY_MENU_SIZE=' + $script:HostTrayMenu.Width + 'x' + $script:HostTrayMenu.Height)
    Write-Output ('TRAY_MENU_ITEM_SIZE=' + $hostMenuItem.Width + 'x' + $hostMenuItem.Height)
    Write-Output ('TRAY_MENU_EXIT_ITEM_SIZE=' + $hostExitMenuItem.Width + 'x' + $hostExitMenuItem.Height)
    Write-Output ('TRAY_MENU_TEXT_SIZE=' + $trayMenuTextWidth + 'x' + $trayMenuTextHeight)
    Write-Output ('TRAY_MENU_RENDERER=' + $script:TrayMenuRenderer.GetType().Name)
    Write-Output ('TRAY_MENU_EXIT_COUNT=' + $probeExitCount)
    $script:HostTrayMenu.Dispose()
    $script:HostTray.Dispose()
    exit 0
  }
  $script:HostTray.Visible = $true
  $script:LastTrayHeartbeatUtc = [DateTime]::UtcNow
  try {
    Ensure-PowerSavingPlanParentDirectory -FilePath $ReadyPath
    [void](Write-TrayHostReadyRecord -Path $ReadyPath -HeartbeatUtc $script:LastTrayHeartbeatUtc)
    Write-TrayHostLog ('托盘宿主已就绪 PID=' + $PID)
  }
  catch { }

  $script:StateMissingSince = $null
  $script:NotificationDrainSeconds = 3
  $script:HostTimer = New-Object System.Windows.Threading.DispatcherTimer
  $script:HostTimer.Interval = [TimeSpan]::FromMilliseconds(250)
  $script:HostTimer.Add_Tick({
    # 每 2 秒刷新 ready 心跳，供 worker 和 -ShowRequest 判断托盘宿主是否仍健康。
    $heartbeatNowUtc = [DateTime]::UtcNow
    if (($heartbeatNowUtc - $script:LastTrayHeartbeatUtc).TotalSeconds -ge 2) {
      $script:LastTrayHeartbeatUtc = $heartbeatNowUtc
      try { [void](Write-TrayHostReadyRecord -Path $ReadyPath -HeartbeatUtc $heartbeatNowUtc) } catch { }
    }

    $stateExists = Test-Path -LiteralPath $StatePath
    if ($stateExists) {
      $script:StateMissingSince = $null
      if (Test-Path -LiteralPath $SignalPath) {
        Remove-Item -LiteralPath $SignalPath -Force -ErrorAction SilentlyContinue
        Show-PreloadedMenu
      }
    }
    elseif ($null -eq $script:StateMissingSince) {
      $script:StateMissingSince = Get-Date
    }

    try {
      [void](Invoke-NotificationQueue -TrayIcon $script:HostTray -QueueDir $NotificationQueueDir -LogPath $LogPath)
    }
    catch { }

    if (-not $stateExists -and $null -ne $script:StateMissingSince -and ((Get-Date) - $script:StateMissingSince).TotalSeconds -ge $script:NotificationDrainSeconds) {
      try { [void](Complete-NotificationQueue -TrayIcon $script:HostTray -QueueDir $NotificationQueueDir -LogPath $LogPath) } catch { }
      Exit-TraySession -Reason '状态文件消失超时'
      Stop-TrayProcessNow -Reason '状态文件消失超时'
      [System.Environment]::Exit(0)
      return
    }
  })
  $script:HostTimer.Start()
  if ($ShowOnStart) {
    Show-PreloadedMenu
  }
  try {
    # 使用WPF Dispatcher消息循环，确保预加载窗口中的TextBox能接收键盘输入。
    # WinForms Application.Run虽然能显示WPF窗口，但此托管方式下键盘输入不会正常进入TextBox。
    [System.Windows.Threading.Dispatcher]::Run()
  }
  finally {
    if (-not $script:TraySessionExited) {
      $script:TraySessionExited = $true
      try { if ($null -ne $script:HostTimer) { $script:HostTimer.Stop() } } catch { }
      try { if ($null -ne $script:HostTray) { $script:HostTray.Visible = $false; $script:HostTray.Dispose() } } catch { }
      $script:HostTray = $null
      try { Unregister-DisplayHandlers } catch { }
      Remove-Item -LiteralPath $ReadyPath, $SignalPath -Force -ErrorAction SilentlyContinue
    }
  }
  }
  finally {
    Exit-NamedMutex $trayLock
  }
  # 清理完成后强制结束进程，避免 WPF/WinForms 后台线程让托盘宿主半退出残留。
  [System.Environment]::Exit(0)
  exit 0
}

$trayProbe = Enter-NamedMutex -Name $TrayMutexName -TimeoutSeconds 0
if ($null -eq $trayProbe) {
  if (Test-Path -LiteralPath $StatePath) {
    Write-SignalFile -Path $SignalPath -Content 'show'
    exit 0
  }
}
else {
  Exit-NamedMutex $trayProbe
}

$uiLock = Enter-NamedMutex -Name $UiMutexName -TimeoutSeconds 0
if ($null -eq $uiLock) {
  exit 0
}
try {
  [void]$window.ShowDialog()
}
finally {
  Exit-NamedMutex $uiLock
}
