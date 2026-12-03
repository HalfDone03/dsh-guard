<#
.SYNOPSIS
  DSH 防崩 / 崩溃恢复一体化脚本。

.DESCRIPTION
  平时：带完整性校验的快照 + 10 分钟看门狗（发现批量清零立刻回滚）。
        会话文件损坏只隔离单个文件，不整树回滚、不杀应用（2026-12-02 01:10 事故教训）。
  崩了：-Mode Auto 一条命令整棵恢复 .dsh（会话、工作区、profile、插件），再起服务并验证。

.EXAMPLE
  # 平时：装看门狗 + 快照任务（一次性）
  powershell -ExecutionPolicy Bypass -File dsh-guard.ps1 -Mode Install

.EXAMPLE
  # 崩了：直接跑这个，自动判断 + 恢复 + 启动
  powershell -ExecutionPolicy Bypass -File dsh-guard.ps1

.EXAMPLE
  # 只想体检
  powershell -ExecutionPolicy Bypass -File dsh-guard.ps1 -Mode Verify
#>

[CmdletBinding()]
param(
  [ValidateSet('Auto', 'Restore', 'Snapshot', 'Verify', 'Watch', 'Prune', 'Install')]
  [string]$Mode = 'Auto',

  # 快照根目录（默认在用户 .dsh 下，可覆盖）
  [string]$BackupRoot = '',

  # DSH 数据目录（默认 $env:USERPROFILE\.dsh）
  [string]$DshRoot = '',

  # 应用可执行文件
  [string]$AppPath = '',

  # 恢复时指定快照目录（空 = 自动挑最新的健康快照）
  [string]$FromSnapshot = '',

  # 恢复后不重启应用
  [switch]$NoRestart,

  # 计划任务/看门狗用：不询问、不等确认
  [switch]$Auto,

  # 恢复后不跑 pnpm install（插件已就位时可跳过）
  [switch]$SkipInstall,

  # 打破坏备份目录
  [switch]$KeepBroken,

  # 只报告不落盘
  [switch]$DryRun,

  # Prune：保留最新自动快照数
  [int]$KeepAuto = 40,

  # Prune：保留最新手动快照数
  [int]$KeepManual = 20,

  # Prune：额外删除超过 N 天的快照（0 = 不按天淘汰）
  [int]$OlderThanDays = 0,

  # 不动真实进程：跳过 Stop-Dsh / Start-DshAndVerify。
  # 给隔离演练和测试用 —— 否则在临时 DshRoot 上验证回滚，仍会把正在运行的
  # 真实 DSH 全部杀掉，演练就变成拿生产环境冒险了。
  [switch]$NoProcessControl,

  # 会话全文备份根目录（只在设置时才打印）
  [string]$TranscriptRoot = ''
)

$ErrorActionPreference = 'Stop'
# 关键：被 Node/插件通过管道调用时，PowerShell 默认按系统 ANSI(GBK) 输出，
# Node 按 UTF-8 解码会乱码 —— 插件的"故障感知"靠 stdout 里的中文关键词识别异常，
# 乱码就直接失效。强制控制台输出 UTF-8，保证插件和日志看到一致文本。
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$script:Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
if (-not $BackupRoot) { $BackupRoot = Join-Path $env:USERPROFILE '.dsh\guard-backup' }
$script:LogFile = Join-Path $BackupRoot 'guard.log'
$script:PendingFile = Join-Path $BackupRoot 'pending-restore.json'
if (-not $DshRoot) { $DshRoot = Join-Path $env:USERPROFILE '.dsh' }
$DshHome = $DshRoot
$ProfDir = Join-Path $DshHome 'profiles\desktop'

# 回收上次回滚中断留下的备份暂存目录。
#
# 回滚时会把 guard-backup 先从 .dsh 移出（避免被 Move-Item 连带搬走），完成后放回。
# 若进程在两步之间被杀，暂存目录会留在 .dsh 的父目录里，大小等于整个备份（可达数 GB）。
#   · backupRoot 不存在 → 把最新的一份搬回来（数据救命优先）
#   · backupRoot 已存在 → 只提示，绝不自动删除（那是用户的快照数据）
try {
  $stashParent = Split-Path $DshHome -Parent
  $stashes = @(Get-ChildItem -LiteralPath $stashParent -Directory -Filter '.guard-backup.stash-*' -ErrorAction SilentlyContinue |
               Sort-Object LastWriteTime -Descending)
  if ($stashes.Count -gt 0) {
    if (-not (Test-Path -LiteralPath $BackupRoot)) {
      Move-Item -LiteralPath $stashes[0].FullName -Destination $BackupRoot -Force
      Write-Host ('{0} [WARN] 已回收上次中断回滚遗留的备份 -> {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $BackupRoot)
    } else {
      Write-Host ('{0} [WARN] 发现遗留备份暂存目录（可能来自中断的回滚），确认无用后可手动删除：{1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (($stashes | ForEach-Object { $_.FullName }) -join ', '))
    }
  }
} catch { }

# ---------------------------------------------------------------- 基础设施

function Write-Log {
  param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERR', 'OK')][string]$Level = 'INFO')
  # 路径/异常信息可能含换行或控制字符（甚至伪造出 "[OK]" 这样的假行），
  # 插件的故障识别靠逐行匹配关键词，被注入就会误判。统一压成单行。
  $safe = ([string]$Message) -replace '[\r\n\t]+', ' ' -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''
  $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $safe
  $color = switch ($Level) {
    'ERR' { 'Red' } 'WARN' { 'Yellow' } 'OK' { 'Green' } default { 'Gray' }
  }
  Write-Host $line -ForegroundColor $color
  try {
    if (-not (Test-Path -LiteralPath $BackupRoot)) {
      # 不再静默重建：backupRoot 在运行中途消失意味着之前的快照可能已全部丢失，
      # 必须让插件（以及看日志的人）看见这件事，而不是"若无其事"地建个空目录继续。
      if (-not $script:BackupRootMissingLogged) {
        $script:BackupRootMissingLogged = $true
        Write-Host ('{0} [ERR] GUARD_BACKUP_ROOT_MISSING 快照根目录不存在，已重建（此前的快照可能已丢失）：{1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $BackupRoot)
      }
      New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null
    }
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
  } catch { }
}
$script:BackupRootMissingLogged = $false

function Write-Head {
  param([string]$Text)
  Write-Host ''
  Write-Host ('=' * 68) -ForegroundColor DarkCyan
  Write-Host ('  ' + $Text) -ForegroundColor Cyan
  Write-Host ('=' * 68) -ForegroundColor DarkCyan
}

function Get-NodeExe {
  # 1) PATH 里能查到的 node（最可靠）
  $cmd = Get-Command node -ErrorAction SilentlyContinue
  if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) { return $cmd.Source }

  # 2) 常见安装根（不写死任何用户目录）
  $roots = @(
    (Join-Path $env:ProgramFiles 'nodejs'),
    (Join-Path $env:LOCALAPPDATA 'Programs\nodejs'),
    (Join-Path $env:USERPROFILE 'nodejs')
  )
  foreach ($r in $roots) {
    if (-not (Test-Path -LiteralPath $r)) { continue }
    $c = Join-Path $r 'node.exe'
    if (Test-Path -LiteralPath $c) { return $c }
  }
  return $null
}

function Test-ZstdMagic {
  param([string]$Path, [int]$Retries = 2, [int]$DelayMs = 400)
  # 用 FileShare.ReadWrite 打开：DSH 正在追加写时也能读，
  # 避免把"正在写 / 被杀软临时占用"误判成"文件已损坏"（2026-12-02 01:10 事故根因之一）。
  for ($attempt = 0; $attempt -le $Retries; $attempt++) {
    try {
      $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
      try {
        $buf = New-Object byte[] 4
        $n = $fs.Read($buf, 0, 4)
        if ($n -lt 4) { return $false }
        return ($buf[0] -eq 0x28 -and $buf[1] -eq 0xB5 -and $buf[2] -eq 0x2F -and $buf[3] -eq 0xFD)
      } finally { $fs.Dispose() }
    } catch {
      if ($attempt -lt $Retries) { Start-Sleep -Milliseconds $DelayMs; continue }
      return $false
    }
  }
  return $false
}

function Get-AppExe {
  param([string]$Hint = '')

  # 1) 正在跑的进程的镜像路径（最可靠）
  $proc = Get-DshProcesses | Where-Object { $_.Path } | Select-Object -First 1
  if ($proc -and $proc.Path -and (Test-Path -LiteralPath $proc.Path)) { return $proc.Path }

  # 2) 显式指定
  if ($Hint -and (Test-Path -LiteralPath $Hint)) { return $Hint }

  # 3) 在常见安装根下按 exe 名探测（productName 与文件名不一定一致）
  $names = @('DeepSeek Harness.exe', 'DeepSeekRuntime.exe')
  $roots = @(
    (Join-Path $env:LOCALAPPDATA 'Programs'),
    $env:ProgramFiles,
    (Join-Path $env:USERPROFILE 'AppData\Local\Programs')
  )
  foreach ($r in $roots) {
    if (-not (Test-Path -LiteralPath $r)) { continue }
    foreach ($n in $names) {
      $c = Join-Path $r $n
      if (Test-Path -LiteralPath $c) { return $c }
    }
    $hit = Get-ChildItem -LiteralPath $r -Filter '*.exe' -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -match 'DeepSeek' -and $_.Name -notmatch 'Uninstall' } |
           Select-Object -First 1
    if ($hit) { return $hit.FullName }
  }

  # 4) 卸载登记表兜底
  foreach ($key in @(
      'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
      'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
      'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
    $e = Get-ItemProperty $key -ErrorAction SilentlyContinue |
         Where-Object { $_.DisplayName -match 'DeepSeek' -and $_.InstallLocation } |
         Select-Object -First 1
    if ($e) {
      $c = Join-Path $e.InstallLocation 'DeepSeek Harness.exe'
      if (Test-Path -LiteralPath $c) { return $c }
      $hit = Get-ChildItem -LiteralPath $e.InstallLocation -Filter '*.exe' -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match 'DeepSeek' -and $_.Name -notmatch 'Uninstall' } |
             Select-Object -First 1
      if ($hit) { return $hit.FullName }
    }
  }
  return $null
}

function Get-DshProcesses {
  # 实测运行时进程名是 "DeepSeek Harness"（Electron 多进程，一次七八个：主进程 +
  # 渲染 + GPU + utility）。DeepSeekRuntime 是旧/备用命名，一并兼容。
  # 若将来主进程改名而这里没跟上，Stop-Dsh 会误判"应用未运行"，
  # 于是回滚会在应用仍在运行时 Move .dsh —— 所以宁可多列几个候选。
  Get-Process -Name 'DeepSeek Harness','DeepSeekRuntime','DeepSeek-Harness' -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- 健康检查

function Test-DshHealth {
  <#
    返回对象：
      Ok            整体是否健康
      Critical[]    致命问题
      Warnings[]    次要问题
      ZeroCount     .dsh 下 0 字节文件数（不含 node_modules）
      SessionCount  会话文件数
      BadSessions[] 损坏/截断的会话
      MissingDeps[] profile 声明但 node_modules 缺失的包
  #>
  param([string]$DshRoot = $DshHome)

  $critical = New-Object System.Collections.ArrayList
  $warnings = New-Object System.Collections.ArrayList
  $badSessions = New-Object System.Collections.ArrayList
  $badSessionPaths = New-Object System.Collections.ArrayList
  $missingDeps = New-Object System.Collections.ArrayList
  $zeroCount = 0
  $sessionCount = 0

  if (-not (Test-Path $DshRoot)) {
    [void]$critical.Add(".dsh 目录不存在：$DshRoot")
    return [pscustomobject]@{
      Ok = $false; Critical = $critical; Warnings = $warnings; ZeroCount = 0
      SessionCount = 0; BadSessions = $badSessions; MissingDeps = $missingDeps
      BadSessionPaths = $badSessionPaths; SessionCritical = $false
    }
  }

  # 1) profile 清单（启动期硬依赖，0 字节即 100% 崩）
  $pkgPath = Join-Path $DshRoot 'profiles\desktop\package.json'
  if (-not (Test-Path $pkgPath)) {
    [void]$critical.Add("缺少 profile 清单：$pkgPath")
  } else {
    $len = (Get-Item $pkgPath).Length
    if ($len -eq 0) {
      [void]$critical.Add("profile 清单为 0 字节（会直接抛 Unexpected end of JSON input）：$pkgPath")
    } else {
      try { $null = [System.IO.File]::ReadAllText($pkgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json }
      catch { [void]$critical.Add("profile 清单 JSON 无法解析：$pkgPath") }
    }
  }

  # 2) 工作区清单
  $wsPath = Join-Path $DshRoot 'storages\workspace.json'
  if (-not (Test-Path $wsPath)) {
    [void]$critical.Add("缺少工作区清单：$wsPath（UI 会变成空工作区）")
  } else {
    if ((Get-Item $wsPath).Length -eq 0) {
      [void]$critical.Add("工作区清单为 0 字节：$wsPath")
    } else {
      try { $null = [System.IO.File]::ReadAllText($wsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json }
      catch { [void]$critical.Add("工作区清单 JSON 无法解析：$wsPath") }
    }
  }

  # 3) patch 层
  $patchPath = Join-Path $DshRoot 'profiles\desktop\cordis.patch.yml'
  if (-not (Test-Path $patchPath)) { [void]$warnings.Add("缺少 cordis.patch.yml（插件配置会退回默认）") }
  elseif ((Get-Item $patchPath).Length -eq 0) { [void]$critical.Add("cordis.patch.yml 为 0 字节（配置全丢）") }

  # 4) 0 字节比例（排除 node_modules：那里有合法的空文件）
  #
  # 同时排除快照根目录：默认它就是 ~/.dsh/guard-backup，里面是 .dsh 的完整副本。
  # 不排除有两个坏处：每轮健康检查白白 stat 上千个备份文件（本机备份 3 GB 时
  # Verify 已从 10 秒涨到 25 秒）；而且备份里的健康文件会稀释 0 字节占比，
  # 真出事时反而更难触发阈值。
  $files = Get-ChildItem -Force -Recurse -File $DshRoot -ErrorAction SilentlyContinue |
           Where-Object { $_.FullName -notmatch '\\node_modules\\' }
  if ($BackupRoot) {
    # 用全小写后单参数 StartsWith：双参数重载（string, StringComparison）
    # 在 PowerShell 里绑定不稳，之前踩过 "Cannot find an overload"。
    $bakPrefix = ([System.IO.Path]::GetFullPath($BackupRoot).TrimEnd('\', '/') + '\').ToLowerInvariant()
    $files = $files | Where-Object { -not $_.FullName.ToLowerInvariant().StartsWith($bakPrefix) }
  }
  $total = @($files).Count
  $zero = @($files | Where-Object { $_.Length -eq 0 })
  $zeroCount = $zero.Count
  if ($total -gt 0 -and ($zeroCount / $total) -gt 0.2) {
    [void]$critical.Add(("0 字节文件占比 {0:P0}（{1}/{2}）——典型的批量清零特征" -f ($zeroCount / $total), $zeroCount, $total))
  } elseif ($zeroCount -gt 50) {
    [void]$warnings.Add("存在 $zeroCount 个 0 字节文件（多为合法的空占位文件，可忽略）")
  }

  # 5) 会话文件（追加写日志：正在写入 / 瞬时占用不算损坏）
  $sess = @(Get-ChildItem (Join-Path $DshRoot 'sessions') -Recurse -File -Filter 'session.v4.jsonl.zstd' -ErrorAction SilentlyContinue)
  $sessionCount = $sess.Count
  foreach ($s in $sess) {
    if ($s.Length -lt 16) {
      # 0 字节或极短：可能是"刚创建还没写"的会话，2 分钟内还在动就不判死
      if (((Get-Date) - $s.LastWriteTime).TotalSeconds -lt 120) { continue }
      [void]$badSessionPaths.Add($s.FullName)
      [void]$badSessions.Add(("过短 {0}B: {1}" -f $s.Length, $s.FullName))
      continue
    }
    if (-not (Test-ZstdMagic -Path $s.FullName)) {
      [void]$badSessionPaths.Add($s.FullName)
      [void]$badSessions.Add("非 zstd/已截断: $($s.FullName)")
    }
  }
  if ($badSessions.Count -gt 0) {
    foreach ($b in $badSessions) { [void]$warnings.Add("会话异常：$b") }
    if ($badSessions.Count -ge 2) {
      [void]$critical.Add("$($badSessions.Count) 个会话文件损坏或截断")
    } else {
      [void]$warnings.Add('仅 1 个会话文件读取异常（多为正在写入 / 临时占用），按可恢复处理，不触发整树回滚')
    }
  }

  # 6) 插件层：清单声明 vs node_modules 实际
  if (Test-Path $pkgPath) {
    try {
      $pkg = [System.IO.File]::ReadAllText($pkgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
      if ($pkg.dependencies) {
        foreach ($name in $pkg.dependencies.PSObject.Properties.Name) {
          $dir = Join-Path $DshRoot ("profiles\desktop\node_modules\$name")
          if (-not (Test-Path (Join-Path $dir 'package.json'))) { [void]$missingDeps.Add($name) }
        }
      }
      if ($pkg.dsh.profile.bundles) {
        foreach ($b in $pkg.dsh.profile.bundles) {
          if ($b -like '@deepseek-ai/*') { continue }
          $dir = Join-Path $DshRoot ("profiles\desktop\node_modules\$b")
          if (-not (Test-Path (Join-Path $dir 'package.json')) -and ($missingDeps -notcontains $b)) { [void]$missingDeps.Add($b) }
        }
      }
    } catch { }
  }
  if ($missingDeps.Count -gt 0) {
    [void]$critical.Add("$($missingDeps.Count) 个插件包缺失：$($missingDeps -join ', ')")
  }

  return [pscustomobject]@{
    Ok           = (@($critical).Count -eq 0)
    Critical     = $critical
    Warnings     = $warnings
    ZeroCount    = $zeroCount
    SessionCount = $sessionCount
    BadSessions  = $badSessions
    MissingDeps  = $missingDeps
    BadSessionPaths = $badSessionPaths
    SessionCritical = ($badSessions.Count -ge 2)
  }
}

function Show-Health {
  param($Health)
  Write-Host ("  会话文件      : {0}" -f $Health.SessionCount)
  Write-Host ("  0 字节文件    : {0}" -f $Health.ZeroCount)
  Write-Host ("  损坏会话      : {0}" -f @($Health.BadSessions).Count)
  Write-Host ("  缺失插件      : {0}" -f @($Health.MissingDeps).Count)
  if (@($Health.Critical).Count -gt 0) {
    Write-Host '  致命问题：' -ForegroundColor Red
    foreach ($c in $Health.Critical) { Write-Host ("    ✗ " + $c) -ForegroundColor Red }
  }
  if (@($Health.Warnings).Count -gt 0) {
    Write-Host '  提示：' -ForegroundColor Yellow
    foreach ($w in $Health.Warnings) { Write-Host ("    ! " + $w) -ForegroundColor Yellow }
  }
  if ($Health.Ok) { Write-Host '  ✓ 整体健康' -ForegroundColor Green }
}

# ---------------------------------------------------------------- 快照

function Test-Snapshot {
  param([string]$Dir)
  $result = [pscustomobject]@{ Dir = $Dir; Ok = $false; Reason = ''; Zero = 0; BadJson = 0; BadSession = 0; Sessions = 0 }
  if (-not (Test-Path $Dir)) { $result.Reason = '目录不存在'; return $result }

  $files = @(Get-ChildItem -Recurse -File $Dir -ErrorAction SilentlyContinue)
  if ($files.Count -eq 0) { $result.Reason = '空目录'; return $result }

  # 复制失败或会话数不符时 New-DshSnapshot 会写 INCOMPLETE.txt。
  # 这种快照看着自洽（JSON 能解析、zstd 魔数正常），但缺数据，绝不能用来回滚。
  if (Test-Path (Join-Path $Dir 'INCOMPLETE.txt')) { $result.Reason = '不完整（见 INCOMPLETE.txt）'; return $result }

  $zero = @($files | Where-Object { $_.Length -eq 0 })
  $result.Zero = $zero.Count
  if (($zero.Count / $files.Count) -gt 0.2) { $result.Reason = "0 字节占比过高（$($zero.Count)/$($files.Count)）"; return $result }

  $badJson = 0
  foreach ($f in $files | Where-Object { $_.Extension -eq '.json' }) {
    try { $null = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json }
    catch { $badJson++ }
  }
  $result.BadJson = $badJson
  if ($badJson -gt 0) { $result.Reason = "$badJson 个 JSON 损坏"; return $result }

  $sess = @($files | Where-Object { $_.Name -eq 'session.v4.jsonl.zstd' })
  $result.Sessions = $sess.Count
  $badSess = 0
  foreach ($s in $sess) { if ($s.Length -lt 16 -or -not (Test-ZstdMagic -Path $s.FullName)) { $badSess++ } }
  $result.BadSession = $badSess
  if ($badSess -gt 0) { $result.Reason = "$badSess 个会话损坏"; return $result }

  # 关键文件必须在
  if (-not (Test-Path (Join-Path $Dir 'workspace.json'))) { $result.Reason = '缺 workspace.json'; return $result }
  if (-not (Test-Path (Join-Path $Dir 'profile\package.json'))) { $result.Reason = '缺 profile\package.json'; return $result }
  if ($sess.Count -eq 0) { $result.Reason = '不含任何会话'; return $result }

  $result.Ok = $true
  $result.Reason = '健康'
  return $result
}

# 统一的 robocopy 封装：必须检查退出码。
#
# robocopy 的退出码不是「0 才算成功」：0=无变化 1=已复制 2=有额外项 3=1+2
# 4-7=有不匹配，>=8 才是真失败（有文件没复制过去）。
# 旧代码一律 robocopy ... | Out-Null，从不检查 $LASTEXITCODE，
# 于是中途失败时快照会缺文件却仍被判「健康」，甚至被选来回滚（2026-12-03 审查发现）。
function Invoke-Robocopy {
  param([string]$Source, [string]$Destination)
  robocopy $Source $Destination /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
  return $LASTEXITCODE
}

function New-DshSnapshot {
  param([string]$Root = $BackupRoot, [switch]$Manual)

  $dest = Join-Path $Root ('{0}{1}' -f ($(if ($Manual) { 'manual-' } else { '' })), $script:Stamp)
  Write-Log "建立快照 -> $dest"
  if ($DryRun) { Write-Log '  (DryRun，未落盘)' 'WARN'; return $dest }

  New-Item -ItemType Directory -Force -Path $dest | Out-Null

  $wsPath = Join-Path $DshHome 'storages\workspace.json'
  if (Test-Path $wsPath) { Copy-Item $wsPath (Join-Path $dest 'workspace.json') -Force }

  $copyErrors = New-Object System.Collections.ArrayList

  $sessSrc = Join-Path $DshHome 'sessions'
  if (Test-Path $sessSrc) {
    $rc = Invoke-Robocopy -Source $sessSrc -Destination (Join-Path $dest 'sessions')
    if ($rc -ge 8) { [void]$copyErrors.Add("robocopy sessions 失败（exit $rc）") }
    # 数量核对：robocopy 中途失败会缺文件，但 Test-Snapshot 只看快照自身，发现不了。
    # 这里直接和源对比，缺一个会话都算快照不完整。
    $srcCount = @(Get-ChildItem $sessSrc -Recurse -File -Filter 'session.v4.jsonl.zstd' -ErrorAction SilentlyContinue).Count
    $dstCount = @(Get-ChildItem (Join-Path $dest 'sessions') -Recurse -File -Filter 'session.v4.jsonl.zstd' -ErrorAction SilentlyContinue).Count
    if ($srcCount -ne $dstCount) { [void]$copyErrors.Add("会话数不符：源 $srcCount / 快照 $dstCount") }
  }
  $cacheSrc = Join-Path $DshHome 'storages\session_projcache'
  if (Test-Path $cacheSrc) {
    $rc = Invoke-Robocopy -Source $cacheSrc -Destination (Join-Path $dest 'session_projcache')
    if ($rc -ge 8) { [void]$copyErrors.Add("robocopy session_projcache 失败（exit $rc）") }
  }

  New-Item -ItemType Directory -Force -Path (Join-Path $dest 'profile') | Out-Null
  foreach ($f in 'cordis.yml', 'cordis.patch.yml', 'package.json', 'pnpm-workspace.yaml', 'pnpm-lock.yaml') {
    $src = Join-Path $ProfDir $f
    if (Test-Path $src) { Copy-Item $src (Join-Path $dest "profile\$f") -Force }
  }

  # 闸门：剔 0 字节
  $zero = @(Get-ChildItem -Recurse -File $dest -ErrorAction SilentlyContinue | Where-Object { $_.Length -eq 0 })
  if ($zero.Count -gt 0) {
    $zero | Select-Object -ExpandProperty FullName | Set-Content -LiteralPath (Join-Path $dest 'ZERO-BYTES.txt') -Encoding UTF8
    $zero | Remove-Item -Force -ErrorAction SilentlyContinue
  }

  # 闸门：校验
  $bad = New-Object System.Collections.ArrayList
  foreach ($f in Get-ChildItem -Recurse -File $dest -Filter *.json -ErrorAction SilentlyContinue) {
    try { $null = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json }
    catch { [void]$bad.Add("JSON: $($f.FullName)") }
  }
  foreach ($f in Get-ChildItem -Recurse -File $dest -Filter 'session.v4.jsonl.zstd' -ErrorAction SilentlyContinue) {
    if ($f.Length -lt 16 -or -not (Test-ZstdMagic -Path $f.FullName)) { [void]$bad.Add("会话: $($f.FullName)") }
  }
  # 不完整标记：Test-Snapshot 见到它直接判不可用，
  # 保证「复制失败 / 会话数不符」的快照永远不会被当成健康快照选来回滚。
  if ($copyErrors.Count -gt 0) {
    $copyErrors | Set-Content -LiteralPath (Join-Path $dest 'INCOMPLETE.txt') -Encoding UTF8
    foreach ($e in $copyErrors) { Write-Log ("  快照不完整：" + $e) 'ERR'; [void]$bad.Add($e) }
  }
  if ($bad.Count -gt 0) { $bad | Set-Content -LiteralPath (Join-Path $dest 'CORRUPT.txt') -Encoding UTF8 }

  @(
    "time      : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    "dshHome   : $DshHome"
    "processes : $((Get-DshProcesses | Measure-Object).Count)"
    "sessions  : $((Get-ChildItem (Join-Path $DshHome 'sessions') -Recurse -File -Filter 'session.v4.jsonl.zstd' -ErrorAction SilentlyContinue | Measure-Object).Count)"
    "zeroBytes : $($zero.Count)"
    "corrupt   : $($bad.Count)"
  ) | Set-Content -LiteralPath (Join-Path $dest 'env.txt') -Encoding UTF8

  $check = Test-Snapshot -Dir $dest
  $sizeMb = [math]::Round(((Get-ChildItem -Recurse -File $dest -ErrorAction SilentlyContinue | Measure-Object -Sum Length).Sum) / 1MB, 1)
  Write-Log ("  完成：{0:N1} MB，剔除 0 字节 {1}，损坏 {2}，判定：{3}" -f $sizeMb, $zero.Count, $bad.Count, $check.Reason) ($(if ($check.Ok) { 'OK' } else { 'WARN' }))

  # 注意：这里**不再**做任何轮转/删除。
  #
  # 旧实现在这里硬编码"自动快照留 40 份"直接 Remove-Item，完全绕过 Prune 的三道安全闸门
  # （pending-restore 检查 / 至少留 1 份健康快照 / 10 分钟内可能正在写的快照），
  # 而且让 keepAutoSnapshots 配置形同虚设（用户调成 100 也照样在 41 份时被删）。
  # 删除只允许发生在 Prune-Snapshots 里，那里才有完整闸门。
  return $dest
}

function Get-HealthySnapshots {
  param([string]$Root = $BackupRoot, [int]$MaxScan = 60)
  if (-not (Test-Path $Root)) { return @() }

  # 必须按时间倒序：按目录名字典序时 manual-* 会排到 2026* 前面，
  # 被误当"最新"回滚（2026-12-02 01:10 事故中差点回滚到 11-13 的 manual 快照）。
  #
  # 只扫最近 $MaxScan 份：Test-Snapshot 会对每份做全量 JSON 解析 + zstd 魔数检查，
  # 快照积到几十份时 Verify 曾跑到 90-96 秒，逼近 3 分钟 idle 超时边缘（可能被插件误杀）。
  # 判断"有没有健康快照"和"挑最新一份"都只需要前若干份，没必要全扫。
  $dirs = @(Get-ChildItem -Directory $Root -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First ([math]::Max(1, $MaxScan)))

  # 校验结果缓存：Test-Snapshot 要对每份快照做全量检查，快照一多 Verify 就慢
  # （本机 11 份时 25 秒）。快照写完后基本不再变，用「目录 mtime」当失效键即可。
  # 缓存文件放在 Root 下（是文件不是目录，不会被当成快照）。
  $cachePath = Join-Path $Root '.snapshot-cache.json'
  $cache = @{}
  try {
    $rawCache = Get-Content -LiteralPath $cachePath -Raw -ErrorAction Stop
    if ($rawCache) {
      $parsed = $rawCache | ConvertFrom-Json
      foreach ($prop in $parsed.PSObject.Properties) {
        $cache[$prop.Name] = @{ mtime = [string]$prop.Value.mtime; ok = [bool]$prop.Value.ok; sessions = [int]$prop.Value.sessions }
      }
    }
  } catch { $cache = @{} }

  $out = @()
  $fresh = @{}
  foreach ($d in $dirs) {
    $key = $d.Name
    $mt = $d.LastWriteTimeUtc.ToString('o')
    $entry = $null
    if ($cache.ContainsKey($key) -and $cache[$key].mtime -eq $mt) { $entry = $cache[$key] }
    if ($null -eq $entry) {
      $t = Test-Snapshot -Dir $d.FullName
      $entry = @{ mtime = $mt; ok = [bool]$t.Ok; sessions = [int]$t.Sessions }
    }
    $fresh[$key] = $entry
    if ($entry.ok) { $out += [pscustomobject]@{ Dir = $d.FullName; Name = $d.Name; Sessions = $entry.sessions; Time = $d.LastWriteTime } }
  }

  # 只写回本次扫到的条目，缓存不会无限增长
  $toWrite = @{}
  foreach ($k in $fresh.Keys) { $toWrite[$k] = [pscustomobject]$fresh[$k] }
  try { $toWrite | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $cachePath -Encoding UTF8 } catch { }

  return $out
}

# ---------------------------------------------------------------- 会话重挂（node）

function Invoke-SessionRelink {
  param([string]$DshRoot = $DshHome, [switch]$Write)

  $node = Get-NodeExe
  if (-not $node) { Write-Log '未找到 node，跳过会话重挂（workspace.json 保持原样）' 'WARN'; return $false }

  # 每次用唯一文件名：固定路径 dsh-guard-relink.js 放在 %TEMP% 里可能被同机其它进程
  # 预置成符号链接（Set-Content 就会写穿到任意文件），两个 guard 实例并发时也会互相覆盖。
  $jsPath = Join-Path $env:TEMP ('dsh-guard-relink-{0}-{1}.js' -f $PID, (Get-Random -Minimum 100000 -Maximum 999999))
  $js = @'
const fs = require('node:fs');
const path = require('node:path');

const home = process.argv[2];
const write = process.argv.includes('--write');
const sessRoot = path.join(home, 'sessions');
const wsFile = path.join(home, 'storages', 'workspace.json');

function encodeSegment(raw) {
  if (raw === '.') return '~002E';
  if (raw === '..') return '~002E~002E';
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch !== '~' && /^[A-Za-z0-9._-]$/.test(ch)) out += ch;
    else out += '~' + code.toString(16).toUpperCase().padStart(4, '0');
  }
  return out;
}

function projectKey(cwd) {
  let readable = '';
  let sepRun = false;
  for (let i = 0; i < cwd.length; i++) {
    const code = cwd.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch === '/' || ch === '\\' || ch === ':') {
      if (!sepRun) readable += '-';
      sepRun = true;
    } else if (ch !== '~' && /^[A-Za-z0-9._-]$/.test(ch)) {
      readable += ch;
      sepRun = false;
    } else {
      readable += '~' + code.toString(16).toUpperCase().padStart(4, '0');
      sepRun = false;
    }
  }
  return '--' + ((readable.replace(/^-+/, '') || 'root').slice(0, 251)) + '--';
}

function readHeader(file) {
  const zlib = require('node:zlib');
  // 只读文件头部窗口：会话文件可能几十 MB，为拿第一行 JSON 而全量解压
  // 既慢又吃内存（61 MB 的压缩文件能解出数百 MB）。
  const WINDOW = 256 * 1024;
  const fd = fs.openSync(file, 'r');
  let chunk;
  try {
    const buf = Buffer.alloc(WINDOW);
    const n = fs.readSync(fd, buf, 0, WINDOW, 0);
    chunk = buf.subarray(0, n);
  } finally {
    fs.closeSync(fd);
  }
  let raw;
  try {
    raw = zlib.zstdDecompressSync(chunk).toString('utf8');
  } catch (e) {
    // 窗口截断了压缩帧时退回全量解压，保证正确性（只是慢一点）
    raw = zlib.zstdDecompressSync(fs.readFileSync(file)).toString('utf8');
  }
  const nl = raw.indexOf('\n');
  return JSON.parse(nl === -1 ? raw : raw.slice(0, nl));
}

const found = [];
if (fs.existsSync(sessRoot)) {
  for (const proj of fs.readdirSync(sessRoot, { withFileTypes: true })) {
    if (!proj.isDirectory()) continue;
    const pp = path.join(sessRoot, proj.name);
    for (const d of fs.readdirSync(pp, { withFileTypes: true })) {
      if (!d.isDirectory()) continue;
      const logp = path.join(pp, d.name, 'session.v4.jsonl.zstd');
      if (!fs.existsSync(logp)) continue;
      try {
        const h = readHeader(logp);
        const st = fs.statSync(logp);
        found.push({ id: h.id, cwd: h.cwd || '', size: st.size, mtime: st.mtimeMs, dir: proj.name, sub: d.name });
      } catch (e) {
        found.push({ id: null, error: e.message, dir: proj.name, sub: d.name });
      }
    }
  }
}

let ws;
if (fs.existsSync(wsFile)) {
  ws = JSON.parse(fs.readFileSync(wsFile, 'utf8'));
} else {
  ws = { unit: { name: 'workspace', version: 2 }, global: { initialized: true, workspaceIds: [], archivedSessionIds: [], pinnedSessionIds: [] }, tables: { workspaces: {} } };
  ws.global.defaultWorkspaceId = undefined;
}
ws.tables = ws.tables || { workspaces: {} };
ws.global = ws.global || { workspaceIds: [], archivedSessionIds: [], pinnedSessionIds: [] };
ws.global.workspaceIds = ws.global.workspaceIds || [];
ws.global.archivedSessionIds = ws.global.archivedSessionIds || [];

const byKey = new Map();
for (const [id, v] of Object.entries(ws.tables.workspaces)) {
  byKey.set(projectKey(v.path).toLowerCase(), id);
}

let added = 0;
let missingWs = 0;
for (const s of found) {
  if (!s.id || !s.cwd) continue;
  const key = projectKey(s.cwd).toLowerCase();
  let wid = byKey.get(key);
  if (!wid) {
    wid = require('node:crypto').randomUUID();
    ws.tables.workspaces[wid] = {
      path: s.cwd,
      title: path.basename(s.cwd.replace(/[\\/]+$/, '')) || 'workspace',
      sessionIds: [],
      createdAt: new Date().toISOString(),
      updatedAt: new Date().toISOString()
    };
    ws.global.workspaceIds.push(wid);
    byKey.set(key, wid);
    missingWs++;
  }
  const v = ws.tables.workspaces[wid];
  v.sessionIds = v.sessionIds || [];
  if (!v.sessionIds.includes(s.id)) { v.sessionIds.push(s.id); added++; }
}

const onDisk = new Set(found.filter((s) => s.id).map((s) => s.id));
const mtime = new Map(found.filter((s) => s.id).map((s) => [s.id, s.mtime || 0]));
for (const [wid, v] of Object.entries(ws.tables.workspaces)) {
  v.sessionIds = (v.sessionIds || []).filter((id) => onDisk.has(id));
  v.sessionIds.sort((a, b) => (mtime.get(a) || 0) - (mtime.get(b) || 0));
}
ws.global.archivedSessionIds = ws.global.archivedSessionIds.filter((id) => onDisk.has(id) && !Object.values(ws.tables.workspaces).some((v) => v.sessionIds.includes(id)));

const declared = Object.values(ws.tables.workspaces).reduce((n, v) => n + v.sessionIds.length, 0);
console.log(JSON.stringify({
  scanned: found.length,
  unreadable: found.filter((s) => !s.id).map((s) => s.dir + '/' + s.sub + ': ' + s.error),
  workspaces: Object.keys(ws.tables.workspaces).length,
  declared,
  onDisk: onDisk.size,
  added,
  newWorkspaces: missingWs,
  written: write
}, null, 2));

if (write) fs.writeFileSync(wsFile, JSON.stringify(ws, null, 2) + '\n', 'utf8');
'@

  if (-not $DryRun) { Set-Content -LiteralPath $jsPath -Value $js -Encoding UTF8 }

  $args = @($jsPath, $DshRoot)
  if ($Write -and -not $DryRun) { $args += '--write' }
  try {
    $out = & $node @args 2>&1
  } finally {
    # 临时脚本必须收掉：里面含会话重建逻辑，留在 %TEMP% 里既占地方也可能被替换利用。
    try { if (Test-Path -LiteralPath $jsPath) { Remove-Item -LiteralPath $jsPath -Force } } catch { }
  }
  $text = ($out | Out-String).Trim()
  try {
    $r = $text | ConvertFrom-Json
    Write-Log ("  扫描 {0} 个会话目录，可读 {1}，工作区 {2}，已挂载 {3}，新增工作区 {4}" -f $r.scanned, $r.onDisk, $r.workspaces, $r.declared, $r.newWorkspaces)
    if (@($r.unreadable).Count -gt 0) { foreach ($u in $r.unreadable) { Write-Log ("  不可读: " + $u) 'WARN' } }
  } catch {
    Write-Log ("  重挂输出无法解析：$text") 'WARN'
  }
  return $true
}

# ---------------------------------------------------------------- 进程控制

function Stop-Dsh {
  $procs = @(Get-DshProcesses)
  if ($procs.Count -eq 0) { Write-Log '应用未运行'; return $true }
  Write-Log ("关闭 {0} 个 DeepSeek Harness 进程" -f $procs.Count)

  # 只对有主窗口的进程发 CloseMainWindow（通常就一个主进程）。
  # Electron 的渲染/GPU/utility 进程没有窗口，对它们调 CloseMainWindow 既无效
  # 又会让主进程的退出流程收到多余信号。让主进程优雅退出，子进程会跟着走。
  $gui = @($procs | Where-Object { $_.MainWindowHandle -ne 0 })
  if ($gui.Count -gt 0) {
    foreach ($p in $gui) { try { $p.CloseMainWindow() | Out-Null } catch { } }
    Start-Sleep -Seconds 3
  }

  $left = @(Get-DshProcesses)
  if ($left.Count -gt 0) {
    # 3 秒后还有残留（主进程没响应 / 僵尸子进程）：逐个强杀。
    # 这里必须用 -Id 精确杀，不能按名字杀，否则可能误伤刚被 DSH 拉起的其它实例。
    foreach ($p in $left) { try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { } }
    Start-Sleep -Seconds 3
  }
  return (@(Get-DshProcesses).Count -eq 0)
}

function Start-DshAndVerify {
  param([int]$TimeoutSec = 120)
  $exe = Get-AppExe -Hint $AppPath
  if (-not $exe) { Write-Log "找不到应用可执行文件（productName 与文件名可能不同，试过 DeepSeek Harness.exe / DeepSeekRuntime.exe）" 'ERR'; return $false }

  $logDir = Join-Path $env:APPDATA '@deepseek-ai\dsh-desktop\logs'
  $before = @()
  if (Test-Path $logDir) {
    $before = @(Get-ChildItem $logDir -Filter 'crash-*host.log' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
  }

  Write-Log "启动 $exe"
  Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe -Parent) | Out-Null

  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2

    if (Test-Path $logDir) {
      $new = @(Get-ChildItem $logDir -Filter 'crash-*host.log' -ErrorAction SilentlyContinue |
               Where-Object { $before -notcontains $_.FullName })
      if ($new.Count -gt 0) {
        Write-Log '检测到新的崩溃日志，启动失败：' 'ERR'
        Get-Content $new[-1].FullName -TotalCount 30 | ForEach-Object { Write-Log ('  ' + $_) 'ERR' }
        return $false
      }
    }

    $procs = @(Get-DshProcesses)
    if ($procs.Count -gt 0) {
      $ports = @()
      try {
        $ports = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
                   Where-Object { $procs.Id -contains $_.OwningProcess })
      } catch { }
      if ($ports.Count -gt 0) {
        $url = 'http://127.0.0.1:' + $ports[0].LocalPort
        Write-Log ("应用就绪：{0}（进程 {1} 个）" -f $url, $procs.Count) 'OK'
        return $true
      }
    }
  }
  Write-Log "等待超时（$TimeoutSec 秒内没等到监听端口）" 'ERR'
  return $false
}

# ---------------------------------------------------------------- 恢复

function Restore-FromSnapshot {
  param([string]$SnapshotDir)

  # 计算 backupRoot 相对 DshHome 的顶层名字（若它在 DshHome 之外则为空）。
  # 必须在「搬走 .dsh」之前算好：默认布局 ~/.dsh/guard-backup 就在 .dsh 内部，
  # 否则 Move-Item 会把备份连同 .dsh 一起搬进 .dsh.broken-*，
  # 新的 .dsh 下重建出空 guard-backup，历史快照全部困在 broken 里（演练实测）。
  $backupTopName = $null
  try {
    $dshFull = [System.IO.Path]::GetFullPath($DshHome).TrimEnd('\', '/')
    $bakFull = [System.IO.Path]::GetFullPath($BackupRoot).TrimEnd('\', '/')
    $prefix = $dshFull + '\'
    if ([string]::Compare($bakFull, 0, $prefix, 0, $prefix.Length, [StringComparison]::OrdinalIgnoreCase) -eq 0) {
      $relative = $bakFull.Substring($prefix.Length)
      $backupTopName = ($relative -split '[\\/]')[0]
    }
  } catch { }

  Write-Head "从快照恢复：$SnapshotDir"
  if (-not (Test-Path $SnapshotDir)) { throw "快照不存在：$SnapshotDir" }
  $check = Test-Snapshot -Dir $SnapshotDir
  if (-not $check.Ok) { throw ("快照不可用：" + $check.Reason) }

  if ($DryRun) {
    Write-Log 'DryRun：将执行 关闭应用 → 旧 .dsh 改名保留 → 复制快照 → 授权文件回迁 → 重挂会话 → 重装插件 → 启动验证'
    return $false
  }

  # 0) 回滚前先把当前状态留一份 manual 快照；留不下来就中止，避免把现场弄丢
  if (-not $DryRun) {
    $keepDir = Join-Path $BackupRoot ('manual-' + $script:Stamp)
    if (Test-Path $keepDir) {
      Write-Log ("  当前状态快照已存在：" + (Split-Path $keepDir -Leaf)) 'OK'
    } else {
      Write-Log '回滚前保存当前状态…'
      try {
        $keep = New-DshSnapshot -Manual
        $kt = Test-Snapshot -Dir $keep
        if (-not $kt.Ok) { throw ("当前状态快照不健康：" + $kt.Reason) }
        Write-Log ("  已保留当前状态：" + (Split-Path $keep -Leaf)) 'OK'
      } catch {
        Write-Log ("  当前状态无法快照，中止回滚：" + $_.Exception.Message) 'ERR'
        return $false
      }
    }
  }

  # 1) 关应用（避免退出时把旧状态写回）。必须在写 pending 标记之前确认真的关掉了，
  #    否则应用仍在运行时 Move-Item 会失败/半成功，而 pending 标记已让下次看门狗不再重试。
  if ($NoProcessControl) {
    Write-Log '已指定 -NoProcessControl：跳过关闭应用（隔离演练 / 测试）' 'WARN'
  } else {
    $stopped = Stop-Dsh
    if (-not $stopped) {
      Write-Log '应用未能关闭（可能权限不足或进程僵死），中止回滚；不写 pending 标记，下次看门狗可继续重试' 'ERR'
      return $false
    }
  }

  # 2) 记录"回滚已开始"：若本进程随应用一起被杀，下次看门狗不会再次自动杀应用
  try {
    @{
      snapshot  = $SnapshotDir
      startedAt = (Get-Date).ToString('s')
      phase     = 'restoring'
    } | ConvertTo-Json | Set-Content -LiteralPath $script:PendingFile -Encoding UTF8
  } catch { Write-Log ('  写入回滚标记失败：' + $_.Exception.Message) 'WARN' }
  Write-Host '@@GUARD:RESTORE-BEGIN@@'

  # 3) 旧树整体改名保留（不删）
  #
  # 必须把备份放在 DshHome 的**父目录**，不能写死 $env:USERPROFILE：
  # -DshRoot 被指定到别处时（隔离演练、测试、或用户自定义数据目录），
  # 写死 USERPROFILE 会把 .dsh.broken-* 丢到用户主目录，和 DshHome 分居两处，
  # 回迁逻辑随后就找不到它。用父目录还保证同一卷，Move-Item 才是原子改名。
  $brokenName = '.dsh.broken-' + $script:Stamp
  $brokenPath = Join-Path (Split-Path $DshHome -Parent) $brokenName

  # 3a) 若快照根目录在 .dsh **内部**（默认布局：~/.dsh/guard-backup），
  #     必须在搬走 .dsh 之前把它移到外面暂存。
  #
  # 否则 Move-Item 会把备份连同 .dsh 一起搬进 .dsh.broken-*，
  # 新 .dsh 下重新建出一个空 guard-backup ——
  # 结果：回滚「成功」了，但所有历史快照都困在 broken 目录里，
  # backupRoot 指向空目录，等于把唯一的救命数据弄丢（演练实测复现）。
  $backupStash = $null
  if ($backupTopName) {
    $backupInDsh = Join-Path $DshHome $backupTopName
    if (Test-Path -LiteralPath $backupInDsh) {
      $backupStash = Join-Path (Split-Path $DshHome -Parent) ('.guard-backup.stash-' + $script:Stamp)
      Write-Log ("  快照根目录在 .dsh 内，先移出暂存 -> $backupStash")
      Move-Item -LiteralPath $backupInDsh -Destination $backupStash -Force
      # 备份搬走后，脚本的日志/pending 目标会指向不存在的路径；
      # 重定向到暂存目录，保证回滚过程中的日志和标记仍然写进真正的备份里。
      $script:LogFile = Join-Path $backupStash 'guard.log'
      $script:PendingFile = Join-Path $backupStash 'pending-restore.json'
    }
  }

  if (Test-Path $DshHome) {
    Write-Log "旧状态改名保留 -> $brokenPath"
    Move-Item -LiteralPath $DshHome -Destination $brokenPath -Force
  }
  New-Item -ItemType Directory -Force -Path $DshHome | Out-Null

  # 3b) 把暂存的备份放回 .dsh 内（回到它原本的位置）
  if ($backupStash -and (Test-Path -LiteralPath $backupStash)) {
    $backupRestored = Join-Path $DshHome $backupTopName
    Move-Item -LiteralPath $backupStash -Destination $backupRestored -Force
    $script:LogFile = Join-Path $backupRestored 'guard.log'
    $script:PendingFile = Join-Path $backupRestored 'pending-restore.json'
    Write-Log ("  快照根目录已放回 -> $backupRestored")
  }

  # 3) 快照未覆盖的内容整体回迁（凭据、附件、各插件的状态文件…）
  #
  # 旧实现用白名单，结果 .env / .credentials.yaml 之外的第三方状态（如 .workbuddy-*.json、
  # 各插件的登录态）全都留在 .dsh.broken-* 里，用户回滚后要手工搬回来。
  # 改成"快照没覆盖的都回迁"，只排除不该动的项，避免新插件状态再次丢失。
  # 注意 storages 要单独处理：workspace.json 与 session_projcache 已由快照写入，不能被旧值盖掉。
  #
  # 还要排除 backupRoot 本身：默认它就是 ~/.dsh/guard-backup，**在 .dsh 内部**。
  # 不排除的话，回滚会把整个备份目录（本机实测 1.4 GB）搬进 .dsh.broken-* 再搬回来：
  # 白白复制上 GB 数据、拖慢回滚；更糟的是日志和 pending 标记就在那儿，
  # 中途失败会让备份"困"在 broken 目录里，下次连快照都找不到。
  $coveredTop = @('sessions', 'storages', 'workspace.json', 'profile')


  $restored = 0
  foreach ($child in @(Get-ChildItem -LiteralPath $brokenPath -Force -ErrorAction SilentlyContinue)) {
    if ($coveredTop -contains $child.Name) { continue }
    if ($backupTopName -and $child.Name -eq $backupTopName) {
      Write-Log ("  跳过 " + $child.Name + "（快照根目录就在 .dsh 内，不参与搬运）")
      continue
    }
    $dst = Join-Path $DshHome $child.Name
    if ($child.PSIsContainer) {
      robocopy $child.FullName $dst /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    } else {
      Copy-Item -LiteralPath $child.FullName -Destination $dst -Force
    }
    $restored++
    Write-Log ("  回迁 " + $child.Name)
  }

  # storages 下除快照已覆盖的项之外，其余（如插件自建缓存）也回迁
  $brokenStorages = Join-Path $brokenPath 'storages'
  if (Test-Path -LiteralPath $brokenStorages) {
    $coveredStorages = @('workspace.json', 'session_projcache')
    $dstStorages = Join-Path $DshHome 'storages'
    New-Item -ItemType Directory -Force -Path $dstStorages | Out-Null
    foreach ($child in @(Get-ChildItem -LiteralPath $brokenStorages -Force -ErrorAction SilentlyContinue)) {
      if ($coveredStorages -contains $child.Name) { continue }
      $dst = Join-Path $dstStorages $child.Name
      if ($child.PSIsContainer) {
        $rc = Invoke-Robocopy -Source $child.FullName -Destination $dst
        if ($rc -ge 8) { Write-Log (("  回迁失败（robocopy exit {0}）：" -f $rc) + $child.Name) 'ERR'; return $false }
      } else {
        Copy-Item -LiteralPath $child.FullName -Destination $dst -Force
      }
      $restored++
      Write-Log ("  回迁 storages\\" + $child.Name)
    }
  }
  Write-Log ("  共回迁 {0} 项快照未覆盖的内容" -f $restored)
  # 4) 复制快照内容（**最后写**，让快照成为最终权威）
  #
  # 必须放在「回迁」之后：profiles 目录不在 coveredTop 里，回迁会把旧 profiles 整棵
  # 拷回来（含 node_modules 和可能已损坏的 package.json）。若先写快照再回迁，
  # 刚恢复好的 profile 会被旧值覆盖回去，等于没恢复（2026-12-03 实测：
  # 快照里是 SNAPSHOT，回滚后变成 BROKEN）。现在旧数据先铺底，快照最后覆盖。
  foreach ($item in @('sessions', 'session_projcache', 'workspace.json', 'profile')) {
    $src = Join-Path $SnapshotDir $item
    if (-not (Test-Path $src)) { continue }
    if ($item -eq 'profile') {
      New-Item -ItemType Directory -Force -Path $ProfDir | Out-Null
      Copy-Item (Join-Path $src '*') $ProfDir -Force -Recurse
    } elseif ($item -eq 'workspace.json') {
      New-Item -ItemType Directory -Force -Path (Join-Path $DshHome 'storages') | Out-Null
      Copy-Item $src (Join-Path $DshHome 'storages\workspace.json') -Force
    } elseif ($item -eq 'session_projcache') {
      $dst = Join-Path $DshHome 'storages\session_projcache'
      New-Item -ItemType Directory -Force -Path $dst | Out-Null
      $rc = Invoke-Robocopy -Source $src -Destination $dst
      if ($rc -ge 8) { Write-Log ("  恢复失败（robocopy exit $rc）：session_projcache") 'ERR'; return $false }
    } else {
      $rc = Invoke-Robocopy -Source $src -Destination (Join-Path $DshHome $item)
      if ($rc -ge 8) { Write-Log ("  恢复失败（robocopy exit $rc）：$item") 'ERR'; return $false }
    }
  }


  # 5) profile 兜底：清单为空就写最小模板
  $pkgPath = Join-Path $ProfDir 'package.json'
  if (-not (Test-Path $pkgPath) -or (Get-Item $pkgPath).Length -eq 0) {
    Write-Log '  profile 清单缺失，写入最小模板（2 个内置 bundle）' 'WARN'
    @'
{
  "name": "dsh-profile-desktop",
  "private": true,
  "dependencies": {},
  "dsh": {
    "profile": {
      "bundles": [
        "@deepseek-ai/dsh-base",
        "@deepseek-ai/dsh-web-app"
      ]
    }
  }
}
'@ | Set-Content -LiteralPath $pkgPath -Encoding UTF8
  }

  # 6) 会话重挂（参数名必须是 $DshRoot；旧代码传 -Home 会因 ErrorActionPreference=Stop 抛错中断回滚）
  try {
    Invoke-SessionRelink -DshRoot $DshHome -Write | Out-Null
  } catch {
    Write-Log ("  会话重挂失败（不阻断回滚）：" + $_.Exception.Message) 'WARN'
  }

  # 7) 插件重装
  if (-not $SkipInstall) {
    $pkg = [System.IO.File]::ReadAllText($pkgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $depCount = if ($pkg.dependencies) { @($pkg.dependencies.PSObject.Properties).Count } else { 0 }
    if ($depCount -gt 0) {
      $pnpm = Get-Command pnpm -ErrorAction SilentlyContinue
      if ($pnpm) {
        Write-Log ("重装 {0} 个插件依赖（约 1-2 分钟）…" -f $depCount)
        Push-Location $ProfDir
        try { & pnpm install --reporter=append-only 2>&1 | Select-Object -Last 6 | ForEach-Object { Write-Log ('  ' + $_) } }
        catch { Write-Log ("pnpm install 失败：" + $_.Exception.Message) 'ERR' }
        finally { Pop-Location }
      } else {
        Write-Log '未找到 pnpm，跳过插件重装（插件功能会缺失）' 'WARN'
      }
    }
  }

  try { if (Test-Path $script:PendingFile) { Remove-Item -LiteralPath $script:PendingFile -Force } } catch { }
  Write-Log '恢复动作完成' 'OK'
  Write-Host '@@GUARD:RESTORE-END@@'
  return $true
}

function Get-BestSnapshot {
  param([string]$Preferred = '')
  if ($Preferred) {
    if (-not (Test-Path $Preferred)) { throw "指定的快照不存在：$Preferred" }
    return $Preferred
  }
  # 注意 @(...)：Get-HealthySnapshots 只有一个元素时返回的是单个对象而不是数组，
  # 直接 .Count 会得到空值（日志里就出现「找到  份健康快照」）。必须强制成数组。
  $healthy = @(Get-HealthySnapshots)
  if ($healthy.Count -eq 0) { throw "找不到任何健康快照（$BackupRoot 全被污染或不存在）" }
  Write-Log ("找到 {0} 份健康快照，选最新的：{1}（{2}）" -f $healthy.Count, $healthy[0].Name, $healthy[0].Time.ToString('yyyy-MM-dd HH:mm:ss'))
  return $healthy[0].Dir
}

# ---------------------------------------------------------------- 计划任务

function Install-GuardTasks {
  Write-Head '安装防护计划任务'
  $self = $MyInvocation.MyCommand.Path
  if (-not $self) { $self = $PSCommandPath }
  if (-not $self -or -not (Test-Path $self)) { throw '无法定位脚本自身路径' }

  $defs = @(
    @{ Name = 'dsh-guard-watch';    Mode = 'Watch';    Interval = (New-TimeSpan -Minutes 10); Desc = 'DSH 看门狗：发现批量清零立刻回滚' },
    @{ Name = 'dsh-guard-snapshot'; Mode = 'Snapshot'; Interval = (New-TimeSpan -Hours 2);    Desc = 'DSH 状态快照（每2小时，带完整性闸门）' }
  )

  foreach ($d in $defs) {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
      -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode {1} -Auto' -f $self, $d.Mode)
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval $d.Interval
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    if ($DryRun) { Write-Log ("  (DryRun) 将注册 " + $d.Name) }
    else {
      Register-ScheduledTask -TaskName $d.Name -Action $action -Trigger $trigger -Settings $settings -Description $d.Desc -Force | Out-Null
      Write-Log ("  已注册 " + $d.Name) 'OK'
    }
  }

  # 开机自检
  $logonAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Auto -Auto' -f $self)
  $logonTrigger = New-ScheduledTaskTrigger -AtLogOn
  $logonSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
  if ($DryRun) {
    Write-Log '  (DryRun) 将注册 dsh-guard-logon（失败则退回启动文件夹快捷方式）'
  } else {
    $logonOk = $false
    try {
      Register-ScheduledTask -TaskName 'dsh-guard-logon' -Action $logonAction -Trigger $logonTrigger -Settings $logonSettings -Description 'DSH 开机自检（坏了就自动恢复）' -Force -ErrorAction Stop | Out-Null
      $logonOk = $true
      Write-Log '  已注册 dsh-guard-logon' 'OK'
    } catch {
      Write-Log ('  登录任务注册被拒（' + $_.Exception.Message + '），改用启动文件夹') 'WARN'
    }
    if (-not $logonOk) {
      $startup = [Environment]::GetFolderPath('Startup')
      $lnkPath = Join-Path $startup 'DSH Guard.lnk'
      $ws = New-Object -ComObject WScript.Shell
      $lnk = $ws.CreateShortcut($lnkPath)
      $lnk.TargetPath = 'powershell.exe'
      $lnk.Arguments = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Auto -Auto' -f $self)
      $lnk.WorkingDirectory = Split-Path $self -Parent
      $lnk.Description = 'DSH 开机自检（坏了就自动恢复）'
      $lnk.Save()
      Write-Log ('  已放置启动快捷方式：' + $lnkPath) 'OK'
    }
  }

  # 清掉上一版脚本装的重复任务，避免同时快照
  foreach ($old in 'dsh-state-snapshot-2h') {
    $t = Get-ScheduledTask -TaskName $old -ErrorAction SilentlyContinue
    if ($t) {
      if ($DryRun) { Write-Log "  (DryRun) 将移除旧任务 $old" }
      else { Unregister-ScheduledTask -TaskName $old -Confirm:$false; Write-Log ("  移除旧任务 " + $old) 'OK' }
    }
  }

  Write-Log '计划任务安装完成' 'OK'
}

# ---------------------------------------------------------------- 看门狗

# 只隔离"坏掉的会话文件"，不动整棵 .dsh、不杀应用。
# DSH 的会话日志是追加写的，单个文件坏掉只影响那一个会话，
# 用整树回滚去修它属于"用原子弹修一个灯泡"（2026-12-02 01:10 事故）。
function Repair-BadSessions {
  param([string[]]$Paths)
  $moved = 0
  if ($DryRun) {
    foreach ($p in $Paths) { Write-Log ("  (DryRun) 将隔离损坏会话：" + $p) 'WARN' }
    return 0
  }
  foreach ($p in $Paths) {
    if (-not $p) { continue }
    if (-not (Test-Path -LiteralPath $p)) { continue }
    try {
      $item = Get-Item -LiteralPath $p
      if (((Get-Date) - $item.LastWriteTime).TotalSeconds -lt 120) {
        Write-Log ("  跳过正在写入的会话：" + $p) 'WARN'
        continue
      }
      $dest = $p + '.corrupt-' + $script:Stamp
      Move-Item -LiteralPath $p -Destination $dest -Force
      Write-Log ("  已隔离损坏会话：" + $p + " -> " + (Split-Path $dest -Leaf)) 'WARN'
      $moved++
    } catch {
      Write-Log ("  隔离失败：" + $p + " : " + $_.Exception.Message) 'ERR'
    }
  }
  return $moved
}

function Invoke-Watch {
  $statePath = Join-Path $BackupRoot 'guard-state.json'
  $health = Test-DshHealth

  # 上次自动回滚没跑完（应用被中途关闭 / 脚本被连带杀掉）：
  # 状态健康就清理标记；仍不健康则不再自动重试，避免每 10 分钟杀一次应用。
  if (Test-Path $script:PendingFile) {
    if ($health.Ok) {
      Write-Log '看门狗：发现上次回滚遗留标记，但当前状态健康，清理标记' 'WARN'
      try { Remove-Item -LiteralPath $script:PendingFile -Force } catch { }
    } else {
      $failed = Join-Path $BackupRoot ('pending-restore.failed-' + $script:Stamp + '.json')
      try { Move-Item -LiteralPath $script:PendingFile -Destination $failed -Force } catch { }
      Write-Log '看门狗：上次自动回滚未完成；为避免反复杀应用，本次不再自动重试' 'ERR'
      Write-Log ("  请手动执行：powershell -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Mode Restore") 'ERR'
      return
    }
  }

  # 触发条件：致命问题（含批量清零 / 清单 0 字节 / 插件全缺 / 多个会话损坏）
  if (-not $health.Ok) {
    Write-Log '看门狗：检测到故障' 'ERR'
    foreach ($c in $health.Critical) { Write-Log ('  ' + $c) 'ERR' }
    foreach ($b in @($health.BadSessions)) { Write-Log ('  会话异常：' + $b) 'ERR' }

    # 只有"会话文件"这一项致命：先隔离坏文件，绝不整树回滚、绝不杀应用。
    if ($health.SessionCritical -and @($health.Critical).Count -eq 1) {
      $fixed = Repair-BadSessions -Paths @($health.BadSessionPaths)
      $recheck = Test-DshHealth
      if ($recheck.Ok) {
        Write-Log ("看门狗：已隔离 {0} 个损坏会话，应用继续运行，无需回滚" -f $fixed) 'OK'
        return
      }
      Write-Log '看门狗：隔离未完全生效；会话问题不整树回滚，保持应用运行，请人工检查' 'ERR'
      return
    }

    # 二次复核：给"正在写入 / 被杀软临时占用"的瞬时误报一次机会
    if (-not $DryRun) { Start-Sleep -Seconds 5 }
    $confirm = Test-DshHealth
    if ($confirm.Ok) {
      Write-Log '看门狗：复核已恢复正常，判定为瞬时误报，不执行回滚' 'OK'
      return
    }

    try {
      $snap = Get-BestSnapshot
      Write-Log ("  尝试自动回滚到：" + (Split-Path $snap -Leaf))
      $ok = Restore-FromSnapshot -SnapshotDir $snap
      if ($ok) {
        if (-not $NoRestart -and -not $DryRun -and -not $NoProcessControl) { Start-DshAndVerify | Out-Null }
        $after = Test-DshHealth
        if ($after.Ok) { Write-Log '看门狗：回滚成功，已恢复正常' 'OK' }
        else { Write-Log '看门狗：回滚后仍不健康，请人工介入' 'ERR' }
      }
    } catch {
      Write-Log ("  自动回滚失败：" + $_.Exception.Message) 'ERR'
    }
    return
  }

  # 每 10 分钟的常态：记基线，便于事后判断"什么时候开始坏的"
  if (-not $DryRun) {
    @{
      time = (Get-Date).ToString('s')
      sessions = $health.SessionCount
      zero = $health.ZeroCount
      ok = $health.Ok
    } | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
  }
}

# ---------------------------------------------------------------- 快照清理

# 清理多余快照：自动快照保留最新 $KeepAuto 份，手动快照保留最新 $KeepManual 份；
# $OlderThanDays > 0 时额外删除超过 N 天的快照。
# 安全闸门：至少保留 1 份健康快照；恢复在途（pending-restore.json）时跳过；
# 刚写过 10 分钟内的快照（可能正在写）跳过。
function Prune-Snapshots {
  param(
    [string]$Root = $BackupRoot,
    [int]$KeepAuto = 40,
    [int]$KeepManual = 20,
    [int]$OlderThanDays = 0
  )

  Write-Head "清理多余快照（$Root）"

  if (-not (Test-Path -LiteralPath $Root)) {
    Write-Log '快照根目录不存在，无需清理' 'WARN'
    return $true
  }

  $dirs = @(Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue)
  if ($dirs.Count -eq 0) {
    Write-Log '快照根目录为空，无需清理' 'WARN'
    return $true
  }

  # 安全闸门：恢复在途，别动现场
  if (Test-Path -LiteralPath $script:PendingFile) {
    # 这是「保护」而不是「失败」：恢复在途时本来就不该清理。
    # 返回 $true 让调用方 exit 0，否则插件会把它记成失败并弹错误提醒，
    # 用户看到的是"清理失败"，实际是"清理被有意跳过"。
    Write-Log '存在 pending-restore.json（恢复在途），跳过清理（属正常保护，不是失败）' 'WARN'
    return $true
  }

  $now = Get-Date
  $inFlight = $now.AddMinutes(-10)   # mtime 在 10 分钟内的可能是正在写的快照
  $olderThan = if ($OlderThanDays -gt 0) { $now.AddDays(-$OlderThanDays) } else { $null }

  # 收集候选：排除非快照目录与正在写的
  $candidates = New-Object System.Collections.ArrayList
  foreach ($d in $dirs) {
    $name = $d.Name
    $isAuto = $name -match '^\d{8}-\d{6}$'
    $isManual = $name -match '^manual-'
    if (-not $isAuto -and -not $isManual) { continue }
    if ($d.LastWriteTime -gt $inFlight) {
      Write-Log ("  跳过正在写入的快照：" + $name) 'WARN'
      continue
    }
    [void]$candidates.Add([pscustomobject]@{
      Dir   = $d.FullName
      Name  = $name
      IsAuto = $isAuto
      Mtime = $d.LastWriteTime
    })
  }

  $toDelete = New-Object System.Collections.ArrayList

  # 自动快照：保留最新 $KeepAuto 份
  $auto = @($candidates | Where-Object { $_.IsAuto } | Sort-Object Mtime -Descending)
  for ($i = 0; $i -lt $auto.Count; $i++) {
    if ($i -lt [math]::Max(0, $KeepAuto)) { continue }
    [void]$toDelete.Add($auto[$i])
  }

  # 手动快照：保留最新 $KeepManual 份
  $manual = @($candidates | Where-Object { -not $_.IsAuto } | Sort-Object Mtime -Descending)
  for ($i = 0; $i -lt $manual.Count; $i++) {
    if ($i -lt [math]::Max(0, $KeepManual)) { continue }
    [void]$toDelete.Add($manual[$i])
  }

  # 按天淘汰：两类中早于阈值的也删
  if ($olderThan) {
    foreach ($item in $candidates) {
      if ($item.Mtime -lt $olderThan) { [void]$toDelete.Add($item) }
    }
  }

  $toDelete = @($toDelete | Sort-Object Dir -Unique)

  # 安全闸门：至少保留 1 份健康快照
  if ($toDelete.Count -gt 0) {
    $healthy = Get-HealthySnapshots -Root $Root
    if (@($healthy).Count -eq 0) {
      Write-Log '没有任何健康快照，跳过清理（避免清空）' 'ERR'
      return $false
    }
    $healthyToDelete = @($healthy | Where-Object { $toDelete.Dir -contains $_.Dir })
    if (@($healthyToDelete).Count -eq @($healthy).Count) {
      Write-Log ("清理将删除全部 {0} 份健康快照，跳过" -f @($healthy).Count) 'ERR'
      return $false
    }
  }

  if ($DryRun) {
    foreach ($item in $toDelete) { Write-Log ("  (DryRun) 将删除：" + $item.Name) 'WARN' }
    Write-Log ("  DryRun：将删除 {0} 份" -f @($toDelete).Count) 'WARN'
    return $true
  }

  $freedBytes = 0
  $deleted = 0
  foreach ($item in $toDelete) {
    try {
      $size = (Get-ChildItem -LiteralPath $item.Dir -Recurse -File -ErrorAction SilentlyContinue |
              Measure-Object -Sum Length).Sum
      if (-not $size) { $size = 0 }
      Remove-Item -LiteralPath $item.Dir -Recurse -Force -ErrorAction Stop
      $freedBytes += $size
      $deleted++
      Write-Log ("  已删除：" + $item.Name + "（" + [math]::Round($size / 1MB, 1) + " MB）") 'OK'
    } catch {
      Write-Log ("  删除失败：" + $item.Name + " : " + $_.Exception.Message) 'ERR'
    }
  }

  Write-Log ("清理完成：删除 {0} 份，释放 {1:N1} MB，剩余 {2} 份" -f
             $deleted, ($freedBytes / 1MB), (@($dirs).Count - $deleted)) 'OK'
  return $true
}

# ---------------------------------------------------------------- 主流程

Write-Head ("DSH 守护脚本  模式=$Mode  " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
Write-Log ("DSH_HOME = $DshHome")

switch ($Mode) {
  'Verify' {
    $h = Test-DshHealth
    Show-Health -Health $h
    Write-Log '=== 快照健康度 ==='
    $snaps = @(Get-HealthySnapshots)
    if ($snaps.Count -eq 0) {
      Write-Log '  没有任何健康快照！立刻跑 -Mode Snapshot' 'ERR'
      # 确定性 ASCII 标记：插件的 FAULT_RE 不必依赖中文关键词就能识别"安全网已消失"
      Write-Host '@@GUARD:NO-HEALTHY-SNAPSHOT@@'
    }
    else {
      foreach ($s in ($snaps | Select-Object -First 5)) {
        Write-Log ("  {0}  会话 {1}" -f $s.Name, $s.Sessions) 'OK'
      }
    }
    if (-not $h.Ok) { exit 2 }
  }

  'Snapshot' {
    $dest = New-DshSnapshot
    $t = Test-Snapshot -Dir $dest
    if (-not $t.Ok) { Write-Log ("快照判定不健康：" + $t.Reason) 'ERR'; exit 2 }
    # 落盘后验证：目录必须真实存在于 BackupRoot 下且非空。
    # 只看 Test-Snapshot 不够——它检查的是 $dest 本身，若 BackupRoot 中途被外部删掉、
    # $dest 被重建到别处或为空，快照会"报告成功"但实际不存在（2026-12-02 本机实证）。
    if ($DryRun) { break }
    $real = Get-Item -LiteralPath $dest -ErrorAction SilentlyContinue
    $size = 0
    if ($real) { $size = (Get-ChildItem -LiteralPath $dest -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Sum Length).Sum }
    if (-not $real -or $size -le 0) {
      Write-Log ("快照落盘验证失败：{0} 不存在或为空（{1} 字节）" -f $dest, $size) 'ERR'
      exit 4
    }
    Write-Host '@@GUARD:SNAPSHOT-OK@@'
  }

  'Prune' {
    $ok = Prune-Snapshots -Root $BackupRoot -KeepAuto $KeepAuto -KeepManual $KeepManual -OlderThanDays $OlderThanDays
    if (-not $ok) { exit 2 }
  }

  'Install' {
    Install-GuardTasks
  }

  'Watch' {
    Invoke-Watch
  }

  'Restore' {
    $snap = Get-BestSnapshot -Preferred $FromSnapshot
    # 必须接住返回值：中止回滚时不能继续去启动应用，否则会拿着没恢复的状态启动，
    # 用户以为回滚完成了。注意 DryRun 下函数按设计返回 $false（表示"没有真的做"），
    # 那不是失败，不能据此 exit 5。
    $restored = Restore-FromSnapshot -SnapshotDir $snap
    if (-not $DryRun -and -not $restored) {
      Write-Log '恢复未执行（见上方原因），不启动应用' 'ERR'
      exit 5
    }
    if (-not $NoRestart -and -not $DryRun -and -not $NoProcessControl) { Start-DshAndVerify | Out-Null }
  }

  'Auto' {
    # 1) 体检
    Write-Head '第一步：体检'
    $h = Test-DshHealth
    Show-Health -Health $h

    if ($h.Ok) {
      Write-Log '当前状态健康，无需恢复' 'OK'
      # 2) 补一份快照
      Write-Head '第二步：补快照'
      $dest = New-DshSnapshot
      $t = Test-Snapshot -Dir $dest
      Write-Log ("快照判定：" + $t.Reason) ($(if ($t.Ok) { 'OK' } else { 'WARN' }))
      # 3) 快照补完了
      #
      # 这里原来会调 Install-GuardTasks 注册 Windows 计划任务（dsh-guard-watch /
      # dsh-guard-snapshot），但插件的核心卖点恰恰是"用进程内调度取代计划任务，
      # 从根上不弹 PowerShell 窗口"。Auto 模式多由 launch.vbs 在开机/崩溃恢复时触发，
      # 一装计划任务就会把弹窗问题重新引回来，与插件定位直接冲突。
      # 需要计划任务的是纯命令行用户，他们可以显式跑 -Mode Install。
      if (-not $DryRun) {
        $existingTask = Get-ScheduledTask -TaskName 'dsh-guard-watch' -ErrorAction SilentlyContinue
        if ($existingTask) {
          Write-Log ("检测到遗留计划任务 dsh-guard-watch（{0}）：插件已用进程内调度，建议 -Mode Install 之外手动禁用，避免与插件重复执行" -f $existingTask.State) 'WARN'
        }
      }
      # 4) 没在跑就拉起来
      if ((Get-DshProcesses | Measure-Object).Count -eq 0 -and -not $NoRestart -and -not $DryRun -and -not $NoProcessControl) {
        Write-Head '第四步：启动应用'
        Start-DshAndVerify | Out-Null
      }
    } else {
      # 坏了：先留证据，再恢复
      Write-Head '第二步：保留故障现场'
      if (-not $DryRun) { New-DshSnapshot -Manual | Out-Null }

      Write-Head '第三步：挑一份健康快照'
      $snap = Get-BestSnapshot -Preferred $FromSnapshot
      Write-Log ("使用快照：" + $snap)

      Write-Head '第四步：恢复'
      # 必须接住返回值：Restore-FromSnapshot 会在"应用关不掉 / 当前状态无法快照"
      # 这类情况下返回 $false 中止回滚。旧代码 | Out-Null 丢掉结果后照常往下走，
      # 于是没恢复成也会打印"复查"和"启动"，看起来像成功了。
      $restored = Restore-FromSnapshot -SnapshotDir $snap
      if (-not $DryRun -and -not $restored) {
        Write-Log '恢复未执行（见上方原因），中止后续步骤；请人工检查' 'ERR'
        exit 5
      }

      Write-Head '第五步：复查'
      $after = Test-DshHealth
      Show-Health -Health $after

      Write-Head '第六步：启动并验证'
      if (-not $NoRestart -and -not $DryRun -and -not $NoProcessControl) {
        $ok = Start-DshAndVerify
        if (-not $ok) { Write-Log '启动未通过，输出已写入 guard.log' 'ERR'; exit 3 }
      }

      if (-not $after.Ok) { exit 2 }
    }

    Write-Head '完成'
    Write-Log ("日志：$script:LogFile")
    if ($TranscriptRoot) { Write-Log ("会话全文备份：" + $TranscriptRoot + "（若存在）") }
  }
}
