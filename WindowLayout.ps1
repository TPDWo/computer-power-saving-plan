# WindowLayout.ps1
# 多显示器与 DPI 适配的纯逻辑模块：DPI 换算、缩放策略、四边定位与边界校验。
# 不访问 GUI，可在本地 Windows PowerShell 5.1 中独立测试。

$script:MenuLayoutBaseWidth = 388.0
$script:MenuLayoutDefaultHeight = 398.0
$script:MenuLayoutMaxScale = 0.85
$script:MenuLayoutMinScale = 0.70
$script:MenuLayoutEdgeMargin = 12.0

function ConvertTo-DipLength {
  param(
    [double]$Pixels,
    [double]$Dpi = 96.0
  )
  if ([double]::IsNaN($Pixels) -or [double]::IsInfinity($Pixels)) { throw '像素长度无效。' }
  if ([double]::IsNaN($Dpi) -or [double]::IsInfinity($Dpi) -or $Dpi -le 0) { $Dpi = 96.0 }
  return ($Pixels * 96.0 / $Dpi)
}

function New-MenuDipWorkArea {
  param(
    [double]$Left,
    [double]$Top,
    [double]$Width,
    [double]$Height,
    [double]$DpiX = 96.0,
    [double]$DpiY = 96.0
  )
  if ([double]::IsNaN($Width) -or [double]::IsInfinity($Width) -or $Width -le 0) { throw '工作区宽度必须大于 0。' }
  if ([double]::IsNaN($Height) -or [double]::IsInfinity($Height) -or $Height -le 0) { throw '工作区高度必须大于 0。' }
  if ([double]::IsNaN($DpiX) -or [double]::IsInfinity($DpiX) -or $DpiX -le 0) { $DpiX = 96.0 }
  if ([double]::IsNaN($DpiY) -or [double]::IsInfinity($DpiY) -or $DpiY -le 0) { $DpiY = 96.0 }
  $leftDip = ConvertTo-DipLength -Pixels $Left -Dpi $DpiX
  $topDip = ConvertTo-DipLength -Pixels $Top -Dpi $DpiY
  $widthDip = ConvertTo-DipLength -Pixels $Width -Dpi $DpiX
  $heightDip = ConvertTo-DipLength -Pixels $Height -Dpi $DpiY
  return [pscustomobject]@{
    Left = $leftDip
    Top = $topDip
    Width = $widthDip
    Height = $heightDip
    Right = $leftDip + $widthDip
    Bottom = $topDip + $heightDip
    DpiX = $DpiX
    DpiY = $DpiY
  }
}

function Get-MenuLayoutMetrics {
  param(
    [Parameter(Mandatory = $true)][object]$WorkArea,
    [double]$BaseWidth = $script:MenuLayoutBaseWidth,
    [double]$NormalBaseHeight = $script:MenuLayoutDefaultHeight,
    [double]$CompactBaseHeight = $script:MenuLayoutDefaultHeight,
    [double]$MaxScale = $script:MenuLayoutMaxScale,
    [double]$MinScale = $script:MenuLayoutMinScale,
    [double]$EdgeMargin = $script:MenuLayoutEdgeMargin
  )
  if ($BaseWidth -le 0 -or $NormalBaseHeight -le 0 -or $CompactBaseHeight -le 0) {
    throw '基础窗口尺寸必须大于 0。'
  }
  if ($MinScale -le 0 -or $MaxScale -lt $MinScale) { throw '缩放范围无效。' }
  if ($EdgeMargin -lt 0) { throw '安全边距不能为负。' }
  $workLeft = [double]$WorkArea.Left
  $workTop = [double]$WorkArea.Top
  $workRight = [double]$WorkArea.Right
  $workBottom = [double]$WorkArea.Bottom
  $workWidth = $workRight - $workLeft
  $workHeight = $workBottom - $workTop
  if ($workWidth -le 0 -or $workHeight -le 0) { throw '显示器工作区无效。' }

  $availableWidth = [math]::Max(1.0, $workWidth - (2.0 * $EdgeMargin))
  $availableHeight = [math]::Max(1.0, $workHeight - (2.0 * $EdgeMargin))
  $normalFitScale = [math]::Min($availableWidth / $BaseWidth, $availableHeight / $NormalBaseHeight)
  $useCompact = $normalFitScale -lt ($MinScale - 1e-9)
  $activeBaseHeight = if ($useCompact) { $CompactBaseHeight } else { $NormalBaseHeight }
  $fitScale = [math]::Min($availableWidth / $BaseWidth, $availableHeight / $activeBaseHeight)
  $scale = [math]::Max($MinScale, [math]::Min($MaxScale, $fitScale))
  $contentWidth = $BaseWidth * $scale
  $contentHeight = $activeBaseHeight * $scale
  $needsHorizontalScroll = $contentWidth -gt ($availableWidth + 1e-6)
  $needsVerticalScroll = $contentHeight -gt ($availableHeight + 1e-6)

  return [pscustomobject]@{
    WorkArea = $WorkArea
    AvailableWidth = $availableWidth
    AvailableHeight = $availableHeight
    NormalFitScale = $normalFitScale
    UseCompact = [bool]$useCompact
    FitScale = $fitScale
    Scale = $scale
    ContentWidth = $contentWidth
    ContentHeight = $contentHeight
    WindowWidth = [math]::Min($contentWidth, $availableWidth)
    WindowHeight = [math]::Min($contentHeight, $availableHeight)
    MaxWindowWidth = $availableWidth
    MaxWindowHeight = $availableHeight
    NeedsHorizontalScroll = [bool]$needsHorizontalScroll
    NeedsVerticalScroll = [bool]$needsVerticalScroll
  }
}

function Get-MenuWindowPosition {
  param(
    [Parameter(Mandatory = $true)][object]$WorkArea,
    [double]$WindowWidth,
    [double]$WindowHeight,
    [double]$EdgeMargin = $script:MenuLayoutEdgeMargin,
    [ValidateSet('BottomRight', 'Preserve', 'PreserveBottom')][string]$Mode = 'BottomRight',
    $CurrentLeft = $null,
    $CurrentTop = $null,
    $CurrentBottom = $null
  )
  if ([double]::IsNaN($WindowWidth) -or [double]::IsNaN($WindowHeight) -or $WindowWidth -le 0 -or $WindowHeight -le 0) {
    throw '窗口尺寸必须大于 0。'
  }
  if ($EdgeMargin -lt 0) { throw '安全边距不能为负。' }
  $workLeft = [double]$WorkArea.Left
  $workTop = [double]$WorkArea.Top
  $workRight = [double]$WorkArea.Right
  $workBottom = [double]$WorkArea.Bottom
  $minLeft = $workLeft + $EdgeMargin
  $minTop = $workTop + $EdgeMargin
  $maxLeft = $workRight - $EdgeMargin - $WindowWidth
  $maxTop = $workBottom - $EdgeMargin - $WindowHeight
  if ($maxLeft -lt $minLeft) { $maxLeft = $minLeft }
  if ($maxTop -lt $minTop) { $maxTop = $minTop }

  $desiredLeft = $maxLeft
  $desiredTop = $maxTop
  if ($Mode -eq 'Preserve' -and $null -ne $CurrentLeft -and $null -ne $CurrentTop) {
    $candidateLeft = [double]$CurrentLeft
    $candidateTop = [double]$CurrentTop
    if (-not [double]::IsNaN($candidateLeft) -and -not [double]::IsInfinity($candidateLeft)) { $desiredLeft = $candidateLeft }
    if (-not [double]::IsNaN($candidateTop) -and -not [double]::IsInfinity($candidateTop)) { $desiredTop = $candidateTop }
  }
  elseif ($Mode -eq 'PreserveBottom' -and $null -ne $CurrentLeft -and $null -ne $CurrentBottom) {
    $candidateLeft = [double]$CurrentLeft
    $candidateBottom = [double]$CurrentBottom
    if (-not [double]::IsNaN($candidateLeft) -and -not [double]::IsInfinity($candidateLeft)) { $desiredLeft = $candidateLeft }
    if (-not [double]::IsNaN($candidateBottom) -and -not [double]::IsInfinity($candidateBottom)) { $desiredTop = $candidateBottom - $WindowHeight }
  }
  $left = [math]::Max($minLeft, [math]::Min($maxLeft, $desiredLeft))
  $top = [math]::Max($minTop, [math]::Min($maxTop, $desiredTop))
  return [pscustomobject]@{
    Left = $left
    Top = $top
    Width = $WindowWidth
    Height = $WindowHeight
  }
}

function Test-MenuRectWithinWorkArea {
  param(
    [Parameter(Mandatory = $true)][object]$WorkArea,
    [double]$Left,
    [double]$Top,
    [double]$Width,
    [double]$Height,
    [double]$EdgeMargin = $script:MenuLayoutEdgeMargin
  )
  if ($Width -le 0 -or $Height -le 0) { return $false }
  $epsilon = 0.01
  $workLeft = [double]$WorkArea.Left + $EdgeMargin
  $workTop = [double]$WorkArea.Top + $EdgeMargin
  $workRight = [double]$WorkArea.Right - $EdgeMargin
  $workBottom = [double]$WorkArea.Bottom - $EdgeMargin
  if ($Left -lt ($workLeft - $epsilon)) { return $false }
  if ($Top -lt ($workTop - $epsilon)) { return $false }
  if (($Left + $Width) -gt ($workRight + $epsilon)) { return $false }
  if (($Top + $Height) -gt ($workBottom + $epsilon)) { return $false }
  return $true
}

function ConvertTo-SliderSnappedWatts {
  # 功耗滑轨：把鼠标点击位置（相对滑轨的 X 坐标）换算成最近的档位数值。
  # 滑块圆心从 ThumbWidth/2 移动到 TrackWidth-ThumbWidth/2，对应 Minimum~Maximum。
  param(
    [double]$X,
    [double]$TrackWidth,
    [double]$ThumbWidth = 20.0,
    [double]$Minimum = 12.0,
    [double]$Maximum = 24.0,
    [double]$Step = 2.0
  )
  if ([double]::IsNaN($TrackWidth) -or [double]::IsInfinity($TrackWidth) -or $TrackWidth -le $ThumbWidth) { return [double]$Minimum }
  if ($Step -le 0) { return [double]$Minimum }
  $usableWidth = $TrackWidth - $ThumbWidth
  $fraction = ($X - ($ThumbWidth / 2.0)) / $usableWidth
  if ($fraction -lt 0.0) { $fraction = 0.0 } elseif ($fraction -gt 1.0) { $fraction = 1.0 }
  $rawWatts = $Minimum + $fraction * ($Maximum - $Minimum)
  $stepsFromMinimum = [math]::Floor((($rawWatts - $Minimum) / $Step) + 0.5)
  $snappedWatts = $Minimum + $stepsFromMinimum * $Step
  if ($snappedWatts -lt $Minimum) { $snappedWatts = $Minimum }
  if ($snappedWatts -gt $Maximum) { $snappedWatts = $Maximum }
  return [double]$snappedWatts
}