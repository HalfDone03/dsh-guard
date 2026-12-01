# dsh-guard · DSH 自救守护

给 DSH 加一层**运维安全网**：定时给 `.dsh` 状态打快照、检测批量清零、体检配置完整性、清理多余快照。全程不弹 PowerShell 窗口。

## 它解决什么

- **Windows 计划任务每 10 分钟弹一次 PowerShell 窗口**：改用插件内调度 + `spawn({ windowsHide: true })`，从根上不创建控制台。
- **`.dsh` 状态损坏后无从恢复**：定时打带完整性闸门的快照，坏了自动回滚。
- **看门狗误判就把应用杀掉**：会话文件损坏只隔离单个文件，不整树回滚、不杀应用；回滚前留当前状态快照。
- **脚本报了异常却被当成成功**：识别 `exit 0` 但输出异常信号的情况，记为 fault 并提醒。
- **快照越积越多占空间**：周期性 Prune，按份数 + 可选按天数清理，带安全闸门。

## 安装

### 方式 A：DSH 插件市场（推荐）

插件市场里搜 `dsh-guard`，点安装，重启 DSH 即可。

### 方式 B：Git 源安装

在 DSH 里执行（把地址换成你的仓库）：

```
dsh plugin --profile desktop add github:YOUR_USERNAME/dsh-guard
```

或在插件市场 → Discover → Index sources 添加你的仓库 `index.json`。

### 方式 C：本地目录链接（开发用）

```powershell
# 在 DSH 的 desktop profile 里链接到本目录
dsh plugin --profile desktop add link:E:/path/to/dsh-guard
```

装完**重启 DSH** 生效。

## 它自带什么

插件包内 `scripts/dsh-guard.ps1` 是完整的守护脚本，**不用你另外放文件**。所有路径都是可移植的默认值，不写死任何用户目录。

| 任务 | 默认间隔 | 模式 |
| --- | --- | --- |
| 快照 | 每 2 小时 | `-Mode Snapshot` |
| 批量清零检测 | 每 10 分钟 | `-Mode Watch` |
| 配置体检 | 每 30 分钟 | `-Mode Verify` |
| 清理多余快照 | 每 12 小时 | `-Mode Prune` |
| 启动时体检 | 启动后 10 秒 | `-Mode Verify` |

## 默认路径

| 项 | 默认值 | 说明 |
| --- | --- | --- |
| 快照根目录 `backupRoot` | `~/.dsh/guard-backup` | 快照、日志、pending-restore.json 都在这里 |
| 守护脚本 `guardScript` | 包内 `scripts/dsh-guard.ps1` | 一般不用改 |
| DSH 数据目录 | `%USERPROFILE%\.dsh` | 脚本自动推导，可用 `-DshRoot` 覆盖 |

想改路径？在插件设置里改 `backupRoot` / `guardScript`，或在 profile 覆盖层按 id 覆盖：

```yaml
- id: guard
  config:
    backupRoot: 'D:\我的备份\dsh'
```

## 清理策略（Prune）

| 配置 | 默认 | 说明 |
| --- | --- | --- |
| `pruneMinutes` | 720 | 清理间隔（分钟） |
| `keepAutoSnapshots` | 40 | 保留最新多少份自动快照（每 2 小时一份，约 3.3 天） |
| `keepManualSnapshots` | 20 | 保留最新多少份手动/故障现场快照；0 = 全删 |
| `pruneOlderThanDays` | 0 | 额外删除超过 N 天的快照；0 = 不按天淘汰 |

**安全闸门**（任一触发就跳过清理，绝不误删）：
- 恢复在途（`pending-restore.json` 存在）
- 删除后会没有健康快照
- 快照 mtime 在 10 分钟内（可能正在写）

想预演清理而不真的删，手动跑：

```powershell
powershell -ExecutionPolicy Bypass -File "路径\scripts\dsh-guard.ps1" -Mode Prune -BackupRoot "路径\guard-backup" -DryRun
```

## 状态与日志

- 状态：`%DSH_HOME%\logs\dsh-guard-status.json`
  记录版本、是否忙、每个模式最近一次结果（ok / fault / 耗时 / 退出码 / 摘要）、下次运行时间、pendingRestore。
- 日志：`%DSH_HOME%\logs\dsh-guard.log`（超过 2 MB 自动轮转为 `.1`）
- 脚本日志：`<backupRoot>\guard.log`

## 依赖

- Windows（脚本依赖 PowerShell）
- DSH >= 0.2.1-rc.2
- 可选：`dsh-nudge`（失败/异常时弹桌面卡片提醒；没装也只写日志）

## 手动兜底

脚本可独立运行，不依赖插件：

```powershell
# 体检
powershell -ExecutionPolicy Bypass -File "scripts\dsh-guard.ps1" -Mode Verify -BackupRoot "%USERPROFILE%\.dsh\guard-backup"

# 恢复（回滚没跑完时）
powershell -ExecutionPolicy Bypass -File "scripts\dsh-guard.ps1" -Mode Restore -BackupRoot "%USERPROFILE%\.dsh\guard-backup"
```

## 发布前检查清单（维护者）

本仓库路径均为占位符，发布前请替换：

1. `package.json`：`author`、`repository.url`、`homepage`、`bugs.url` 中的 `YOUR_USERNAME` / `YOUR_NAME`
2. 确认 `npm pack` 产物含 `scripts/dsh-guard.ps1`
3. `dsh plugin --profile desktop add github:<你的用户名>/dsh-guard` 实测安装

## 回退

在插件管理器禁用/卸载本插件即可。脚本和快照目录保留，不会自动删除。
