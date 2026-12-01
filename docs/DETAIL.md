# DSH 自救守护 · 细节

给 DSH 加一层运维安全网，全部逻辑在插件包自带的 `scripts/dsh-guard.ps1` 里，插件只负责定时调度。

## 它做什么

| 任务 | 默认间隔 | 作用 |
| --- | --- | --- |
| 快照 Snapshot | 每 2 小时 | 给 `.dsh` 状态打一份带完整性闸门的快照，存到 `backupRoot`（默认 `~/.dsh/guard-backup`） |
| 检测 Watch | 每 10 分钟 | 检测批量清零；会话文件坏了只隔离单个文件，不整树回滚、不杀应用 |
| 体检 Verify | 每 30 分钟 | 检查 `cordis.patch.yml` 大小、`package.json` 能否解析、配置是否完整 |
| 清理 Prune | 每 12 小时 | 按份数 + 可选按天数清理多余快照，带安全闸门 |

DSH 启动时延迟 10 秒先跑一次体检。

## 为什么不会弹窗

Windows 计划任务的运行身份是 `Interactive`，会在登录会话里创建真实可见的 PowerShell 窗口，`-WindowStyle Hidden` 只能把建好的窗口藏起来，任务栏还是会闪。

插件改用 Node `spawn` 的 `windowsHide: true`，直接告诉 Windows 不要创建控制台窗口，因此完全不弹窗。

## 运行保护

- **并发互斥**：同一时刻只跑一个守护脚本，Watch 与 Verify 同时触发时后者直接跳过。
- **双层超时**：硬超时（`timeoutMinutes`）+ 静默超时（`idleTimeoutMinutes`）。静默超时判定脚本卡死，用 `taskkill /T` 连子进程一起收掉；识别到脚本进入回滚后自动放宽并豁免。
- **故障感知**：脚本退出码为 0 但输出里出现「检测到故障 / 已隔离损坏会话 / 尝试自动回滚 / 恢复动作完成」时，这一轮记为 **fault**，写入状态文件并按 `notifyOnFault` 弹提醒。
- **待恢复标记**：脚本在回滚前写 `<backupRoot>\pending-restore.json`。若回滚因应用被强杀而中断，看门狗为避免反复杀应用已停止自动重试；插件识别到该标记后弹提醒并给出手动 `-Mode Restore` 命令。
- **日志轮转 + 提醒冷却**：插件日志超阈值轮转为 `.1`；同类提醒 30 分钟内只发一次。

## 快照清理（Prune）

按 `LastWriteTime` 倒序，自动快照（`^\d{8}-\d{6}$`）保留最新 `keepAutoSnapshots` 份，手动快照（`^manual-`）保留最新 `keepManualSnapshots` 份；`pruneOlderThanDays > 0` 时额外删除超过 N 天的。

**安全闸门**（任一触发就跳过，不删任何东西）：
1. `<backupRoot>\pending-restore.json` 存在（恢复在途）
2. 删除后将没有健康快照
3. 快照目录 mtime 在 10 分钟内（可能正在写）

删除失败会逐条记 ERR 并继续，不中断其余清理。

## 状态文件

`%DSH_HOME%\logs\dsh-guard-status.json`，每次运行后原子写回（tmp → rename）：

| 字段 | 含义 |
| --- | --- |
| `version` | 插件版本 |
| `busy` | 当前是否有脚本在跑，及是哪个模式、从何时开始 |
| `pendingRestore` | 是否存在「上次回滚未完成」标记 |
| `runs.<模式>` | 最近一次结果：ok / fault / 耗时 / 退出码 / 是否超时 / 摘要 |
| `nextRuns.<模式>` | 各模式的下次计划运行时间 |

## 路径可移植性

插件不写死任何用户目录：

- `guardScript` 默认由 `import.meta.url` 定位到包内 `scripts/dsh-guard.ps1`
- `backupRoot` 默认 `%USERPROFILE%\.dsh\guard-backup`
- 脚本的 DSH 目录从 `%USERPROFILE%\.dsh` 推导，可用 `-DshRoot` 覆盖
- node 从 PATH / 常见安装根探测，不写死用户目录
- 应用 exe 从运行进程 / `-AppPath` / 常见安装根 / 注册表探测

要自定义时，用插件设置的 `backupRoot` / `guardScript`，或脚本的 `-BackupRoot` / `-DshRoot` 参数。

## 配置

在「插件」页点本插件的齿轮可调整所有项。常用的：

- `enabled`：总开关
- `backupRoot` / `guardScript`：路径覆盖
- `snapshotMinutes` / `watchMinutes` / `verifyMinutes` / `pruneMinutes`：四个调度间隔
- `keepAutoSnapshots` / `keepManualSnapshots` / `pruneOlderThanDays`：清理策略
- `timeoutMinutes` / `idleTimeoutMinutes`：超时
- `notifyOnError` / `notifyOnFault`：提醒开关

## 日志

- 插件日志：`%DSH_HOME%\logs\dsh-guard.log`
- 脚本日志：`<backupRoot>\guard.log`

## 手动兜底

脚本可独立运行，不依赖插件。把下面的 `GUARD` 换成脚本实际路径：

```powershell
# 体检
powershell -ExecutionPolicy Bypass -File "GUARD\scripts\dsh-guard.ps1" -Mode Verify -BackupRoot "%USERPROFILE%\.dsh\guard-backup"

# 清理（DryRun 预演）
powershell -ExecutionPolicy Bypass -File "GUARD\scripts\dsh-guard.ps1" -Mode Prune -BackupRoot "%USERPROFILE%\.dsh\guard-backup" -DryRun

# 恢复（回滚没跑完时）
powershell -ExecutionPolicy Bypass -File "GUARD\scripts\dsh-guard.ps1" -Mode Restore -BackupRoot "%USERPROFILE%\.dsh\guard-backup"
```
