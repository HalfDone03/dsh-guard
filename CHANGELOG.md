# Changelog

## 1.3.4 (2026-12-03) — 性能、清理语义与遗留状态回收

处理 1.3.3 复审中列出的中低危问题。

### 性能
- **Verify 从 ~29 秒降到 ~2.4 秒（实测 12 倍）。**
  `Get-HealthySnapshots` 增加校验结果缓存（`<backupRoot>\.snapshot-cache.json`），
  以快照目录的 mtime 为失效键。快照写完后基本不再变化，没必要每 30 分钟重新解析
  全部 JSON、逐个打开上千个会话文件。缓存损坏或缺失时自动退回全量校验。
- **健康检查不再扫描快照根目录。** `backupRoot` 默认就在 `.dsh` 内部，
  它装着 `.dsh` 的完整副本；把它算进 `Test-DshHealth` 的文件统计既拖慢每 10 分钟的
  Watch，又会让备份里的健康文件稀释「0 字节占比」，真出事时更难触发阈值。

### 语义修正
- **Prune 因「恢复在途」跳过时不再记为失败。** 原来 `exit 2`，插件状态记 `ok=false`
  并弹错误提醒，用户看到"清理失败"，实际是"有意跳过"。现在 `exit 0` + WARN 日志。
  （"没有健康快照"仍是真问题，保持 `exit 2`。）

### 健壮性
- **启动时回收中断回滚遗留的备份暂存目录。** 回滚会把 `guard-backup` 先从 `.dsh`
  移出再放回；若进程在两步之间被杀，`.guard-backup.stash-*` 会永久留在主目录里（可达数 GB）。
  现在：`backupRoot` 不存在时自动搬回最新一份；已存在时只提示、绝不自动删除。
- **`readHeader` 只读文件头部窗口（256 KB）**，不再为了拿第一行 JSON 而解压整个会话文件
  （61 MB 的压缩文件能解出数百 MB）。窗口不足以解出完整帧时自动退回全量解压，正确性不变。
- `selftest.mjs` 补上汇总行，与其它测试脚本一致。

## 1.3.3 (2026-12-03) — 快照完整性与恢复优先级

1.3.2 之后的复审发现两个高危问题：都会导致「回滚报告成功，实际却丢数据」。

### 严重
- **不完整的快照会被判定为「健康」并可能被选来回滚。**
  `Test-Snapshot` 只检查快照自身是否自洽，从不与源数据比对；
  而 6 处 `robocopy` 调用完全没有检查 `$LASTEXITCODE`
  （robocopy 的 0-7 都不算失败，`>= 8` 才是有文件没复制过去）。
  实测：真实 `.dsh` 有 3 个会话、快照只有 1 个，仍输出 `[OK] ... 会话 1`。
  一旦被 `Get-BestSnapshot` 选中，回滚就是把缺失的会话永久删掉。
  修复：新增 `Invoke-Robocopy` 统一检查退出码；快照时额外核对
  「源会话数 vs 快照会话数」，任一不符即写 `INCOMPLETE.txt`，
  而 `Test-Snapshot` 见到该文件直接判不可用。
- **恢复时 `profiles` 被旧目录覆盖，快照恢复的 profile 作废。**
  `$coveredTop` 里写的是 `profile`（单数），真实目录却是 `profiles`（复数），
  于是它在「回迁旧数据」阶段被整棵拷回来，**覆盖**了快照刚写入的 profile。
  实测：快照里是 `{"marker":"SNAPSHOT"}`，回滚后变成 `{"marker":"BROKEN"}`。
  若 profile 本来损坏（正是本插件要修的场景），回滚会把坏文件放回去，
  随后 `pnpm install` 在坏清单上失败，插件全丢。
  修复：调整恢复顺序 —— 旧数据先铺底，快照最后覆盖，保证快照是最终权威
  （同时保留 node_modules 等非快照内容，不至于因缺 pnpm 就丢插件）。

### 测试
- `prune-test` 新增 2 个回归场景：带 `INCOMPLETE.txt` 的快照不被判健康；
  恢复后 profile / workspace 以快照为准。
- `bom-test` 增加「不是双 BOM」检查（编辑工具链读写含 BOM 文本时会叠加，PS 会解析失败）。
- 全量 46 项检查 + 隔离演练 11 项断言全绿。

## 1.3.2 (2026-12-03) — 回滚致命缺陷（隔离演练发现）

用隔离沙箱在真实数据规模（107 个会话 / 47 个顶层项 / 1.6 GB 备份）上跑完整回滚，
发现并修复三个会导致**备份彻底丢失**或**回滚直接崩溃**的问题。

### 严重
- **回滚会把整个快照目录搬走，导致历史快照全部丢失。**
  默认布局 `backupRoot = ~/.dsh/guard-backup` 就在 `.dsh` **内部**。
  `Move-Item $DshHome` 会把备份连同 `.dsh` 一起搬进 `.dsh.broken-*`，
  随后脚本在新的空 `.dsh` 下重建出空 `guard-backup` ——
  回滚"成功"，但所有历史快照困在 broken 目录里，`backupRoot` 指向空目录。
  等同于把唯一的救命数据弄丢。
  修复：搬走 `.dsh` **之前**先把备份移到同级暂存目录，搬完再放回；
  期间把日志与 pending 标记重定向到暂存路径，保证回滚过程本身可追踪。
- **`Get-HealthySnapshots` 返回值双层包装，回滚直接抛异常。**
  早先为规避"单元素数组被解包成标量"写成 `return ,$out`，
  而调用方普遍写 `@(Get-HealthySnapshots)`，于是 `$healthy[0]` 拿到的是
  整个内层数组而非第一个快照，`$healthy[0].Time.ToString(...)` 抛
  `Cannot find an overload for "ToString"`。**所有回滚路径当时都是不可用的。**
  修复：函数返回普通数组，调用方统一 `@()` 兜底。
- **`$backupTopName` 计算时机错误。** 该变量在"回迁"阶段才赋值，
  但"先移出备份"的步骤在更早执行，读到的是 `$null`，修复形同虚设。
  已把计算前置到 `Restore-FromSnapshot` 开头。

### 新增
- `-NoProcessControl` 开关：跳过 `Stop-Dsh` / `Start-DshAndVerify`。
  隔离演练和测试必须用它，否则在临时 `DshRoot` 上验证回滚
  仍会把正在运行的真实 DSH 全部杀掉。
- `$brokenPath` 改为跟随 `DshRoot` 父目录，而非写死 `$env:USERPROFILE`。
  否则 `-DshRoot` 指向别处时，`.dsh.broken-*` 会丢到用户主目录，
  和 `DshRoot` 分居两处，回迁逻辑随后找不到它。
- `scripts/rehearse-restore.ps1`：隔离回滚演练。
  复制真实 `.dsh` 到临时沙箱（**忠实复刻 `backupRoot` 在 `.dsh` 内部的生产布局**），
  构造带标记的目标快照，跑完整 `-Mode Restore -NoProcessControl -SkipInstall`，
  再逐项校验 11 个断言：流程退出码、workspace 内容回滚、旧树保留、
  凭据回迁、顶层项守恒、pending 清理、**备份未被搬走**、备份仍含快照、profile 恢复。
  `npm run rehearse` 运行。

### 关于"不放过空壳目录"
演练初期断言把 `.dsh.broken-*/guard-backup` 一律判为失败，
后来确认那是 `Move-Item` 之后重建日志时留下的**空壳**（0 字节、无快照）。
断言已改为只检查"是否有实际内容或快照被搬走"，避免误报掩盖真问题。

## 1.3.1 (2026-12-03) — 容量与进程控制调整

重启后实测确认 1.3.0 的修复全部生效（Verify 从 90–96 秒降到 9–12 秒、
错峰调度生效、同秒跳过消失、快照正常产出）。本轮处理实测暴露的新问题。

### 快照保留策略（重要）
- **默认份数下调：`keepAutoSnapshots` 40 → 12，`keepManualSnapshots` 20 → 6。**
  单份快照约等于 sessions 全量（实测 **270 MB/份**，其中 sessions 226 MB 已是 zstd
  压缩，无法再压小）。原默认 60 份上限 ≈ **15.8 GB**，且每天新增 3.2 GB，
  约 5 天就会填满；下调后约 4.9 GB，约 1 天滚动。
- 新增测试钉住这条约束：默认保留总占用超过 8 GB 会直接失败，
  防止将来有人把数字调回去而不自觉。

### 进程控制
- **`-Mode Auto` 不再注册计划任务**。它原本会调 `Install-GuardTasks` 装上
  `dsh-guard-watch` / `dsh-guard-snapshot`，而 Auto 多由 `launch.vbs` 在开机/崩溃
  恢复时触发 —— 一装计划任务就把"每 10 分钟弹 PowerShell 窗口"的老问题引回来，
  与插件"进程内调度"的核心定位直接冲突。改为只检测并提示遗留任务。
  纯命令行用户仍可显式 `-Mode Install`。
- `Stop-Dsh` 只对**有主窗口**的进程发 `CloseMainWindow`。Electron 的渲染/GPU/utility
  进程没有窗口，对它们调用无效且会干扰主进程退出流程；让主进程优雅退出即可带动子进程。
  残留进程仍按 `-Id` 精确强杀（不按名字杀，避免误伤）。
- 进程名候选补充 `DeepSeek-Harness`；`DeepSeekRuntime` 保留兼容。
  日志文案由「关闭 N 个 DeepSeekRuntime 进程」改为实际进程名「DeepSeek Harness」。

## 1.3.0 (2026-12-02) — 全功能漏洞修复

一轮针对"守护看起来正常但实际失效"的审计与修复。最核心的一条：**快照曾连续 10+ 小时
一份都没有，而插件状态显示 `Snapshot ok=true`**，没人收到任何告警。

### 严重

- **快照静默丢失且不可见**：`Write-Log` 在 `backupRoot` 不存在时会 `New-Item -Force`
  直接重建目录，于是目录被外部删掉后，下一轮照样"正常"跑完并 `exit 0`。
  现在目录缺失会打印 `GUARD_BACKUP_ROOT_MISSING` 并计入故障信号；
  Snapshot 模式增加**落盘后验证**（目录必须存在且非空，否则 `exit 4`）。
- **「没有任何健康快照」不算故障**：`FAULT_RE` 不含这句，导致安全网消失被记成
  `fault=false`。已补入，并额外加入确定性 ASCII 标记 `@@GUARD:NO-HEALTHY-SNAPSHOT@@`，
  中文输出乱码时仍能报警。
- **提醒功能从未生效**：`notifyNudge` 猜测 `ctx.get("nudge")` 后调 `.notify()` / `.push(payload)`。
  实测 dsh-nudge 2.3.7 既没有注册 cordis 服务（`ctx.get` 恒为 `undefined`），
  真实签名也是 `push(kind, detail)`，传对象会被 `config.kinds[kind] !== true` 挡掉。
  三个通知开关全是摆设。现在明确降级为写日志（「提醒（未送达桌面）」前缀），不再假装成功。
- **Snapshot 内硬编码 40 份轮转**：打完快照后直接 `Remove-Item`，绕过 Prune 的三道安全闸门，
  并让 `keepAutoSnapshots` 失效。轮转已删除，删除路径只剩 `-Mode Prune`。
- **回滚在应用未关闭时执行**：`Stop-Dsh | Out-Null` 丢弃返回值，关不掉也继续 `Move-Item`，
  此时 `pending-restore.json` 已写入，下次看门狗不再自动重试。

### 高

- **Watch / Verify 同秒碰撞后直接丢弃**：间隔都是 10 的倍数，每 30 分钟撞一次，
  被挡下的那轮就此消失，`nextRuns` 还显示一个永远不来的时间。现在改为**排队补跑**，
  四个定时器另加 0/20/40/60 秒错峰。
- **回滚识别依赖中文关键词**：编码一变就认不出"正在回滚"，3 分钟无输出即 `taskkill /T`
  砍掉正在搬数据的 robocopy。新增 ASCII 标记 `@@GUARD:RESTORE-BEGIN@@` / `@@GUARD:RESTORE-END@@`。
- **会话重挂参数名错误**：函数签名是 `-DshRoot`，调用传的是 `-Home`，
  `ErrorActionPreference=Stop` 下会在回滚第 6 步抛错中断。已修正并加 try/catch 不阻断回滚。
- **恢复白名单漏掉敏感状态**：只回迁 7 个硬编码项，`.env`、各第三方插件的登录态
  （`.workbuddy-*.json` 等）全留在 `.dsh.broken-*` 里。改为"快照未覆盖的项整体回迁"。
- **Verify 曾跑到 90-96 秒**（快照多时要逐份全量校验），逼近 3 分钟 idle 超时。
  `Get-HealthySnapshots` 增加 `-MaxScan`（默认只扫最近 60 份）。
- **从任意目录 `import()` 代码**：`schemasteryBases` 会遍历 `~/.dsh/profiles` 下每个子目录并
  执行解析到的模块。已收窄为只认确实装了 schemastery 的当前 profile。

### 中 / 低

- `launch.vbs` 用 `AppActivate` 判断"是否在跑" —— 那是切换前台的 API，会抢焦点，
  且按窗口标题匹配（`DeepSeekRuntime` 进程标题未必含 "DeepSeek Harness"）→ 误判后重复拉起。
  改用 `tasklist` 查询进程。
- 临时脚本固定写 `%TEMP%\dsh-guard-relink.js`，可被符号链接劫持、并发时互相覆盖。
  改为带 PID + 随机数的唯一文件名，用完即删。
- 日志注入：路径/异常信息里的换行和控制字符会被压成单行，避免伪造出假的 `[ERR]`/`[OK]` 行。
- 状态文件残留的 `*.tmp`（写入中途被强杀）在启动时清理。
- 删除 `index.js` 顶部残留的个人路径注释。
- 新增 `scripts/bom-test.mjs`：守住 `.ps1` 的 UTF-8 BOM —— PS 5.1 在中文系统上按 GBK
  读取无 BOM 文件，中文全乱码且不报错，故障感知会静默失效（本次审计中 BOM 被工具链剥掉过三次）。

### 测试

37 → 42 项。新增覆盖：Verify 报"无健康快照"→ fault、纯 ASCII 标记 → fault、
`GUARD_BACKUP_ROOT_MISSING` → fault、被挡下的模式会补跑、
Snapshot 不再隐式删除已有快照、Snapshot 落盘验证、BOM 与标记守护。

## 1.2.0 (2026-12-02) — 可发布化 + 快照清理

把插件从"本机自用"改造成"别人都能装"的自包含插件，并新增快照清理。

### 可发布化
- **脚本入包**：`dsh-guard.ps1` 复制进 `scripts/`，插件用 `import.meta.url` 定位，装插件即得脚本，不用手动放文件。
- **路径全可移植**：删除所有写死的个人路径；`backupRoot` 默认 `~/.dsh/guard-backup`；脚本的 node / 应用 exe 探测改为 PATH + 常见根 + 注册表，不再写死用户目录。
- **修复目录不一致 bug**：`runGuard` 现在始终把 `-BackupRoot` 传给脚本，插件与脚本目录一致。
- **发布元数据**：`package.json` 去掉 `private`，补 `repository`/`author`/`homepage`/`bugs`（仓库地址占位，提交前替换）、`engines.dsh >= 0.2.1-rc.2`、`publishConfig`。
- **launch.vbs**：按候选路径探测包内脚本，不再写死单一路径。
- 仓库 `git init`，发布文件内个人路径零残留。

### 快照清理 Prune
- 新增 `-Mode Prune`：自动快照保留最新 40 份、手动快照保留最新 20 份（可配置），可选按天数淘汰。
- **安全闸门**：恢复在途 / 删光健康快照 / 10 分钟内正在写的快照，任一触发就跳过清理。
- 支持 `-DryRun` 预演；删除失败逐条记 ERR 并继续。
- 插件新增 `pruneMinutes`（默认 720）、`keepAutoSnapshots`、`keepManualSnapshots`、`pruneOlderThanDays` 四个配置与定时调度。
- 状态文件新增 `runs.Prune` 记录。

## 1.1.0 (2026-12-02)

针对 2026-12-02 01:10 看门狗误判并强杀应用的事故做的加固与优化。

- **并发互斥**：同一时刻只允许一个守护脚本在跑，Watch / Verify 同时触发时后者直接跳过，
  避免两个 PowerShell 同时扫 `.dsh`、校验快照互相拖慢，回滚时打架。
- **双层超时**：新增 `idleTimeoutMinutes`（默认 3 分钟）。`timeoutMinutes` 是硬上限；
  长时间没有新输出判定为「卡住」并杀掉整个进程树（含 robocopy / node 等子进程，
  用 `taskkill /T` 收尾，不留孤儿）。识别到脚本进入回滚阶段后放宽硬超时并豁免 idle 判定，
  因为恢复要搬几十上百 MB、中间可能长时间安静。
- **故障感知**：脚本 `exit 0` 但报告异常（隔离会话、触发回滚、恢复完成）时，插件会把这一轮
  记为 **fault** 而非「成功」，并从输出里挑出 ERR/WARN 行生成摘要，写入状态文件并弹提醒。
  新增 `notifyOnFault` 开关，与 `notifyOnError` 区分。
- **待恢复标记识别**：检测 `<backupRoot>\pending-restore.json`（上次自动回滚没跑完、看门狗为
  避免反复杀应用已停止自动重试）。启动时若存在则弹提醒并给出手动 `-Mode Restore` 命令；
  状态文件里也记录 `pendingRestore`，一眼可见。新增 `backupRoot` 配置项（需与脚本 `-BackupRoot` 一致）。
- **状态心跳**：新增 `<DSH_HOME>/logs/dsh-guard-status.json`，记录插件版本、是否忙、哪个模式在跑、
  每个模式最近一次结果（ok / fault / ms / 退出码 / 是否超时 / 摘要）、下次运行时间、pendingRestore。
  原子写（tmp → rename），避免读到半截 JSON。
- **日志轮转**：插件日志超过 `logMaxBytes`（默认 2 MB）时轮转为 `dsh-guard.log.1`（只保留一代），
  避免长期运行无限增长。新增 `logMaxBytes` 配置项。
- **提醒冷却**：同类失败/异常提醒在 30 分钟内只发一次，避免每 10 分钟刷屏。
- **失败退避**：所有定时器回调统一包异常捕获，避免 unhandled rejection 影响宿主。
- 测试：`scripts/selftest.mjs`（配置/故障识别/摘要）、`scripts/smoke.mjs`（apply 接线/状态/轮转）、
  `scripts/runtime-test.mjs`（真实 PowerShell：并发跳过 / idle 超时 / 硬超时 / fault）。

## 1.0.0 (2026-11-23)

- 初始版本。
- 把快照（每 2 小时）、批量清零检测（每 10 分钟）、配置体检（每 30 分钟）从计划任务改成插件内调度。
- 用 `spawn + windowsHide` 调用 `dsh-guard.ps1`，消除 PowerShell 弹窗。
- 提供 `launch.vbs` 作为 DSH 崩溃后的无窗口拉起器。
- 移走开机自启的 `DSH Guard.lnk`（已备份在包内）。
