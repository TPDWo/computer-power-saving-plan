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
  [switch]$ShowOnStart
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '功耗配置校验.ps1')
. (Join-Path $PSScriptRoot '进程互斥锁.ps1')
. (Join-Path $PSScriptRoot '文件原子写入.ps1')
. (Join-Path $PSScriptRoot '通知功能.ps1')
. (Join-Path $PSScriptRoot '传感器质量.ps1')

$SettingsPath = Join-Path $PSScriptRoot '功耗设置.json'
$LogoPath = Join-Path $PSScriptRoot '功耗图标.png'
$StatePath = Join-Path $PSScriptRoot '运行状态.json'
$SignalPath = Join-Path $PSScriptRoot '显示功耗窗口.request'
$ReadyPath = Join-Path $PSScriptRoot '界面主机.ready'
$TrayIconPath = Join-Path $PSScriptRoot '功耗托盘图标.ico'
$TrayMutexName = 'Local\DoubaoBatterySaver.TrayHost'
$UiMutexName = 'Local\DoubaoBatterySaver.UiWindow'
$watts = $script:WattsDefault
$autoAdjust = $true
$isCustom = $false

function Write-SignalFile {
  param([string]$Path, [string]$Content)
  try {
    Write-AtomicTextFile -Path $Path -Content $Content
  }
  catch { }
}

if ($ShowRequest) {
  $trayProbe = Enter-NamedMutex -Name $TrayMutexName -TimeoutSeconds 0
  if ($null -eq $trayProbe) {
    if (Test-Path -LiteralPath $StatePath) {
      Write-SignalFile -Path $SignalPath -Content 'show'
    }
    exit 0
  }
  Exit-NamedMutex $trayProbe
  if (Test-Path -LiteralPath $StatePath) {
    $arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -TrayHost -ShowOnStart"
    Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -ArgumentList $arguments | Out-Null
    exit 0
  }
  # 没有运行状态时继续进入独立窗口，由下方窗口互斥锁防止重复窗口。
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BatteryMenuDpi {
  [DllImport("user32.dll", SetLastError = true)]
  private static extern bool SetProcessDpiAwarenessContext(IntPtr context);
  public static void Enable() {
    try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch { }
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
  <Border x:Name="RootBorder" Width="388" CornerRadius="10" Background="$windowBrush" BorderBrush="$borderBrush" BorderThickness="1">
    <Border.LayoutTransform>
      <ScaleTransform x:Name="MenuScale" ScaleX="0.85" ScaleY="0.85"/>
    </Border.LayoutTransform>
    <Grid Margin="18,14,18,18">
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
          <TextBlock Text="电池省电计划" FontSize="14" FontWeight="SemiBold"/>
        </StackPanel>
        <Button x:Name="CloseButton" Grid.Column="2" Width="32" Height="32" Padding="0" Background="Transparent" BorderThickness="0" ToolTip="关闭">
          <Viewbox Width="14" Height="14">
            <Path Data="M 2,2 L 10,10 M 10,2 L 2,10" Stroke="$textBrush" StrokeThickness="1.3"
                  StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
          </Viewbox>
        </Button>
      </Grid>

      <Border Grid.Row="1" Margin="0,12,0,0" Padding="14,12" CornerRadius="8" Background="$cardBrush" BorderBrush="$borderBrush" BorderThickness="1">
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

      <Grid Grid.Row="2" Margin="14,12,14,0">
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

      <Border Grid.Row="3" Margin="0,12,0,0" Padding="14,11" CornerRadius="8" Background="$cardBrush" BorderBrush="$borderBrush" BorderThickness="1">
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

      <Border x:Name="CustomPanel" Grid.Row="2" Grid.RowSpan="4" Panel.ZIndex="20"
              HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,-52,14,0"
              Padding="10,9" CornerRadius="7" Background="$windowBrush" BorderBrush="$borderBrush" BorderThickness="1"
              Visibility="Collapsed">
        <Grid>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="52"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <TextBox x:Name="CustomWatts" Grid.Row="0" Grid.Column="0" Width="52" Height="30" Padding="2,0"
                   VerticalContentAlignment="Center" TextAlignment="Center" Focusable="True" IsTabStop="True"
                   Background="$inputBrush" Foreground="$textBrush" CaretBrush="$textBrush" BorderBrush="$borderBrush" FontSize="13"/>
          <TextBlock Grid.Row="0" Grid.Column="1" Margin="6,0,8,0" VerticalAlignment="Center" Text="W" FontSize="12" Foreground="$secondaryBrush"/>
          <Button x:Name="CustomAccept" Grid.Row="0" Grid.Column="2" Height="30" MinWidth="52" Padding="8,0" FontSize="11" VerticalAlignment="Center" Content="确定"/>
          <TextBlock x:Name="CustomError" Grid.Row="1" Grid.Column="0" Grid.ColumnSpan="3" Margin="0,6,0,0"
                     Foreground="#FFD13438" FontSize="10" Visibility="Collapsed" Text="请输入有效的瓦数。"/>
        </Grid>
      </Border>
      <Grid Grid.Row="6" Margin="0,12,0,0" HorizontalAlignment="Right">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <Button x:Name="CancelButton" Grid.Column="0" Margin="0,0,8,0" Height="36" MinWidth="82" Padding="12,0" VerticalContentAlignment="Center" Content="取消"/>
        <Button x:Name="SaveButton" Grid.Column="1" Style="{StaticResource PrimaryButton}" Height="36" MinWidth="96" Padding="12,0" VerticalContentAlignment="Center" Content="保存设置"/>
      </Grid>
    </Grid>
  </Border>
</Window>
"@

$window = [Windows.Markup.XamlReader]::Parse($xaml)
$rootBorder = $window.FindName('RootBorder')
$menuScale = $window.FindName('MenuScale')
$capText = $window.FindName('CapText')
$runtimeText = $window.FindName('RuntimeText')
$configStatusText = $window.FindName('ConfigStatusText')
$wattSlider = $window.FindName('WattSlider')
$tickCanvas = $window.FindName('TickCanvas')
$customButton = $window.FindName('CustomButton')
$customPanel = $window.FindName('CustomPanel')
$customWatts = $window.FindName('CustomWatts')
$customAccept = $window.FindName('CustomAccept')
$customError = $window.FindName('CustomError')
$autoToggle = $window.FindName('AutoToggle')
$saveButton = $window.FindName('SaveButton')
$cancelButton = $window.FindName('CancelButton')
$closeButton = $window.FindName('CloseButton')
$headerGrid = $window.FindName('HeaderGrid')
$script:selectedWatts = $watts
$script:customMode = $isCustom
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
$script:finalLeft = 0.0
$script:finalTop = 0.0
$script:baseMenuWidth = 388.0
$script:baseMenuHeight = 0.0

function Initialize-MenuMetrics {
  if ($script:baseMenuHeight -gt 0) { return }
  # 在窗口不可见时测量一次100%布局，作为所有DPI和分辨率下统一的基准。
  $oldScaleX = $menuScale.ScaleX
  $oldScaleY = $menuScale.ScaleY
  $menuScale.ScaleX = 1.0
  $menuScale.ScaleY = 1.0
  $window.UpdateLayout()
  $script:baseMenuHeight = [double]$rootBorder.ActualHeight
  if ($script:baseMenuHeight -le 0) { $script:baseMenuHeight = [double]$rootBorder.DesiredSize.Height }
  if ($script:baseMenuHeight -le 0) { $script:baseMenuHeight = 398.0 }
  $menuScale.ScaleX = $oldScaleX
  $menuScale.ScaleY = $oldScaleY
}

function Get-FitMenuScale {
  param([double]$AreaWidth, [double]$AreaHeight)
  Initialize-MenuMetrics
  $availableWidth = [math]::Max(1.0, $AreaWidth - 24.0)
  $availableHeight = [math]::Max(1.0, $AreaHeight - 24.0)
  $fitScale = [math]::Min($availableWidth / $script:baseMenuWidth, $availableHeight / $script:baseMenuHeight)
  # 正常屏幕保持最初尺寸的85%；只有工作区不足时才继续缩小，避免超出屏幕。
  return [math]::Max(0.20, [math]::Min(0.85, $fitScale))
}

function Update-MenuScale {
  $area = [System.Windows.SystemParameters]::WorkArea
  $scale = Get-FitMenuScale -AreaWidth $area.Width -AreaHeight $area.Height
  $menuScale.ScaleX = $scale
  $menuScale.ScaleY = $scale
}

$positionWindow = {
  $area = [System.Windows.SystemParameters]::WorkArea
  $windowWidth = [double]$window.ActualWidth
  $windowHeight = [double]$window.ActualHeight
  if ($windowWidth -le 0) { $windowWidth = $script:baseMenuWidth * $menuScale.ScaleX }
  if ($windowHeight -le 0) { $windowHeight = $script:baseMenuHeight * $menuScale.ScaleY }
  $left = $area.Right - $windowWidth - 12.0
  $top = $area.Bottom - $windowHeight - 12.0
  # 分辨率或DPI变化后，防止旧坐标把窗口留在屏幕外。
  $script:finalLeft = [math]::Max($area.Left + 12.0, $left)
  $script:finalTop = [math]::Max($area.Top + 12.0, $top)
}

function Refresh-MenuLayout {
  if ($script:isClosing) { return }
  Update-MenuScale
  $window.UpdateLayout()
  & $positionWindow
  Update-TickPositions
  if ($window.IsVisible) {
    $window.BeginAnimation([System.Windows.Window]::LeftProperty, $null)
    $window.BeginAnimation([System.Windows.Window]::TopProperty, $null)
    $window.Left = $script:finalLeft
    $window.Top = $script:finalTop
  }
}

function Request-MenuLayoutRefresh {
  if ($script:isClosing) { return }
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

$wattSlider.Add_ValueChanged({
  if ($script:LoadingSettings) { return }
  # 移动滑块会放弃尚未确认的自定义输入。
  $customPanel.Visibility = 'Collapsed'
  $script:selectedWatts = [double]$wattSlider.Value
  $script:customMode = $false
  $customWatts.Text = Format-Watts $script:selectedWatts
  Update-Display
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

function Confirm-CustomWatts {
  $parsedValue = 0.0
  $reason = ''
  if (-not (ConvertTo-CustomWatts -Text $customWatts.Text -Value ([ref]$parsedValue) -Reason ([ref]$reason))) {
    $customError.Text = if ([string]::IsNullOrWhiteSpace($reason)) { Get-WattsFormatHint } else { $reason }
    $customError.Visibility = 'Visible'
    [void][System.Windows.Input.Keyboard]::Focus($customWatts)
    $customWatts.SelectAll()
    return $false
  }
  $script:selectedWatts = $parsedValue
  $script:customMode = $true
  $customPanel.Visibility = 'Collapsed'
  $window.Activate()
  Update-Display
  return $true
}

$customButton.Add_Click({
  if ($customPanel.Visibility -eq 'Visible') {
    $customPanel.Visibility = 'Collapsed'
    return
  }
  $customWatts.Text = Format-Watts $script:selectedWatts
  $customError.Text = Get-WattsFormatHint
  $customError.Visibility = 'Collapsed'
  $customPanel.Visibility = 'Visible'
  $window.Activate()
  $window.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::Input, [System.Action]{
    if ($customPanel.Visibility -eq 'Visible') {
      [void]$customWatts.Focus()
      [void][System.Windows.Input.Keyboard]::Focus($customWatts)
      $customWatts.SelectAll()
    }
  }) | Out-Null
})
$customWatts.Add_TextChanged({
  if ($customPanel.Visibility -ne 'Visible') { return }
  # 输入过程只编辑文本，不更新主界面功耗或待保存值；点击“确定”后才确认。
  $customError.Visibility = 'Collapsed'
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
      }
    }
    catch {
      $eventArgs.CancelCommand()
      $customError.Text = Get-WattsFormatHint
      $customError.Visibility = 'Visible'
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
    $customPanel.Visibility = 'Collapsed'
    $eventArgs.Handled = $true
  }
})
$cancelButton.Add_Click({ Close-PowerMenu })
$closeButton.Add_Click({ Close-PowerMenu })
$headerGrid.Add_MouseLeftButtonDown({
  $customPanel.Visibility = 'Collapsed'
  if ($_.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) { $window.DragMove() }
})
$window.Add_KeyDown({
  param($sender, $eventArgs)
  if ($eventArgs.Key -eq [System.Windows.Input.Key]::Escape) {
    if ($customPanel.Visibility -eq 'Visible') {
      $customPanel.Visibility = 'Collapsed'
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
  param([string]$Path = $SettingsPath)
  $value = if ($script:customMode) { $script:selectedWatts } else { [double]$wattSlider.Value }
  $reason = ''
  if (-not (Test-ValidWattsValue -Value $value -Reason ([ref]$reason))) {
    throw ('功耗设置无效：' + $reason)
  }
  $normalized = [math]::Round($value, $script:WattsMaxDecimals, [System.MidpointRounding]::AwayFromZero)
  return (Save-PowerSettingsFile -Path $Path -MaximumTargetWatts $normalized -AutoAdjust ([bool]$autoToggle.IsChecked) -IsCustom ([bool]$script:customMode))
}

$saveButton.Add_Click({
  if ($customPanel.Visibility -eq 'Visible') {
    $customError.Text = '请先点击“确定”应用输入。'
    $customError.Visibility = 'Visible'
    return
  }
  try {
    $null = Save-PowerSettings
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
  $window.Opacity = 0
  Update-MenuScale
  $window.UpdateLayout()
  & $positionWindow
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
  Update-MenuScale
  $testArea = [System.Windows.SystemParameters]::WorkArea
  $expectedScale = Get-FitMenuScale -AreaWidth $testArea.Width -AreaHeight $testArea.Height
  if ([math]::Abs($menuScale.ScaleX - $expectedScale) -gt 0.001 -or [math]::Abs($menuScale.ScaleY - $expectedScale) -gt 0.001) {
    throw '主菜单缩放与当前工作区不匹配。'
  }
  if ([math]::Abs((Get-FitMenuScale -AreaWidth 1920 -AreaHeight 1080) - 0.85) -gt 0.001) {
    throw '充足工作区下未保持最初尺寸的85%。'
  }
  $smallAreaScale = Get-FitMenuScale -AreaWidth 480 -AreaHeight 360
  if ($smallAreaScale -ge 0.85 -or $smallAreaScale -le 0) { throw '小工作区下没有自动缩小窗口。' }
  $window.UpdateLayout()
  & $positionWindow
  if ($script:finalLeft -lt $testArea.Left -or $script:finalTop -lt $testArea.Top) {
    throw '窗口位置超出当前工作区。'
  }
  if ($customWatts.Width -ne 52) { throw '自定义功耗输入框宽度不是52。' }
  if ($runtimeText.TextWrapping -ne [System.Windows.TextWrapping]::Wrap) { throw '运行状态说明未启用自动换行。' }
  $abnormalRuntimeText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60; DataQuality = 'PluggedNoDischarge'; DataQualitySuffix = '插电中，无放电数据' })
  if ($abnormalRuntimeText -ne '当前目标 15.5 W · CPU 上限 60% · 插电中，无放电数据') { throw '异常传感器后缀未正确拼接到运行状态文案。' }
  $normalRuntimeText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 60 })
  if ($normalRuntimeText -ne '当前目标 15.5 W · CPU 上限 60%') { throw '正常状态运行文案发生变化。' }
  $basePowerRuntimeText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 20; BasePowerExceedsLimit = $true })
  if ($basePowerRuntimeText -ne '当前目标 15.5 W · CPU 上限 20% · 基础功耗超限') { throw '基础功耗超限后缀未正确拼接到运行状态文案。' }
  $combinedRuntimeText = Get-RuntimeStatusText -State ([pscustomobject]@{ TargetWatts = 15.5; CurrentMax = 20; DataQuality = 'PluggedNoDischarge'; DataQualitySuffix = '插电中，无放电数据'; BasePowerExceedsLimit = $true })
  if ($combinedRuntimeText -ne '当前目标 15.5 W · CPU 上限 20% · 插电中，无放电数据 · 基础功耗超限') { throw '异常传感器与基础功耗超限后缀组合不正确。' }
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
  Write-Output '验证通过：主菜单85%，输入框宽52，输入时不更新功耗，19.5W确认后可正确保存，统一瓦数校验会拦截非法、超范围及超小数位输入。'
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
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing

  function Show-PreloadedMenu {
    if ($script:isClosing) { return }
    if (-not $window.IsVisible) {
      [void](Load-PowerSettingsFromDisk)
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
  $script:HostTray.Text = '电池省电计划｜点击调整功耗'
  $script:HostTray.ContextMenuStrip = New-Object System.Windows.Forms.ContextMenuStrip
  $hostMenuItem = $script:HostTray.ContextMenuStrip.Items.Add('调整功耗')
  $hostMenuItem.Add_Click({ Show-PreloadedMenu })
  $script:HostTray.Add_MouseClick({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-PreloadedMenu }
  })
  $script:HostTray.Visible = $true
  try {
    Write-AtomicTextFile -Path $ReadyPath -Content ([string]$PID)
  }
  catch { }

  $script:StateMissingSince = $null
  $script:NotificationDrainSeconds = 3
  $script:HostTimer = New-Object System.Windows.Threading.DispatcherTimer
  $script:HostTimer.Interval = [TimeSpan]::FromMilliseconds(250)
  $script:HostTimer.Add_Tick({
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
      [void](Invoke-NotificationQueue -TrayIcon $script:HostTray -QueueDir $NotificationQueueDir)
    }
    catch { }

    if (-not $stateExists -and $null -ne $script:StateMissingSince -and ((Get-Date) - $script:StateMissingSince).TotalSeconds -ge $script:NotificationDrainSeconds) {
      $script:HostTimer.Stop()
      $script:isClosing = $true
      $script:HostTray.Visible = $false
      Remove-Item -LiteralPath $ReadyPath, $SignalPath -Force -ErrorAction SilentlyContinue
      $window.Close()
      [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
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
    $script:HostTimer.Stop()
    $script:HostTray.Visible = $false
    $script:HostTray.Dispose()
    Unregister-DisplayHandlers
    Remove-Item -LiteralPath $ReadyPath, $SignalPath -Force -ErrorAction SilentlyContinue
  }
  }
  finally {
    Exit-NamedMutex $trayLock
  }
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
