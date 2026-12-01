/**
 * dsh-guard prune-test —— 用真实 dsh-guard.ps1 验证快照清理逻辑与安全闸门。
 *
 * 运行：node scripts/prune-test.mjs
 */
import assert from "node:assert/strict";
import {
	existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync,
	rmSync, statSync, utimesSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const here = dirname(fileURLToPath(import.meta.url));
const SCRIPT = join(here, "dsh-guard.ps1");
const ZSTD_MAGIC = Buffer.from([0x28, 0xb5, 0x2f, 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);

/** 递归设置一个目录树里所有文件/目录的 mtime。 */
function setMtimeRecursive(dir, ms) {
	const at = new Date(ms);
	utimesSync(dir, at, at);
	for (const name of readdirSync(dir)) {
		const p = join(dir, name);
		if (statSync(p).isDirectory()) setMtimeRecursive(p, ms);
		else utimesSync(p, at, at);
	}
}

/** 造一份"健康"快照目录；mtime 设为 msAgo 之前。 */
function makeSnapshot(root, name, msAgo = 30 * 86400_000) {
	const dir = join(root, name);
	mkdirSync(join(dir, "profile"), { recursive: true });
	mkdirSync(join(dir, "sessions", "s-demo"), { recursive: true });
	writeFileSync(join(dir, "workspace.json"), "{}\n", "utf8");
	writeFileSync(join(dir, "profile", "package.json"), '{"name":"demo"}\n', "utf8");
	writeFileSync(join(dir, "sessions", "s-demo", "session.v4.jsonl.zstd"), ZSTD_MAGIC);
	// 放点内容，让"释放 MB > 0"可观测（每份约 20 KB）
	writeFileSync(join(dir, "sessions", "s-demo", "payload.bin"), Buffer.alloc(20 * 1024));
	setMtimeRecursive(dir, Date.now() - msAgo);
	return dir;
}

/** 调用 ps1 的 Prune 模式。 */
function runPs(args) {
	const r = spawnSync("powershell.exe", [
		"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
		"-File", SCRIPT,
		"-Mode", "Prune",
		"-BackupRoot", args.root,
		"-KeepAuto", String(args.keepAuto ?? 40),
		"-KeepManual", String(args.keepManual ?? 20),
		"-OlderThanDays", String(args.olderThanDays ?? 0),
		...((args.dryRun) ? ["-DryRun"] : []),
	], { encoding: "utf8", windowsHide: true });
	return { status: r.status, out: `${r.stdout ?? ""}\n${r.stderr ?? ""}` };
}

/** 统计自动 / 手动快照份数。 */
function counts(root) {
	const names = readdirSync(root, { withFileTypes: true }).filter((e) => e.isDirectory()).map((e) => e.name);
	return {
		auto: names.filter((n) => /^\d{8}-\d{6}$/.test(n)).length,
		manual: names.filter((n) => /^manual-/.test(n)).length,
		total: names.length,
	};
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

console.log("dsh-guard prune-test");

// ---------- 场景 1：50 自动 + 25 手动 → 收敛到 40 / 20 ----------
{
	const root = mkdtempSync(join(tmpdir(), "dsh-guard-prune-"));
	const HOUR = 3600_000;
	// mtime 从旧到新错开，保证排序可预测
	for (let i = 0; i < 50; i++) makeSnapshot(root, `20260101-${String(i).padStart(2, "0")}0000`, (100 - i) * HOUR);
	for (let i = 0; i < 25; i++) makeSnapshot(root, `manual-20260102-${String(i).padStart(2, "0")}0000`, (50 - i) * HOUR);

	check("清理前造出 50 自动 / 25 手动", () => {
		const c = counts(root);
		assert.equal(c.auto, 50);
		assert.equal(c.manual, 25);
	});
	const r = runPs({ root, keepAuto: 40, keepManual: 20 });
	check("-Mode Prune 正常退出", () => {
		assert.equal(r.status, 0, `exit=${r.status}\n${r.out}`);
	});
	check("收敛到 40 自动 / 20 手动", () => {
		const c = counts(root);
		assert.equal(c.auto, 40, `auto=${c.auto}`);
		assert.equal(c.manual, 20, `manual=${c.manual}`);
	});
	check("释放空间 > 0 且至少 1 份健康", () => {
		assert.match(r.out, /清理完成/);
		assert.match(r.out, /释放 [\d.]+ MB/);
		assert.ok(counts(root).total >= 1);
	});
	rmSync(root, { recursive: true, force: true });
}

// ---------- 场景 2：DryRun 不真删 ----------
{
	const root = mkdtempSync(join(tmpdir(), "dsh-guard-prune-dry-"));
	for (let i = 0; i < 10; i++) makeSnapshot(root, `20260101-00${String(i).padStart(2, "0")}00`, (100 - i) * 3600_000);
	const r = runPs({ root, keepAuto: 3, keepManual: 0, dryRun: true });
	check("DryRun：标记为将删除但不落盘", () => {
		assert.equal(r.status, 0);
		assert.match(r.out, /DryRun/);
		assert.equal(counts(root).auto, 10, "DryRun 不应真删");
	});
	rmSync(root, { recursive: true, force: true });
}

// ---------- 场景 3：pending-restore 存在时跳过 ----------
{
	const root = mkdtempSync(join(tmpdir(), "dsh-guard-prune-pending-"));
	for (let i = 0; i < 10; i++) makeSnapshot(root, `20260101-00${String(i).padStart(2, "0")}00`, (100 - i) * 3600_000);
	writeFileSync(join(root, "pending-restore.json"), "{}", "utf8");
	const r = runPs({ root, keepAuto: 3, keepManual: 0 });
	check("恢复在途：跳过清理并报错", () => {
		assert.equal(r.status, 2);
		assert.match(r.out, /pending-restore/);
		assert.equal(counts(root).auto, 10);
	});
	rmSync(root, { recursive: true, force: true });
}

// ---------- 场景 4：只剩 1 份健康时，安全闸门阻止删空 ----------
{
	const root = mkdtempSync(join(tmpdir(), "dsh-guard-prune-safe-"));
	makeSnapshot(root, "20260101-000000", 100 * 86400_000);
	const r = runPs({ root, keepAuto: 0, keepManual: 0, olderThanDays: 1 });
	check("安全闸门：不会删光最后一份健康快照", () => {
		assert.equal(r.status, 2);
		assert.match(r.out, /健康快照|跳过/);
		assert.equal(counts(root).total, 1);
	});
	rmSync(root, { recursive: true, force: true });
}

// ---------- 场景 5：按天数淘汰 ----------
{
	const root = mkdtempSync(join(tmpdir(), "dsh-guard-prune-days-"));
	const old = makeSnapshot(root, "20260101-000000", 100 * 86400_000);
	const fresh = makeSnapshot(root, "20260102-000000", 1 * 86400_000);
	const r = runPs({ root, keepAuto: 40, keepManual: 20, olderThanDays: 30 });
	check("-OlderThanDays 30 淘汰老快照、保留新快照", () => {
		assert.equal(r.status, 0, `exit=${r.status}\n${r.out}`);
		assert.equal(existsSync(old), false, "老快照应被删");
		assert.equal(existsSync(fresh), true, "新快照应保留");
	});
	rmSync(root, { recursive: true, force: true });
}

console.log(`\n${passed} 项通过`);
