# LinkageMode.ps1
# 第 11 项：区分“纯手动”和“工具箱联动”模式，提供模式配置读写与环境静默等待判定。
# 约束：不读取插拔电或供电模式来启停；模式只由显式设置和 -On/-Off 命令决定。

$script:LinkageModeManual = 'Manual'
$script:LinkageModeToolbox = 'Toolbox'
$script:LinkageSettingsSchemaVersion = 1
$script:LinkageQuietSeconds = 15
$script:LinkageMaxWaitSeconds = 60

function ConvertTo-LinkageMode {
  param([AllowNull()][object]$Mode)
  $text = ([string]$Mode).Trim()
  if ([string]::Equals($text, $script:LinkageModeToolbox, [System.StringComparison]::OrdinalIgnoreCase)) {
    return $script:LinkageModeToolbox
  }
  if ([string]::Equals($text, $script:LinkageModeManual, [System.StringComparison]::OrdinalIgnoreCase)) {
    return $script:LinkageModeManual
  }
  return $null
}

function Get-LinkageModeLabel {
  param([AllowNull()][object]$Mode)
  $normalized = ConvertTo-LinkageMode -Mode $Mode
  if ($normalized -eq $script:LinkageModeToolbox) { return '工具箱联动' }
  return '纯手动'
}

function Get-LinkageModeHint {
  param([AllowNull()][object]$Mode)
  $normalized = ConvertTo-LinkageMode -Mode $Mode
  if ($normalized -eq $script:LinkageModeToolbox) {
    return '等待显卡、显示参数和电源方案稳定后再开始反馈控制；外部切走方案时主动让出。'
  }
  return '仅使用 -On / -Off 控制，不读取供电状态；外部切走方案时重新应用。'
}

function Get-LinkagePropertyValue {
  param([AllowNull()][object]$Object, [string]$Name)
  if ($null -eq $Object -or [string]::IsNullOrWhiteSpace($Name)) { return $null }
  $property = $Object.PSObject.Properties[$Name]
  if ($null -eq $property) { return $null }
  return $property.Value
}

function ConvertTo-LinkageInteger {
  param([AllowNull()][object]$Value, [ref]$Parsed)
  if ($null -ne $Parsed) { $Parsed.Value = 0 }
  if ($null -eq $Value -or $Value -is [bool]) { return $false }
  try {
    $numeric = [double]$Value
    if ([double]::IsNaN($numeric) -or [double]::IsInfinity($numeric)) { return $false }
    if ($numeric -lt 0 -or $numeric -gt 2147483647) { return $false }
    if ([math]::Abs($numeric - [math]::Floor($numeric)) -gt 1e-9) { return $false }
    if ($null -ne $Parsed) { $Parsed.Value = [int]$numeric }
    return $true
  }
  catch { return $false }
}

function Read-LinkageSettingsFile {
  param([Parameter(Mandatory = $true)][string]$Path)
  $result = [pscustomobject]@{
    Success = $true
    FileExists = $false
    IsDefault = $true
    SchemaVersion = 1
    Mode = $script:LinkageModeManual
    UpdatedAt = ''
    ErrorMessage = ''
  }
  if ([string]::IsNullOrWhiteSpace($Path)) {
    $result.Success = $false
    $result.ErrorMessage = '联动设置文件路径为空。'
    return $result
  }
  try {
    if (-not (Test-Path -LiteralPath $Path)) {
      return $result
    }
    $result.FileExists = $true
    $saved = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $saved) { throw '联动设置文件内容为空。' }

    $schemaRaw = Get-LinkagePropertyValue -Object $saved -Name 'SchemaVersion'
    if ($null -eq $schemaRaw) { throw '缺少联动设置架构版本。' }
    $parsedSchema = 0
    if (-not (ConvertTo-LinkageInteger -Value $schemaRaw -Parsed ([ref]$parsedSchema)) -or $parsedSchema -lt 1) {
      throw '联动设置架构版本无效。'
    }
    if ($parsedSchema -gt $script:LinkageSettingsSchemaVersion) {
      throw ('联动设置架构版本过新（{0}），当前程序最高支持 {1}。' -f $parsedSchema, $script:LinkageSettingsSchemaVersion)
    }

    $modeRaw = Get-LinkagePropertyValue -Object $saved -Name 'Mode'
    if ($null -eq $modeRaw) { throw '缺少运行模式字段。' }
    $normalizedMode = ConvertTo-LinkageMode -Mode $modeRaw
    if ($null -eq $normalizedMode) { throw '运行模式字段无效，只支持 Manual 或 Toolbox。' }

    $updatedAt = Get-LinkagePropertyValue -Object $saved -Name 'UpdatedAt'
    if ($null -ne $updatedAt) { $result.UpdatedAt = [string]$updatedAt }
    $result.SchemaVersion = [int]$parsedSchema
    $result.Mode = [string]$normalizedMode
    $result.IsDefault = $false
    $result.Success = $true
    $result.ErrorMessage = ''
    return $result
  }
  catch {
    $result.Success = $false
    $result.Mode = $script:LinkageModeManual
    $result.IsDefault = $false
    $result.ErrorMessage = $_.Exception.Message
    return $result
  }
}

function Save-LinkageSettingsFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Mode
  )
  $normalizedMode = ConvertTo-LinkageMode -Mode $Mode
  if ($null -eq $normalizedMode) { throw '运行模式无效，只支持 Manual 或 Toolbox。' }
  $settings = [pscustomobject]@{
    SchemaVersion = $script:LinkageSettingsSchemaVersion
    Mode = $normalizedMode
    UpdatedAt = [DateTimeOffset]::Now.ToString('o')
  }
  $parentDir = Split-Path -Parent $Path
  if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not [System.IO.Directory]::Exists($parentDir)) {
    [void][System.IO.Directory]::CreateDirectory($parentDir)
  }
  Write-AtomicJsonFile -Path $Path -Object $settings
  return $settings
}

function Save-UserPreferenceSettings {
  param(
    [Parameter(Mandatory = $true)][string]$PowerPath,
    [Parameter(Mandatory = $true)][double]$MaximumTargetWatts,
    [Parameter(Mandatory = $true)][bool]$AutoAdjust,
    [bool]$IsCustom = $false,
    [Parameter(Mandatory = $true)][string]$LinkagePath,
    [Parameter(Mandatory = $true)][string]$LinkageMode
  )
  if ([string]::Equals([System.IO.Path]::GetFullPath($PowerPath), [System.IO.Path]::GetFullPath($LinkagePath), [System.StringComparison]::OrdinalIgnoreCase)) {
    throw '功耗设置与联动设置不能写入同一个文件。'
  }
  $settingsLock = Enter-NamedMutex -Name 'Local\PowerSavingPlan.SettingsTransaction' -TimeoutSeconds 10
  if ($null -eq $settingsLock) { throw '另一个设置保存操作尚未完成，请稍后重试。' }
  $powerExisted = $false
  $powerBackupPath = $null
  $restoreTempPath = $null
  $replaceBackupPath = $null
  try {
    $powerExisted = [System.IO.File]::Exists($PowerPath)
    if ($powerExisted) {
      $powerBackupPath = $PowerPath + '.transaction.' + [guid]::NewGuid().ToString('N') + '.bak'
      [System.IO.File]::Copy($PowerPath, $powerBackupPath, $false)
    }
    $powerResult = Save-PowerSettingsFile -Path $PowerPath -MaximumTargetWatts $MaximumTargetWatts -AutoAdjust $AutoAdjust -IsCustom $IsCustom
    try {
      $linkageResult = Save-LinkageSettingsFile -Path $LinkagePath -Mode $LinkageMode
    }
    catch {
      $saveError = $_.Exception.Message
      try {
        if ($powerExisted) {
          $restoreTempPath = $PowerPath + '.rollback.' + [guid]::NewGuid().ToString('N') + '.tmp'
          [System.IO.File]::Copy($powerBackupPath, $restoreTempPath, $false)
          $replaceBackupPath = $restoreTempPath + '.bak'
          [System.IO.File]::Replace($restoreTempPath, $PowerPath, $replaceBackupPath)
        }
        elseif ([System.IO.File]::Exists($PowerPath)) {
          [System.IO.File]::Delete($PowerPath)
        }
      }
      catch {
        throw ('联动设置保存失败，且功耗设置回滚失败：{0}；回滚原因：{1}' -f $saveError, $_.Exception.Message)
      }
      throw ('设置未保存，已恢复原功耗设置：' + $saveError)
    }
    return [pscustomobject]@{ Power = $powerResult; Linkage = $linkageResult }
  }
  finally {
    foreach ($temporaryPath in @($powerBackupPath, $restoreTempPath, $replaceBackupPath)) {
      if (-not [string]::IsNullOrWhiteSpace([string]$temporaryPath)) {
        try { if ([System.IO.File]::Exists($temporaryPath)) { [System.IO.File]::Delete($temporaryPath) } } catch { }
      }
    }
    Exit-NamedMutex $settingsLock
  }
}

function Test-LinkageWaitingState {
  param([AllowNull()][object]$Mode, [AllowNull()][object]$Phase)
  $normalized = ConvertTo-LinkageMode -Mode $Mode
  if ($null -eq $normalized) { $normalized = $script:LinkageModeManual }
  return ($normalized -eq $script:LinkageModeToolbox -and ([string]$Phase) -eq 'WaitingStable')
}

function Test-LinkageFeedbackAllowed {
  param([AllowNull()][object]$Mode, [AllowNull()][object]$Phase)
  return (-not (Test-LinkageWaitingState -Mode $Mode -Phase $Phase))
}

function Get-LinkageExternalSchemeAction {
  param(
    [AllowNull()][object]$Mode,
    [AllowNull()][object]$ActiveSchemeGuid,
    [AllowNull()][object]$SaverSchemeGuid
  )
  $active = ([string]$ActiveSchemeGuid).Trim().ToLowerInvariant()
  $saver = ([string]$SaverSchemeGuid).Trim().ToLowerInvariant()
  if (-not [string]::IsNullOrWhiteSpace($saver) -and $active -eq $saver) { return 'None' }
  $normalized = ConvertTo-LinkageMode -Mode $Mode
  if ($normalized -eq $script:LinkageModeToolbox) { return 'Yield' }
  return 'Reapply'
}

function New-LinkageEnvironmentSnapshot {
  param(
    [AllowNull()][object]$ActiveSchemeGuid,
    [AllowNull()][object]$GpuSignature,
    [AllowNull()][object]$DisplaySignature
  )
  $scheme = ([string]$ActiveSchemeGuid).Trim().ToLowerInvariant()
  $gpu = ([string]$GpuSignature).Trim()
  $display = ([string]$DisplaySignature).Trim()
  return [pscustomobject]@{
    ActiveSchemeGuid = $scheme
    GpuSignature = $gpu
    DisplaySignature = $display
    Key = ('{0}|{1}|{2}' -f $scheme, $gpu, $display)
  }
}

function ConvertTo-LinkageUtcTime {
  param([AllowNull()][object]$Value)
  if ($null -eq $Value) { return $null }
  if ($Value -is [DateTime]) {
    $dt = [DateTime]$Value
    if ($dt.Kind -eq [DateTimeKind]::Unspecified) { return [DateTime]::SpecifyKind($dt, [DateTimeKind]::Utc) }
    return $dt.ToUniversalTime()
  }
  $text = ([string]$Value).Trim()
  if ([string]::IsNullOrWhiteSpace($text)) { return $null }
  try {
    $dto = [DateTimeOffset]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
    return $dto.UtcDateTime
  }
  catch { return $null }
}

function New-LinkageWaitState {
  param(
    [Parameter(Mandatory = $true)][object]$Snapshot,
    [DateTime]$StartedUtc = [DateTime]::UtcNow,
    [double]$QuietSeconds = $script:LinkageQuietSeconds,
    [double]$MaxWaitSeconds = $script:LinkageMaxWaitSeconds
  )
  $started = ConvertTo-LinkageUtcTime -Value $StartedUtc
  if ($null -eq $started) { $started = [DateTime]::UtcNow }
  $quiet = [math]::Max(0.0, [double]$QuietSeconds)
  $maxWait = [math]::Max($quiet, [double]$MaxWaitSeconds)
  return [pscustomobject]@{
    StartedUtc = $started
    QuietSinceUtc = $started
    LastSnapshotKey = [string]$Snapshot.Key
    QuietSeconds = $quiet
    MaxWaitSeconds = $maxWait
    LastDecision = $null
  }
}

function Get-LinkageWaitDecision {
  param(
    [Parameter(Mandatory = $true)][object]$WaitState,
    [Parameter(Mandatory = $true)][object]$Snapshot,
    [DateTime]$NowUtc = [DateTime]::UtcNow
  )
  $now = ConvertTo-LinkageUtcTime -Value $NowUtc
  if ($null -eq $now) { $now = [DateTime]::UtcNow }
  $started = ConvertTo-LinkageUtcTime -Value $WaitState.StartedUtc
  if ($null -eq $started) { $started = $now }
  $quietSince = ConvertTo-LinkageUtcTime -Value $WaitState.QuietSinceUtc
  if ($null -eq $quietSince) { $quietSince = $started }
  $quietSeconds = [math]::Max(0.0, [double]$WaitState.QuietSeconds)
  $maxWaitSeconds = [math]::Max($quietSeconds, [double]$WaitState.MaxWaitSeconds)

  $changed = ([string]$Snapshot.Key -ne [string]$WaitState.LastSnapshotKey)
  if ($changed) {
    $WaitState.LastSnapshotKey = [string]$Snapshot.Key
    $WaitState.QuietSinceUtc = $now
    $quietSince = $now
  }

  $elapsed = [math]::Max(0.0, ($now - $started).TotalSeconds)
  $quietElapsed = [math]::Max(0.0, ($now - $quietSince).TotalSeconds)
  $settled = ($quietElapsed -ge ($quietSeconds - 0.000001))
  $timedOut = ((-not $settled) -and ($elapsed -ge ($maxWaitSeconds - 0.000001)))
  $remaining = [math]::Max(0.0, ($quietSeconds - $quietElapsed))
  $quietUntil = $now.AddSeconds($remaining)
  $decision = [pscustomobject]@{
    Changed = $changed
    Settled = $settled
    TimedOut = $timedOut
    ElapsedSeconds = $elapsed
    QuietElapsedSeconds = $quietElapsed
    QuietUntilUtc = $quietUntil.ToString('o')
  }
  $WaitState.LastDecision = $decision
  return $decision
}

function Get-LinkageDisplaySignature {
  if (-not ('BatteryLinkageDisplay' -as [type])) {
    $null = Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class BatteryLinkageDisplay {
  [StructLayout(LayoutKind.Sequential)]
  private struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  private struct MONITORINFOEX {
    public int cbSize;
    public RECT rcMonitor;
    public RECT rcWork;
    public uint dwFlags;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szDevice;
  }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  private struct DEVMODE {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
    public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra; public int dmFields;
    public int dmPositionX; public int dmPositionY; public int dmDisplayOrientation; public int dmDisplayFixedOutput;
    public short dmColor; public short dmDuplex; public short dmYResolution; public short dmTTOption; public short dmCollate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
    public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight;
    public int dmDisplayFlags; public int dmDisplayFrequency;
    public int dmICMMethod; public int dmICMIntent; public int dmMediaType; public int dmDitherType;
    public int dmReserved1; public int dmReserved2; public int dmPanningWidth; public int dmPanningHeight;
  }
  private delegate bool MonitorEnumDelegate(IntPtr hMonitor, IntPtr hdc, ref RECT lprcMonitor, IntPtr dwData);
  [DllImport("user32.dll")]
  private static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MonitorEnumDelegate lpfnEnum, IntPtr dwData);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "GetMonitorInfoW")]
  private static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFOEX lpmi);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "EnumDisplaySettingsW")]
  private static extern bool EnumDisplaySettings(string lpszDeviceName, int iModeNum, ref DEVMODE lpDevMode);
  [DllImport("shcore.dll")]
  private static extern int GetDpiForMonitor(IntPtr hmonitor, int dpiType, out uint dpiX, out uint dpiY);
  public static string GetSignature() {
    try {
      List<string> parts = new List<string>();
      MonitorEnumDelegate callback = delegate(IntPtr hMonitor, IntPtr hdc, ref RECT rect, IntPtr data) {
        try {
          MONITORINFOEX info = new MONITORINFOEX();
          info.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
          if (GetMonitorInfo(hMonitor, ref info)) {
            uint dx = 96;
            uint dy = 96;
            try {
              if (GetDpiForMonitor(hMonitor, 0, out dx, out dy) != 0 || dx == 0 || dy == 0) { dx = 96; dy = 96; }
            }
            catch { dx = 96; dy = 96; }
            int width = 0;
            int height = 0;
            int frequency = 0;
            try {
              DEVMODE dm = new DEVMODE();
              dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
              if (EnumDisplaySettings(info.szDevice, -1, ref dm)) {
                width = dm.dmPelsWidth;
                height = dm.dmPelsHeight;
                frequency = dm.dmDisplayFrequency;
              }
            }
            catch { }
            string primary = ((info.dwFlags & 1) != 0) ? "primary" : "secondary";
            parts.Add(string.Format("{0}|{1},{2},{3},{4}|{5}x{6}@{7}|{8}x{9}|{10}", info.szDevice,
              info.rcMonitor.Left, info.rcMonitor.Top, info.rcMonitor.Right, info.rcMonitor.Bottom,
              width, height, frequency, dx, dy, primary));
          }
        }
        catch { }
        return true;
      };
      EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, callback, IntPtr.Zero);
      if (parts.Count == 0) { return ""; }
      parts.Sort(StringComparer.Ordinal);
      return string.Join(";", parts.ToArray());
    }
    catch { return ""; }
  }
}
'@
  }
  try { return [string][BatteryLinkageDisplay]::GetSignature() }
  catch { return '' }
}