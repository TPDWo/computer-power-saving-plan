# 测试WindowLayout.ps1
# 只读纯逻辑测试：验证 DPI 换算、缩放策略、紧凑布局/滚动判断和四边定位夹紧。
# 不修改正式配置、运行状态或电源方案。

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $projectRoot 'WindowLayout.ps1')

$script:assertCount = 0

function Assert-True {
  param([bool]$Condition, [string]$Message)
  $script:assertCount += 1
  if (-not $Condition) { throw $Message }
}

function Assert-Close {
  param([double]$Actual, [double]$Expected, [string]$Message, [double]$Tolerance = 0.01)
  $script:assertCount += 1
  if ([math]::Abs($Actual - $Expected) -gt $Tolerance) {
    throw ("{0} 实际=[{1}] 期望=[{2}]" -f $Message, $Actual, $Expected)
  }
}

function Assert-Throws {
  param([scriptblock]$Action, [string]$Message)
  $script:assertCount += 1
  $thrown = $false
  try { & $Action } catch { $thrown = $true }
  if (-not $thrown) { throw $Message }
}

# 1. DPI 长度换算
Assert-Close (ConvertTo-DipLength -Pixels 2560 -Dpi 144) 1706.6667 '2560px@150% 换算错误'
Assert-Close (ConvertTo-DipLength -Pixels -1920 -Dpi 120) -1536 '负坐标@125% 换算错误'
Assert-Close (ConvertTo-DipLength -Pixels 100 -Dpi 0) 100 'DPI 为 0 时未回退 96 DPI'
Assert-Throws { ConvertTo-DipLength -Pixels ([double]::NaN) -Dpi 96 } 'NaN 像素长度未拒绝'

# 2. 物理工作区换算为 WPF DIP
$dipPrimary = New-MenuDipWorkArea -Left 0 -Top 0 -Width 2560 -Height 1528 -DpiX 144 -DpiY 144
Assert-Close $dipPrimary.Width 1706.6667 '主屏工作区宽度换算错误'
Assert-Close $dipPrimary.Height 1018.6667 '主屏工作区高度换算错误'
Assert-Close $dipPrimary.Right 1706.6667 '主屏工作区右边换算错误'
$dipNegative = New-MenuDipWorkArea -Left -1920 -Top 0 -Width 1920 -Height 1040 -DpiX 120 -DpiY 120
Assert-Close $dipNegative.Left -1536 '负坐标副屏左边换算错误'
Assert-Close $dipNegative.Right 0 '负坐标副屏右边换算错误'
Assert-Close $dipNegative.Width 1536 '负坐标副屏宽度换算错误'
Assert-Close $dipNegative.Height 832 '负坐标副屏高度换算错误'
Assert-Throws { New-MenuDipWorkArea -Left 0 -Top 0 -Width 0 -Height 100 } '零宽度工作区未拒绝'

$normalHeight = 398.0
$compactHeight = 360.0
function Get-TestMetrics {
  param([object]$Area)
  return (Get-MenuLayoutMetrics -WorkArea $Area -BaseWidth 388.0 -NormalBaseHeight $normalHeight -CompactBaseHeight $compactHeight)
}

# 3. 正常 1080p 保持 85%
$area1080 = New-MenuDipWorkArea -Left 0 -Top 0 -Width 1920 -Height 1040 -DpiX 96 -DpiY 96
$metrics1080 = Get-TestMetrics $area1080
Assert-Close $metrics1080.Scale 0.85 '1080p 未保持 85%'
Assert-True (-not $metrics1080.UseCompact) '1080p 不应启用紧凑布局'
Assert-True (-not $metrics1080.NeedsVerticalScroll) '1080p 不应出现垂直滚动'
Assert-True (-not $metrics1080.NeedsHorizontalScroll) '1080p 不应出现横向滚动'
Assert-Close $metrics1080.ContentWidth 329.8 '1080p 内容宽度错误'
Assert-Close $metrics1080.ContentHeight 338.3 '1080p 内容高度错误'
Assert-Close $metrics1080.MaxWindowWidth 1896 '1080p 最大窗口宽度错误'
Assert-Close $metrics1080.MaxWindowHeight 1016 '1080p 最大窗口高度错误'

# 4. 4K 150% 先换算为 2560 DIP，再保持 85%
$area4k = New-MenuDipWorkArea -Left 0 -Top 0 -Width 3840 -Height 2080 -DpiX 144 -DpiY 144
$metrics4k = Get-TestMetrics $area4k
Assert-Close $area4k.Width 2560 '4K 150% 宽度换算错误'
Assert-Close $metrics4k.Scale 0.85 '4K 150% 未保持 85%'
Assert-True (-not $metrics4k.UseCompact) '4K 150% 不应启用紧凑布局'

# 5. 480x360 在 70%–85% 之间自动缩小，不启用紧凑布局
$areaSmall = New-MenuDipWorkArea -Left 0 -Top 0 -Width 480 -Height 360 -DpiX 96 -DpiY 96
$metricsSmall = Get-TestMetrics $areaSmall
Assert-True ($metricsSmall.Scale -lt 0.85 -and $metricsSmall.Scale -gt 0.70) '480x360 未在 70%–85% 之间缩小'
Assert-True (-not $metricsSmall.UseCompact) '480x360 不应启用紧凑布局'
Assert-True (-not $metricsSmall.NeedsVerticalScroll) '480x360 按缩放后不应出现垂直滚动'

# 6. 320x240 启用紧凑布局，最小 70%，仅垂直滚动
$areaTiny = New-MenuDipWorkArea -Left 0 -Top 0 -Width 320 -Height 240 -DpiX 96 -DpiY 96
$metricsTiny = Get-TestMetrics $areaTiny
Assert-True $metricsTiny.UseCompact '320x240 未启用紧凑布局'
Assert-Close $metricsTiny.Scale 0.70 '320x240 未固定到 70% 最小缩放'
Assert-True $metricsTiny.NeedsVerticalScroll '320x240 未启用垂直滚动'
Assert-True (-not $metricsTiny.NeedsHorizontalScroll) '320x240 不应启用横向滚动'
Assert-Close $metricsTiny.ContentWidth 271.6 '320x240 紧凑内容宽度错误'
Assert-Close $metricsTiny.ContentHeight 252.0 '320x240 紧凑内容高度错误'
Assert-Close $metricsTiny.WindowWidth 271.6 '320x240 窗口宽度未按可用空间计算'
Assert-Close $metricsTiny.WindowHeight 216.0 '320x240 窗口高度未限制在可用高度'
Assert-Close $metricsTiny.MaxWindowWidth 296.0 '320x240 最大窗口宽度错误'
Assert-Close $metricsTiny.MaxWindowHeight 216.0 '320x240 最大窗口高度错误'

# 7. 260x600 极窄工作区启用横向滚动
$areaNarrow = New-MenuDipWorkArea -Left 0 -Top 0 -Width 260 -Height 600 -DpiX 96 -DpiY 96
$metricsNarrow = Get-TestMetrics $areaNarrow
Assert-True $metricsNarrow.UseCompact '极窄工作区未启用紧凑布局'
Assert-Close $metricsNarrow.Scale 0.70 '极窄工作区未固定到 70%'
Assert-True $metricsNarrow.NeedsHorizontalScroll '极窄工作区未启用横向滚动'
Assert-True (-not $metricsNarrow.NeedsVerticalScroll) '极窄工作区不应出现垂直滚动'

# 8. 正常适配刚好等于 70% 边界时不启用紧凑，也不低于 70%
$boundaryDip = New-MenuDipWorkArea -Left 0 -Top 0 -Width 295.6 -Height 500 -DpiX 96 -DpiY 96
$boundaryMetrics = Get-TestMetrics $boundaryDip
Assert-True (-not $boundaryMetrics.UseCompact) '70% 边界被误判为紧凑布局'
Assert-Close $boundaryMetrics.Scale 0.70 '70% 边界缩放错误'
Assert-True (-not $boundaryMetrics.NeedsHorizontalScroll) '70% 边界不应横向滚动'

# 9. 极小到不足边距时仍不崩溃且保持 70% 下限
$extremeDip = New-MenuDipWorkArea -Left 0 -Top 0 -Width 20 -Height 20 -DpiX 96 -DpiY 96
$extremeMetrics = Get-TestMetrics $extremeDip
Assert-Close $extremeMetrics.Scale 0.70 '极小工作区未保持 70% 下限'
Assert-True $extremeMetrics.NeedsHorizontalScroll '极小工作区应启用横向滚动'
Assert-True $extremeMetrics.NeedsVerticalScroll '极小工作区应启用垂直滚动'
Assert-True ($extremeMetrics.MaxWindowWidth -gt 0 -and $extremeMetrics.MaxWindowHeight -gt 0) '极小工作区最大窗口尺寸必须为正'

# 10. 四边定位与右下角安全边距
$pos1080 = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth $metrics1080.WindowWidth -WindowHeight $metrics1080.WindowHeight -EdgeMargin 12 -Mode BottomRight
Assert-Close $pos1080.Left 1578.2 '1080p 左边定位错误'
Assert-Close $pos1080.Top 689.7 '1080p 上边定位错误'
Assert-True (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left $pos1080.Left -Top $pos1080.Top -Width $pos1080.Width -Height $pos1080.Height) '1080p 四边校验失败'
Assert-Close ($pos1080.Left + $pos1080.Width) (1920.0 - 12.0) '1080p 右边未保留 12 边距'
Assert-Close ($pos1080.Top + $pos1080.Height) (1040.0 - 12.0) '1080p 下边未保留 12 边距'

# 11. 负坐标副屏定位
$posNegative = Get-MenuWindowPosition -WorkArea $dipNegative -WindowWidth 329.8 -WindowHeight 338.3 -EdgeMargin 12 -Mode BottomRight
Assert-True (Test-MenuRectWithinWorkArea -WorkArea $dipNegative -Left $posNegative.Left -Top $posNegative.Top -Width $posNegative.Width -Height $posNegative.Height) '负坐标副屏四边校验失败'
Assert-Close ($posNegative.Left + $posNegative.Width) (-12.0) '负坐标副屏右边未保留边距'
Assert-Close $posNegative.Top 481.7 '负坐标副屏上边定位错误'

# 12. 任务栏在左侧导致工作区偏移
$areaOffset = New-MenuDipWorkArea -Left 48 -Top 0 -Width 1872 -Height 1040 -DpiX 96 -DpiY 96
$posOffset = Get-MenuWindowPosition -WorkArea $areaOffset -WindowWidth 329.8 -WindowHeight 338.3 -EdgeMargin 12 -Mode BottomRight
Assert-True (Test-MenuRectWithinWorkArea -WorkArea $areaOffset -Left $posOffset.Left -Top $posOffset.Top -Width $posOffset.Width -Height $posOffset.Height) '偏移工作区四边校验失败'
Assert-Close ($posOffset.Left + $posOffset.Width) (1920.0 - 12.0) '偏移工作区右边定位错误'

# 13. 保留位置模式：内部位置保持，越界四边夹紧
$posPreserveInside = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 329.8 -WindowHeight 338.3 -Mode Preserve -CurrentLeft 100 -CurrentTop 120
Assert-Close $posPreserveInside.Left 100 '保留位置模式不应移动内部窗口左边'
Assert-Close $posPreserveInside.Top 120 '保留位置模式不应移动内部窗口上边'
$posPreserveOutside = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 329.8 -WindowHeight 338.3 -Mode Preserve -CurrentLeft 5000 -CurrentTop -5000
Assert-True (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left $posPreserveOutside.Left -Top $posPreserveOutside.Top -Width $posPreserveOutside.Width -Height $posPreserveOutside.Height) '保留位置越界后未夹回四边'
Assert-Close ($posPreserveOutside.Left + $posPreserveOutside.Width) (1920.0 - 12.0) '保留位置右边夹紧错误'
Assert-Close $posPreserveOutside.Top 12.0 '保留位置上边夹紧错误'
$posPreserveNaN = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 329.8 -WindowHeight 338.3 -Mode Preserve -CurrentLeft ([double]::NaN) -CurrentTop ([double]::NaN)
Assert-Close $posPreserveNaN.Left 1578.2 'NaN 保留位置未回退右下角'
Assert-Close $posPreserveNaN.Top 689.7 'NaN 保留位置未回退右下角高度'

# 14. 保持下边缘模式：自定义栏展开后收起应恢复到原位置
$expandedHeight = 450.0
$posExpanded = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth $pos1080.Width -WindowHeight $expandedHeight -Mode PreserveBottom -CurrentLeft $pos1080.Left -CurrentBottom ($pos1080.Top + $pos1080.Height)
Assert-Close $posExpanded.Left $pos1080.Left '展开自定义栏不应移动窗口左边'
Assert-Close ($posExpanded.Top + $posExpanded.Height) ($pos1080.Top + $pos1080.Height) '展开自定义栏后下边缘应保持不变'
Assert-True ($posExpanded.Top -lt $pos1080.Top) '展开自定义栏后窗口应向上扩展'
$posRestored = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth $pos1080.Width -WindowHeight $pos1080.Height -Mode PreserveBottom -CurrentLeft $posExpanded.Left -CurrentBottom ($posExpanded.Top + $posExpanded.Height)
Assert-Close $posRestored.Left $pos1080.Left '收起自定义栏后左边未恢复'
Assert-Close $posRestored.Top $pos1080.Top '收起自定义栏后上边未恢复到原位置'
Assert-Close ($posRestored.Top + $posRestored.Height) ($pos1080.Top + $pos1080.Height) '收起自定义栏后下边缘未恢复'
$posInterior = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 329.8 -WindowHeight 338.3 -Mode PreserveBottom -CurrentLeft 100 -CurrentBottom 600
Assert-Close $posInterior.Left 100 '内部位置保持下边缘时左边被移动'
Assert-Close $posInterior.Top 261.7 '内部位置保持下边缘时上边错误'
$posInteriorExpanded = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 329.8 -WindowHeight 450 -Mode PreserveBottom -CurrentLeft 100 -CurrentBottom 600
Assert-Close $posInteriorExpanded.Top 150 '内部位置展开时未保持下边缘'
$posInteriorRestored = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 329.8 -WindowHeight 338.3 -Mode PreserveBottom -CurrentLeft 100 -CurrentBottom ($posInteriorExpanded.Top + $posInteriorExpanded.Height)
Assert-Close $posInteriorRestored.Top 261.7 '内部位置收起后未恢复原上边'
$posBottomClamp = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 329.8 -WindowHeight 338.3 -Mode PreserveBottom -CurrentLeft 5000 -CurrentBottom 5000
Assert-True (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left $posBottomClamp.Left -Top $posBottomClamp.Top -Width $posBottomClamp.Width -Height $posBottomClamp.Height) '保持下边缘越界后未夹回四边'
Assert-Close $posBottomClamp.Left 1578.2 '保持下边缘越界左边夹紧错误'
Assert-Close $posBottomClamp.Top 689.7 '保持下边缘越界上边夹紧错误'
$posBottomNaN = Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 329.8 -WindowHeight 338.3 -Mode PreserveBottom -CurrentLeft ([double]::NaN) -CurrentBottom ([double]::NaN)
Assert-Close $posBottomNaN.Left 1578.2 'NaN 保持下边缘未回退右下角'
Assert-Close $posBottomNaN.Top 689.7 'NaN 保持下边缘高度未回退右下角'

# 15. 四边边界校验与非法尺寸
Assert-True (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left 12 -Top 12 -Width (1920 - 24) -Height (1040 - 24)) '精确贴边应通过四边校验'
Assert-True (-not (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left 11.9 -Top 12 -Width 100 -Height 100)) '超出左边应失败'
Assert-True (-not (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left 12 -Top 11.9 -Width 100 -Height 100)) '超出上边应失败'
Assert-True (-not (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left 1908 -Top 12 -Width 1 -Height 100)) '超出右边应失败'
Assert-True (-not (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left 12 -Top 1028 -Width 100 -Height 1)) '超出下边应失败'
Assert-True (-not (Test-MenuRectWithinWorkArea -WorkArea $area1080 -Left 12 -Top 12 -Width 0 -Height 100)) '零宽度应失败'
Assert-Throws { Get-MenuWindowPosition -WorkArea $area1080 -WindowWidth 0 -WindowHeight 100 -Mode BottomRight } '零窗口宽度未拒绝'
Assert-Throws { Get-MenuLayoutMetrics -WorkArea ([pscustomobject]@{ Left = 0; Top = 0; Right = 0; Bottom = 100 }) -BaseWidth 388 -NormalBaseHeight 398 -CompactBaseHeight 360 } '无效工作区未拒绝'

# 16. 功耗滑轨点击换档：点哪里就跳到最近档位（12~24W，每档 2W）
Assert-Close (ConvertTo-SliderSnappedWatts -X 10 -TrackWidth 340) 12 '滑轨最左端应为 12W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 330 -TrackWidth 340) 24 '滑轨最右端应为 24W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 170 -TrackWidth 340) 18 '滑轨正中应为 18W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 0 -TrackWidth 340) 12 '左端外点击应夹到 12W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 400 -TrackWidth 340) 24 '右端外点击应夹到 24W'
Assert-Close (ConvertTo-SliderSnappedWatts -X (10 + 320 * 10 / 12) -TrackWidth 340) 22 '点击 22W 刻度应到 22W'
Assert-Close (ConvertTo-SliderSnappedWatts -X (10 + 320 * 4 / 12) -TrackWidth 340) 16 '点击 16W 刻度应到 16W'
Assert-Close (ConvertTo-SliderSnappedWatts -X (10 + 320 * 5 / 12) -TrackWidth 340) 18 '17W 中点应按四舍五入进到 18W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 143 -TrackWidth 340) 16 '17W 中点略左应保持 16W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 144 -TrackWidth 340) 18 '17W 中点略右应进到 18W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 170 -TrackWidth 20) 12 '滑轨宽度不大于滑块宽度时应回退 12W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 170 -TrackWidth 10) 12 '滑轨宽度过小时应回退 12W'
Assert-Close (ConvertTo-SliderSnappedWatts -X 170 -TrackWidth ([double]::NaN)) 12 '滑轨宽度为 NaN 时应回退 12W'

# 17. 主界面滑轨已接入“点哪档跳哪档”，点击滑块圆点仍交给拖动
$uiSource = [System.IO.File]::ReadAllText((Join-Path $projectRoot 'PowerControlUi.ps1'), [System.Text.Encoding]::UTF8)
Assert-True ($uiSource.Contains('$wattSlider.Add_PreviewMouseLeftButtonDown({')) '主界面滑轨应注册左键按下处理器'
Assert-True ($uiSource.Contains('ConvertTo-SliderSnappedWatts -X $point.X -TrackWidth $sliderWidth')) '滑轨点击处理器应调用档位换算函数'
Assert-True ($uiSource.Contains('$thumbPoint.X -ge 0 -and $thumbPoint.X -le $track.Thumb.ActualWidth')) '按在滑块圆点上时应放行给拖动逻辑'

Write-Output ("窗口布局测试通过：{0} 项断言（DPI换算、缩放70%下限、紧凑布局、横纵滚动、四边定位与保留位置夹紧、滑轨点击换档）。" -f $script:assertCount)