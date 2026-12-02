# 隔离回滚演练 —— 在真实 .dsh 的副本上跑完整的 -Mode Restore 流程。
#
# 目的：验证回滚链路（Stop 跳过 → 快照校验 → 旧树改名 → 复制 → 回迁 →
# 会话重挂 → pending 清理）在真实数据规模下能跑通，而不碰生产 .dsh、
# 不杀正在运行的 DSH、不会让当前对话断线。
#
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File scripts/rehearse-restore.ps1

$ErrorActionPreference = 'Stop'

$repo     = Split-Path $PSScriptRoot -Parent
$guardPs1 = Join-Path $PSScriptRoot 'dsh-guard.ps1'
$realHome = Join-Path $env:USERPROFILE '.dsh'

if (-not (Test-Path $realHome)) { throw "找不到真实 .dsh：$realHome" }
if (-not (Test-Path $guardPs1)) { throw "找不到守护脚本：$guardPs1" }

$work = Join-Path $env:TEMP ("guard-rehearsal-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
$sandbox = Join-Path $work 'sandbox'
$dshCopy = Join-Path $sandbox '.dsh'
# 关键：生产里 backupRoot 默认是 ~/.dsh/guard-backup，**在 .dsh 内部**。
# 演练必须忠实复制这个布局，否则就验不到"回滚搬走 .dsh 时备份目录跟着走"
# 这个真实风险（详见 Restore-FromSnapshot 里对 backupTopName 的处理）。
$backup  = Join-Path $dshCopy 'guard-backup'

Write-Host ''
Write-Host ('=' * 68) -ForegroundColor Cyan
Write-Host '  隔离回滚演练（不碰真实数据 / 不杀真实进程）' -ForegroundColor Cyan
Write-Host ('=' * 68) -ForegroundColor Cyan
Write-Host "真实 .dsh : $realHome"
Write-Host "演练沙箱  : $work"
Write-Host ''

# ---------------------------------------------------------------- 1. 准备沙箱
Write-Host '[1/7] 复制真实 .dsh 到沙箱（这步最慢，约 270 MB）…' -ForegroundColor Yellow
New-Item -ItemType Directory -Force -Path $dshCopy | Out-Null

# 用 robocopy 而不是 Copy-Item：文件多、要保留时间戳，且 node_modules 里有大量小文件。
# /XD 排除体积大且与回滚验证无关的目录，dg 是全局缓存。
$excludeDirs = @('dsh-runtimes', 'cache', 'dsh-ops', 'attachments')
$rcArgs = @($realHome, $dshCopy, '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
foreach ($d in $excludeDirs) { $rcArgs += @('/XD', (Join-Path $realHome $d)) }
$null = robocopy @rcArgs
if ($LASTEXITCODE -ge 8) { throw "复制 .dsh 失败（robocopy exit=$LASTEXITCODE）" }
Write-Host '      复制完成' -ForegroundColor Green

# 造一个"回滚目标"快照：模拟一份健康快照，但内容故意与当前不同，
# 这样能验证"确实发生了回滚"，而不是原地没动。
Write-Host '[2/7] 构造目标快照（内容标记为 ROLLBACK-TARGET）…' -ForegroundColor Yellow
$target = Join-Path $backup ('manual-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force -Path (Join-Path $target 'sessions\probe') | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $target 'profile') | Out-Null

# workspace.json：回滚后应变成这个内容
'{"rolledBack":true,"marker":"ROLLBACK-TARGET"}' |
    Set-Content -LiteralPath (Join-Path $target 'workspace.json') -Encoding UTF8
# profile 清单：让 Test-Snapshot 的"关键文件必须在"通过
'{"name":"rehearsal-profile"}' |
    Set-Content -LiteralPath (Join-Path $target 'profile\package.json') -Encoding UTF8
# 一份合法 zstd 会话（前 4 字节是 zstd 魔数 28 B5 2F FD）
# 用 .NET API 写字节：PowerShell 5.1 的 Set-Content 没有 -AsByteStream（那是 7.x 的）
[System.IO.File]::WriteAllBytes(
    (Join-Path $target 'sessions\probe\session.v4.jsonl.zstd'),
    [byte[]](0x28,0xB5,0x2F,0xFD,0,0,0,0,0,0,0,0,0,0,0,0)
)
Write-Host "      快照：$(Split-Path $target -Leaf)" -ForegroundColor Green

# ---------------------------------------------------------------- 2. 记录回滚前状态
Write-Host '[3/7] 记录回滚前状态…' -ForegroundColor Yellow
$before = [pscustomobject]@{
    WorkspaceMd5 = (Get-FileHash (Join-Path $dshCopy 'storages\workspace.json') -Algorithm MD5).Hash
    Sessions     = @(Get-ChildItem (Join-Path $dshCopy 'sessions') -Recurse -File -Filter 'session.v4.jsonl.zstd' -ErrorAction SilentlyContinue).Count
    HasProfile   = Test-Path (Join-Path $dshCopy 'profiles\desktop\package.json')
    TopLevel     = @(Get-ChildItem $dshCopy -Force -ErrorAction SilentlyContinue).Count
    BackupTop    = (Split-Path $backup -Leaf)
}
Write-Host ("      workspace.json MD5 : {0}" -f $before.WorkspaceMd5)
Write-Host ("      会话文件数         : {0}" -f $before.Sessions)
Write-Host ("      顶层项数           : {0}" -f $before.TopLevel)
Write-Host ("      backupRoot 位于    : .dsh\{0}（与生产一致，在 .dsh 内部）" -f $before.BackupTop)

# ---------------------------------------------------------------- 3. 执行回滚
Write-Host '[4/7] 执行 -Mode Restore -NoProcessControl …' -ForegroundColor Yellow
$restoreOut = & powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden `
    -File $guardPs1 -Mode Restore `
    -DshRoot $dshCopy -BackupRoot $backup `
    -NoProcessControl -NoRestart -SkipInstall 2>&1
$restoreExit = $LASTEXITCODE
$restoreText = ($restoreOut | Out-String)
Write-Host "      exit=$restoreExit" -ForegroundColor Green

# ---------------------------------------------------------------- 4. 验证结果
Write-Host '[5/7] 校验回滚结果…' -ForegroundColor Yellow
$checks = New-Object System.Collections.ArrayList
function Add-Check($name, $ok, $detail) {
    [void]$checks.Add([pscustomobject]@{ Name = $name; Ok = [bool]$ok; Detail = $detail })
    $mark = if ($ok) { '✓' } else { '✗' }
    $color = if ($ok) { 'Green' } else { 'Red' }
    Write-Host ("      $mark {0}{1}" -f $name, $(if ($detail) { "  — $detail" } else { '' })) -ForegroundColor $color
}

Add-Check '回滚流程正常退出' ($restoreExit -eq 0) "exit=$restoreExit"

# 4.1 目标快照内容是否真的被恢复（workspace.json 应变成 ROLLBACK-TARGET）
$newWsPath = Join-Path $dshCopy 'storages\workspace.json'
$restored = Test-Path $newWsPath
$wsContent = if ($restored) { Get-Content $newWsPath -Raw } else { '' }
Add-Check 'workspace.json 已恢复为快照内容' ($wsContent -match 'ROLLBACK-TARGET') $(if ($restored) { '找到标记' } else { '文件不存在' })

# 4.2 旧树是否被保留（.dsh.broken-* 应出现在沙箱父目录）
$broken = @(Get-ChildItem $sandbox -Directory -Filter '.dsh.broken-*' -ErrorAction SilentlyContinue)
Add-Check '旧状态已改名保留（.dsh.broken-*）' ($broken.Count -eq 1) $(if ($broken.Count -ge 1) { $broken[0].Name } else { "找到 $($broken.Count) 个" })

# 4.3 快照未覆盖的项是否回迁（attachments 被排除复制，所以拿 .credentials.yaml 验）
$brokenDir = if ($broken.Count -ge 1) { $broken[0].FullName } else { $null }
if ($brokenDir) {
    $credSrc = Join-Path $brokenDir '.credentials.yaml'
    $credDst = Join-Path $dshCopy '.credentials.yaml'
    if (Test-Path $credSrc) {
        Add-Check '.credentials.yaml 已回迁' (Test-Path $credDst) ''
    } else {
        Add-Check '.credentials.yaml 回迁（源不存在，跳过）' $true '真实 .dsh 无此文件'
    }
    # 顶层项数量应基本守恒（回迁生效的证据）
    $afterTop = @(Get-ChildItem $dshCopy -Force -ErrorAction SilentlyContinue).Count
    Add-Check '顶层项未丢失' ($afterTop -ge ($before.TopLevel - 2)) "回滚前 $($before.TopLevel) → 回滚后 $afterTop"
}

# 4.4 pending-restore.json 必须被清理（否则下次看门狗不再自动重试）
$pending = Join-Path $backup 'pending-restore.json'
Add-Check 'pending-restore.json 已清理' (-not (Test-Path $pending)) $(if (Test-Path $pending) { '仍残留' } else { '已清理' })

# 4.4b backupRoot 在 .dsh 内部时必须原地保留，不能被搬进 .dsh.broken-*
#     否则回滚会把上 GB 备份搬来搬去，中途失败还会让备份"困"在 broken 目录里。
if ($brokenDir) {
    $bakInBroken = Join-Path $brokenDir $before.BackupTop
    $bakInDsh = Join-Path $dshCopy $before.BackupTop
    # broken 里允许存在一个**空壳**目录：Move-Item 之后旧的 .dsh 结构还在，
    # 重建日志时会顺手建出目录。真正要防的是"有实际内容/有快照"的备份被搬走。
    $brokenHasContent = $false
    if (Test-Path -LiteralPath $bakInBroken) {
        $brokenFiles = @(Get-ChildItem -LiteralPath $bakInBroken -Recurse -File -ErrorAction SilentlyContinue)
        $brokenSnaps = @(Get-ChildItem -LiteralPath $bakInBroken -Directory -ErrorAction SilentlyContinue |
                         Where-Object { $_.Name -match '^\d{8}-\d{6}$' -or $_.Name -like 'manual-*' })
        $brokenHasContent = ($brokenFiles.Count -gt 0) -or ($brokenSnaps.Count -gt 0)
    }
    Add-Check 'backupRoot 未被搬进 .dsh.broken-*' (-not $brokenHasContent) $(if ($brokenHasContent) { '有内容被搬走' } else { '仅空壳或无目录' })
    Add-Check 'backupRoot 仍在 .dsh 内可用' (Test-Path $bakInDsh) $(if (Test-Path $bakInDsh) { '正常' } else { '丢失' })
    # 备份里的快照应完好（这是回滚的命根子）
    $snapAfter = @(Get-ChildItem $bakInDsh -Directory -ErrorAction SilentlyContinue |
                   Where-Object { $_.Name -match '^\d{8}-\d{6}$' -or $_.Name -like 'manual-*' })
    Add-Check '回滚后备份仍含快照' ($snapAfter.Count -ge 2) "快照 $($snapAfter.Count) 份"
}

# 4.5 回滚前保底快照应存在（Restore 会先打 manual-*）
$manual = @(Get-ChildItem $backup -Directory -Filter 'manual-*' -ErrorAction SilentlyContinue)
Add-Check '回滚前保底快照已生成' ($manual.Count -ge 2) "manual-* 共 $($manual.Count) 份（含构造的目标快照）"

# 4.6 profile 应被恢复
Add-Check 'profile 清单已恢复' (Test-Path (Join-Path $dshCopy 'profiles\desktop\package.json')) ''

# ---------------------------------------------------------------- 5. 清理
Write-Host '[6/7] 清理沙箱…' -ForegroundColor Yellow
$sizeMb = [math]::Round(((Get-ChildItem $work -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Sum Length).Sum) / 1MB, 1)

Write-Host '[7/7] 汇总' -ForegroundColor Yellow
Write-Host ''
$failed = @($checks | Where-Object { -not $_.Ok })
$passed = @($checks | Where-Object { $_.Ok })
Write-Host ("  通过 {0} / {1}" -f $passed.Count, $checks.Count) -ForegroundColor $(if ($failed.Count -eq 0) { 'Green' } else { 'Yellow' })
if ($failed.Count -gt 0) {
    Write-Host '  失败项：' -ForegroundColor Red
    foreach ($f in $failed) { Write-Host ("    ✗ {0} {1}" -f $f.Name, $f.Detail) -ForegroundColor Red }
}
Write-Host ''
Write-Host '  --- 回滚日志（节选）---' -ForegroundColor DarkGray
$restoreText -split "`r?`n" | Where-Object { $_ -match '回滚|恢复|快照|隔离|重挂|回迁|ERR|WARN|@@GUARD' } |
    Select-Object -First 25 | ForEach-Object { Write-Host ("  " + $_) -ForegroundColor DarkGray }
Write-Host ''

# 保留沙箱供人工检查（删除会掩盖问题）；提示用户手动清理
Write-Host ("  沙箱保留在：$work  （{0} MB，确认无误后可手动删除）" -f $sizeMb) -ForegroundColor Cyan
Write-Host ''

if ($failed.Count -gt 0) { exit 1 }
Write-Host '隔离演练通过：回滚链路在真实数据规模下可正常工作。' -ForegroundColor Green
