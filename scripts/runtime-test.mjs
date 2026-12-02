/**
 * dsh-guard runtime test —— 用真实 PowerShell 子进程验证 runAndReport 的行为：
 *   · 脚本 exit 0 但报告故障 → 记为 fault 并写摘要
 *   · 脚本非 0 退出 → 记为失败并带退出码
 *   · 并发调用 → 第二次直接跳过
 *   · 长时间无输出 → idle 超时杀掉
 *   · 超过硬超时 → timedOut 杀掉
 *   · Prune 模式 → 正确传 -BackupRoot 与保留策略参数
 *
 * 运行：node scripts/runtime-test.mjs
 */
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runAndReport } from "../index.js";

const home = mkdtempSync(join(tmpdir(), "dsh-guard-runtime-"));
process.env.DSH_HOME = home;

const ctx = {
	logger: { info() {}, warn() {}, error() {}, debug() {} },
	get: () => undefined,
	effect: (fn) => fn(),
};

/**
 * 生成一份测试配置。
 * @param {string} script 守护脚本路径
 * @param {Record<string, unknown>} extra 覆盖项
 * @returns {object} 配置
 */
function cfg(script, extra = {}) {
	return {
		guardScript: script,
		backupRoot: join(home, "backup"),
		timeoutMinutes: 10,
		idleTimeoutMinutes: 3,
		notifyOnError: true,
		notifyOnFault: true,
		...extra,
	};
}

/**
 * 写一个临时 PowerShell 脚本。
 * @param {string} name 文件名
 * @param {string} body 内容
 * @returns {string} 路径
 */
function ps(name, body) {
	const p = join(home, name);
	writeFileSync(p, body, "utf8");
	return p;
}

const statusPath = join(home, "logs", "dsh-guard-status.json");
const logPath = join(home, "logs", "dsh-guard.log");

/**
 * 读取状态文件。
 * @returns {any} 状态
 */
function status() {
	return JSON.parse(readFileSync(statusPath, "utf8"));
}

let passed = 0;
async function check(name, fn) {
	try {
		await fn();
		passed++;
		console.log(`  ✓ ${name}`);
	} catch (err) {
		console.error(`  ✗ ${name}: ${err.message}`);
		process.exitCode = 1;
	}
}

console.log("dsh-guard runtime");

await check("exit 0 但报告故障 → fault", async () => {
	const script = ps("fault.ps1", 'Write-Host "[ERR] 看门狗：检测到故障"\nWrite-Host "1 个会话文件损坏或截断"\nexit 0\n');
	await runAndReport(ctx, cfg(script), "Watch");
	const run = status().runs.Watch;
	assert.equal(run.ok, true);
	assert.equal(run.fault, true);
	assert.match(run.summary, /检测到故障/);
	assert.match(run.summary, /损坏或截断/);
	assert.equal(run.reason, "timer");
	assert.match(readFileSync(logPath, "utf8"), /Watch 完成但发现异常/);
});

await check("非 0 退出 → 失败并带退出码", async () => {
	const script = ps("fail.ps1", 'Write-Error "boom"\nexit 3\n');
	await runAndReport(ctx, cfg(script), "Verify");
	const run = status().runs.Verify;
	assert.equal(run.ok, false);
	assert.equal(run.code, 3);
	assert.match(readFileSync(logPath, "utf8"), /Verify 失败/);
});

await check("并发调用 → 第二次跳过", async () => {
	const script = ps("slow.ps1", 'Start-Sleep -Seconds 5\nWrite-Host "done"\nexit 0\n');
	const first = runAndReport(ctx, cfg(script, { timeoutMinutes: 1, idleTimeoutMinutes: 1 }), "Snapshot");
	await runAndReport(ctx, cfg(script), "Watch");
	assert.match(readFileSync(logPath, "utf8"), /Watch 跳过/);
	await first;
	const run = status().runs.Snapshot;
	assert.equal(run.ok, true);
});

await check("长时间无输出 → idle 超时", async () => {
	const script = ps("silent.ps1", 'Start-Sleep -Seconds 8\nexit 0\n');
	await runAndReport(ctx, cfg(script, { timeoutMinutes: 1, idleTimeoutMinutes: 0.05 }), "Watch");
	const run = status().runs.Watch;
	assert.equal(run.ok, false);
	assert.equal(run.idleTimedOut, true);
	assert.equal(run.timedOut, true);
});

await check("超过硬超时 → timedOut", async () => {
	const script = ps("silent2.ps1", 'Start-Sleep -Seconds 8\nexit 0\n');
	await runAndReport(ctx, cfg(script, { timeoutMinutes: 0.05, idleTimeoutMinutes: 1 }), "Verify");
	const run = status().runs.Verify;
	assert.equal(run.ok, false);
	assert.equal(run.timedOut, true);
	assert.equal(run.idleTimedOut, false);
});

await check("Prune 模式正确传 -BackupRoot 与保留策略参数", async () => {
	// 假脚本回显收到的参数；带 [ERR] 让 summary 记录参数值
	const script = ps("echo.ps1",
		'param([string]$Mode,[string]$BackupRoot,[int]$KeepAuto,[int]$KeepManual,[int]$OlderThanDays,[switch]$Auto)\n' +
		'Write-Host "[ERR] 会话异常 MODE=$Mode ROOT=$BackupRoot KA=$KeepAuto KM=$KeepManual OD=$OlderThanDays AUTO=$Auto"\n' +
		'exit 0\n');
	const root = join(home, "my-backup");
	await runAndReport(ctx, cfg(script, {
		backupRoot: root,
		keepAutoSnapshots: 7,
		keepManualSnapshots: 3,
		pruneOlderThanDays: 9,
	}), "Prune");
	const run = status().runs.Prune;
	assert.equal(run.ok, true);
	assert.equal(run.fault, true);
	assert.match(run.summary, /MODE=Prune/);
	assert.match(run.summary, /KA=7/);
	assert.match(run.summary, /KM=3/);
	assert.match(run.summary, /OD=9/);
	assert.ok(run.summary.includes(root), "应把 -BackupRoot 传给脚本");
});

// ---------- C3 回归：Verify 报「没有任何健康快照」必须算 fault ----------
// 旧 FAULT_RE 不含这句，导致"安全网已经消失"被记成 fault=false（本机实证 10+ 小时无人察觉）。
await check("Verify 报「没有任何健康快照」→ fault（C3）", async () => {
	const script = ps("no-snap.ps1",
		'Write-Host "2026-12-02 19:05:24 [ERR]   没有任何健康快照！立刻跑 -Mode Snapshot"\n' +
		'Write-Host "@@GUARD:NO-HEALTHY-SNAPSHOT@@"\n' +
		'exit 0\n');
	await runAndReport(ctx, cfg(script), "Verify");
	const run = status().runs.Verify;
	assert.equal(run.ok, true);
	assert.equal(run.fault, true, "必须识别为 fault，否则快照丢失无人知晓");
	assert.match(run.summary, /没有任何健康快照/);
});

// ---------- C3 回归：纯 ASCII 标记也要能识别（不依赖中文编码） ----------
await check("ASCII 标记 NO-HEALTHY-SNAPSHOT 单独也能触发 fault（C3）", async () => {
	const script = ps("ascii-marker.ps1", 'Write-Host "@@GUARD:NO-HEALTHY-SNAPSHOT@@"\nexit 0\n');
	await runAndReport(ctx, cfg(script), "Watch");
	const run = status().runs.Watch;
	assert.equal(run.fault, true, "ASCII 标记必须独立可用，中文乱码时仍要能报警");
});

// ---------- C2 回归：backupRoot 缺失要能被看见 ----------
await check("GUARD_BACKUP_ROOT_MISSING → fault（C2）", async () => {
	const script = ps("root-missing.ps1",
		'Write-Host "[ERR] GUARD_BACKUP_ROOT_MISSING 快照根目录不存在，已重建"\nexit 0\n');
	await runAndReport(ctx, cfg(script), "Snapshot");
	const run = status().runs.Snapshot;
	assert.equal(run.fault, true, "快照根目录消失必须报警");
});

// ---------- H1/H2 回归：被挡下的模式要补跑，不能静默丢弃 ----------
await check("并发挡下的模式会补跑（H2）", async () => {
	const slow = ps("slow2.ps1", 'Write-Host "done"\nStart-Sleep -Seconds 3\nexit 0\n');
	// 先占住 inflight
	const first = runAndReport(ctx, cfg(slow, { timeoutMinutes: 1 }), "Snapshot");
	// 立刻请求 Watch：此时 inflight 忙，应被排队
	await runAndReport(ctx, cfg(slow, { timeoutMinutes: 1 }), "Watch");
	await first;
	// 等补跑完成
	await new Promise((r) => setTimeout(r, 6000));
	const logText = readFileSync(logPath, "utf8");
	assert.match(logText, /Watch 跳过.*本轮结束后补跑/, "应记下已排队补跑");
	assert.match(logText, /Watch 补跑/, "应真的补跑了 Watch");
	assert.ok(status().runs.Watch, "补跑后应有 Watch 运行记录");
});

rmSync(home, { recursive: true, force: true });
console.log(`\n${passed} 项通过`);
