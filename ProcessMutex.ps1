# ProcessMutex.ps1
# 供控制命令、后台 worker 和托盘界面共用。

function Enter-NamedMutex {
  param(
    [string]$Name,
    [int]$TimeoutSeconds = 0
  )
  $mutex = [System.Threading.Mutex]::new($false, $Name)
  $acquired = $false
  $abandoned = $false
  try {
    if ($TimeoutSeconds -le 0) {
      $acquired = $mutex.WaitOne(0)
    }
    else {
      $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))
    }
  }
  catch [System.Threading.AbandonedMutexException] {
    # 上一个持有进程异常退出，当前线程接管该互斥锁。
    $acquired = $true
    $abandoned = $true
  }
  catch {
    try { $mutex.Dispose() } catch { }
    throw
  }
  if (-not $acquired) {
    try { $mutex.Dispose() } catch { }
    return $null
  }
  return [pscustomobject]@{
    Mutex = $mutex
    Name = $Name
    Abandoned = $abandoned
  }
}

function Exit-NamedMutex {
  param([object]$Handle)
  if ($null -eq $Handle) { return }
  try { $Handle.Mutex.ReleaseMutex() } catch { }
  try { $Handle.Mutex.Dispose() } catch { }
}

function Test-NamedMutexHeld {
  param([string]$Name)
  try {
    $probe = Enter-NamedMutex -Name $Name -TimeoutSeconds 0
    if ($null -ne $probe) {
      Exit-NamedMutex $probe
      return $false
    }
    return $true
  }
  catch {
    return $null
  }
}