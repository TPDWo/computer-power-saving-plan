# AtomicFileWrite.ps1
# 供配置、状态、事务、状态文本和请求标记文件共用的原子写入工具。

function Write-AtomicTextFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [AllowEmptyString()][string]$Content = ''
  )
  if ([string]::IsNullOrWhiteSpace($Path)) { throw '原子写入路径不能为空。' }
  if ($null -eq $Content) { $Content = '' }
  # 首次运行或全新便携环境里目标目录可能尚不存在，先补建再写临时文件。
  $parentDirectory = [System.IO.Path]::GetDirectoryName($Path)
  if (-not [string]::IsNullOrWhiteSpace($parentDirectory) -and -not [System.IO.Directory]::Exists($parentDirectory)) {
    [void][System.IO.Directory]::CreateDirectory($parentDirectory)
  }
  $tempPath = $Path + '.tmp.' + [guid]::NewGuid().ToString('N')
  $backupPath = $tempPath + '.bak'
  try {
    $encoding = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($tempPath, $Content, $encoding)
    $lastError = $null
    $maxAttempts = 8
    for ($attempt = 0; $attempt -lt $maxAttempts; $attempt++) {
      try {
        if ([System.IO.File]::Exists($Path)) {
          try { [System.IO.File]::Delete($backupPath) } catch { }
          [System.IO.File]::Replace($tempPath, $Path, $backupPath)
          try { [System.IO.File]::Delete($backupPath) } catch { }
        }
        else {
          [System.IO.File]::Move($tempPath, $Path)
        }
        $lastError = $null
        break
      }
      catch {
        $lastError = $_
        if (-not [System.IO.File]::Exists($tempPath)) {
          if ([System.IO.File]::Exists($Path)) {
            $lastError = $null
            break
          }
          break
        }
        if ($attempt -lt ($maxAttempts - 1)) { Start-Sleep -Milliseconds 40 }
      }
    }
    if ($null -ne $lastError) {
      $reason = $lastError.Exception.Message
      throw "写入文件失败（原子替换未完成）：$Path。原因：$reason"
    }
  }
  finally {
    try { if ([System.IO.File]::Exists($tempPath)) { [System.IO.File]::Delete($tempPath) } } catch { }
    try { if ([System.IO.File]::Exists($backupPath)) { [System.IO.File]::Delete($backupPath) } } catch { }
  }
}

function Write-AtomicJsonFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [object]$Object
  )
  $json = $Object | ConvertTo-Json -Depth 6
  Write-AtomicTextFile -Path $Path -Content $json
}