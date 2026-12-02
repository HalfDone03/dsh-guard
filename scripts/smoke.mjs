/**
 * dsh-guard smoke test —— 用假 cordis ctx 验证 apply() 的接线：
 *   · enabled=false 时不注册任何定时器
 *   · 正常启用时注册 1 个启动体检 + 4 个周期任务（Snapshot/Watch/Verify/Prune）
 *   · 状态文件写入 nextRuns / version / pendingRestore
 *   · 日志超过阈值自动轮转成 .1
 *   · 所有定时器都能被 ctx.effect 的 disposer 清掉（不留悬挂句柄）
 *
 * 运行：node scripts/smoke.mjs
 */
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { apply } from "../index.js";

/** 从 package.json 读版本：避免每次升版本都要改测试里的硬编码字符串。 */
const VERSION = JSON.parse(
	readFileSync(join(dirname(fileURLToPath(import.meta.url)), "..", "package.json"), "utf8"),
).version;

/**
 * 造一个最小 ctx：effect 立即执行工厂并把 disposer 收集起来。
 * @returns {{ ctx: object, effects: Array<{label: string, dispose: Function|null}>, logLines: string[] }}
 */
function fakeCtx() {
	const effects = [];
	const logLines = [];
	const ctx = {
		effect(fn, label) {
			const dispose = fn();
			effects.push({ label, dispose: typeof dispose === "function" ? dispose : null });
			return () => {
				try { dispose?.(); } catch { /* 清理失败无所谓 */ }
			};
		},
		logger: {
			info: (line) => logLines.push(String(line)),
			warn: (line) => logLines.push(String(line)),
			error: (line) => logLines.push(String(line)),
			debug: () => {},
		},
		get: () => undefined,
	};
	return { ctx, effects, logLines };
}

let passed = 0;
function check(name, fn) {
	try {
		fn();
		passed++;
		console.log(`  ✓ ${name}`);
	} catch (err) {
		console.error(`  ✗ ${name}: ${err.message}`);
		process.exitCode = 1;
	}
}

const home = mkdtempSync(join(tmpdir(), "dsh-guard-smoke-"));
process.env.DSH_HOME = home;
const statusPath = join(home, "logs", "dsh-guard-status.json");
const logPath = join(home, "logs", "dsh-guard.log");
const backupRoot = join(home, "backup");

/**
 * 读取状态文件。
 * @returns {any} 状态
 */
function status() {
	return JSON.parse(readFileSync(statusPath, "utf8"));
}

console.log("dsh-guard smoke");

check("enabled=false 不注册定时器", () => {
	const { ctx, effects } = fakeCtx();
	apply(ctx, { enabled: false });
	assert.equal(effects.length, 0);
});

check("正常启用注册 5 个定时器", () => {
	const { ctx, effects, logLines } = fakeCtx();
	apply(ctx, { guardScript: "C:\\definitely-missing\\dsh-guard.ps1", backupRoot });
	assert.equal(effects.length, 5);
	const labels = effects.map((e) => e.label).join(",");
	assert.match(labels, /startup verify/);
	assert.match(labels, /Snapshot/);
	assert.match(labels, /Watch/);
	assert.match(labels, /Verify/);
	assert.match(labels, /Prune/);
	assert.ok(logLines.some((l) => l.includes("守护已启动")), "应记录启动日志");
	for (const e of effects) e.dispose?.();
});

check("状态文件可读且含版本/下次运行", () => {
	assert.ok(existsSync(statusPath), "状态文件应存在");
	const s = status();
	assert.equal(s.version, VERSION);
	assert.ok(s.nextRuns.Watch, "应有 Watch 的下次运行时间");
	assert.ok(s.nextRuns.Snapshot, "应有 Snapshot 的下次运行时间");
	assert.ok(s.nextRuns.Verify, "应有 Verify 的下次运行时间");
	assert.ok(s.nextRuns.Prune, "应有 Prune 的下次运行时间");
	assert.equal(s.busy, null);
});

check("日志文件已写入启动行", () => {
	assert.ok(existsSync(logPath), "日志文件应存在");
	assert.match(readFileSync(logPath, "utf8"), new RegExp(`守护启动 v${VERSION.replace(/\./g, "\\.")}`));
});

check("pending-restore.json 会被识别", () => {
	mkdirSync(backupRoot, { recursive: true });
	writeFileSync(join(backupRoot, "pending-restore.json"), "{}", "utf8");
	const { ctx, effects } = fakeCtx();
	apply(ctx, { guardScript: "C:\\definitely-missing\\dsh-guard.ps1", backupRoot, runOnStart: false });
	for (const e of effects) e.dispose?.();
	assert.equal(status().pendingRestore, true);
});

check("日志超过阈值轮转成 .1", () => {
	writeFileSync(logPath, "x".repeat(300 * 1024), "utf8");
	const { ctx, effects } = fakeCtx();
	apply(ctx, { guardScript: "C:\\definitely-missing\\dsh-guard.ps1", backupRoot, runOnStart: false, logMaxBytes: 262144 });
	for (const e of effects) e.dispose?.();
	assert.ok(existsSync(`${logPath}.1`), "超限日志应轮转成 .1");
	assert.ok(readFileSync(logPath, "utf8").includes("守护启动"), "新日志应重新开始写");
});

rmSync(home, { recursive: true, force: true });
console.log(`\n${passed} 项通过`);
