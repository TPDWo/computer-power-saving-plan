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
    # 写入后强制刷盘再替换，避免断电时目标被替换为空文件或残缺文件。
    $payload = $encoding.GetPreamble() + $encoding.GetBytes($Content)
    $tempStream = New-Object System.IO.FileStream($tempPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
      $tempStream.Write($payload, 0, $payload.Length)
      $tempStream.Flush($true)
    }
    finally {
      $tempStream.Dispose()
    }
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

function Read-SharedTextFile {
  # 与 Write-AtomicTextFile 的 File.Replace 并发配合读取：
  # FileShare.ReadWrite | FileShare.Delete 允许写入方原子替换正在读取的目标文件；
  # ReplaceFile 完成替换的极短瞬间目标文件名可能暂时不可见，因此对共享冲突、
  # 瞬时 FileNotFound 及目标文件短暂缺失都做有限重试。文件确实不存在返回 $null，
  # 重试耗尽仍失败则抛出最后一次异常。
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [int]$MaxAttempts = 8,
    [int]$RetryDelayMilliseconds = 25,
    [int]$MissingRetryAttempts = 5,
    [int]$MissingRetryDelayMilliseconds = 5
  )
  if ([string]::IsNullOrWhiteSpace($Path)) { throw '读取路径不能为空。' }
  if ($MaxAttempts -lt 1) { $MaxAttempts = 1 }
  if ($RetryDelayMilliseconds -lt 1) { $RetryDelayMilliseconds = 1 }
  if ($MissingRetryAttempts -lt 1) { $MissingRetryAttempts = 1 }
  if ($MissingRetryDelayMilliseconds -lt 1) { $MissingRetryDelayMilliseconds = 1 }
  $lastError = $null
  $missingFailures = 0
  $shareMode = [System.IO.FileShare]([int][System.IO.FileShare]::ReadWrite -bor [int][System.IO.FileShare]::Delete)
  # 不做“先 Exists 再 Open”的两步检查：两次调用之间恰好发生原子替换时，第二步仍会落空。
  # 直接 Open，把瞬时缺失和共享冲突统一交给有限重试处理。
  for ($attempt = 0; $attempt -lt $MaxAttempts; $attempt++) {
    $stream = $null
    $reader = $null
    try {
      $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $shareMode)
      $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8, $true)
      return $reader.ReadToEnd()
    }
    catch {
      $lastError = $_
      # PowerShell 对 [System.IO.File]::Open 的静态调用异常会包装为 MethodInvocationException，
      # 需沿 InnerException 链判断是否为“文件/目录不存在”，不能只看最外层异常类型。
      $isMissing = $false
      $inner = $_.Exception
      while ($null -ne $inner) {
        if (($inner -is [System.IO.FileNotFoundException]) -or ($inner -is [System.IO.DirectoryNotFoundException])) { $isMissing = $true; break }
        $inner = $inner.InnerException
      }
      if ($isMissing) {
        $missingFailures++
        if ($missingFailures -ge $MissingRetryAttempts) { break }
        Start-Sleep -Milliseconds $MissingRetryDelayMilliseconds
      }
      elseif ($attempt -lt ($MaxAttempts - 1)) {
        Start-Sleep -Milliseconds $RetryDelayMilliseconds
      }
    }
    finally {
      if ($null -ne $reader) { try { $reader.Dispose() } catch { } }
      if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
    }
  }
  $lastWasMissing = $false
  if ($null -ne $lastError) {
    $inner = $lastError.Exception
    while ($null -ne $inner) {
      if (($inner -is [System.IO.FileNotFoundException]) -or ($inner -is [System.IO.DirectoryNotFoundException])) { $lastWasMissing = $true; break }
      $inner = $inner.InnerException
    }
  }
  if ($lastWasMissing -and -not [System.IO.File]::Exists($Path)) { return $null }
  if ($null -ne $lastError) { throw $lastError }
  return $null
}