# Changelog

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
