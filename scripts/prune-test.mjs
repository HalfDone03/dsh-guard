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

/** 调用 ps1 的 Snapshot 模式（用临时 DshRoot，避免碰真实 .dsh）。 */
function runSnapshot(root, dshRoot) {
	const r = spawnSync("powershell.exe", [
		"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
		"-File", SCRIPT,
		"-Mode", "Snapshot",
		"-BackupRoot", root,
		"-DshRoot", dshRoot,
	], { encoding: "utf8", windowsHide: true });
	return { status: r.status, out: `${r.stdout ?? ""}\n${r.stderr ?? ""}` };
}

/** 调用 ps1 的 Restore 模式（隔离：不动真实进程、不装依赖）。 */
function runRestore(root, dshRoot) {
	const r = spawnSync("powershell.exe", [
		"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
		"-File", SCRIPT,
		"-Mode", "Restore",
		"-BackupRoot", root,
		"-DshRoot", dshRoot,
		"-NoProcessControl", "-NoRestart", "-SkipInstall",
	], { encoding: "utf8", windowsHide: true });
	return { status: r.status, out: `${r.stdout ?? ""}\n${r.stderr ?? ""}` };
}

/** 调用 ps1 的 Verify 模式。 */
function runVerify(root, dshRoot) {
	const r = spawnSync("powershell.exe", [
		"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
		"-File", SCRIPT,
		"-Mode", "Verify",
		"-BackupRoot", root,
		"-DshRoot", dshRoot,
	], { encoding: "utf8", windowsHide: true });
	return { status: r.status, out: `${r.stdout ?? ""}\n${r.stderr ?? ""}` };
}

/** 造一个最小可用的 .dsh。 */
function makeDsh(marker) {
	const dsh = mkdtempSync(join(tmpdir(), "dsh-guard-fake-dsh-"));
	mkdirSync(join(dsh, "storages"), { recursive: true });
	mkdirSync(join(dsh, "sessions", "s1"), { recursive: true });
	mkdirSync(join(dsh, "profiles", "desktop"), { recursive: true });
	writeFileSync(join(dsh, "storages", "workspace.json"), JSON.stringify({ marker }) + "\n", "utf8");
	writeFileSync(join(dsh, "profiles", "desktop", "package.json"), JSON.stringify({ marker }) + "\n", "utf8");
	writeFileSync(join(dsh, "sessions", "s1", "session.v4.jsonl.zstd"), ZSTD_MAGIC);
	return dsh;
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
	check("恢复在途：跳过清理但不记为失败（保护而非错误）", () => {
		// 退出码必须是 0：恢复在途时跳过清理是预期行为，
		// 非 0 会让插件把它记成失败并弹错误提醒。
		assert.equal(r.status, 0, `exit=${r.status}\n${r.out}`);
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

// ---------- 场景 6：Snapshot 模式不再隐式删快照（C4 回归） ----------
// 旧实现 New-DshSnapshot 尾部硬编码"自动快照留 40 份"直接 Remove-Item，
// 绕过 Prune 的三道安全闸门，且让 keepAutoSnapshots 形同虚设。
{
	const root = mkdtempSync(join(tmpdir(), "dsh-guard-snap-norotate-"));
	const dsh = mkdtempSync(join(tmpdir(), "dsh-guard-snap-dsh-"));
	// 造一个最小 .dsh，让 Snapshot 能通过 Test-Snapshot
	mkdirSync(join(dsh, "storages"), { recursive: true });
	mkdirSync(join(dsh, "sessions", "s1"), { recursive: true });
	mkdirSync(join(dsh, "profiles", "desktop"), { recursive: true });
	writeFileSync(join(dsh, "storages", "workspace.json"), "{}\n", "utf8");
	writeFileSync(join(dsh, "profiles", "desktop", "package.json"), '{"name":"p"}\n', "utf8");
	writeFileSync(join(dsh, "sessions", "s1", "session.v4.jsonl.zstd"), ZSTD_MAGIC);

	// 预置 45 份"旧自动快照"（都够老，不会被 Prune 的 10 分钟闸门挡住）
	const HOUR = 3600_000;
	for (let i = 0; i < 45; i++) makeSnapshot(root, `20260101-${String(i).padStart(2, "0")}0000`, (100 - i) * HOUR);
	const before = counts(root).total;

	const r = runSnapshot(root, dsh);
	check("Snapshot 模式正常退出（C4）", () => {
		assert.equal(r.status, 0, `exit=${r.status}\n${r.out}`);
	});
	check("Snapshot 不再隐式删除已有快照（C4）：45 → 46，一份不少", () => {
		const after = counts(root).total;
		assert.equal(after, before + 1, `应只新增自己那一份，实际 ${before} → ${after}`);
		assert.ok(after > 40, "不应用 40 份硬上限砍掉");
	});
	rmSync(root, { recursive: true, force: true });
	rmSync(dsh, { recursive: true, force: true });
}

// ---------- 场景 7：Snapshot 落盘后验证（C2 回归） ----------
{
	const root = mkdtempSync(join(tmpdir(), "dsh-guard-snap-verify-"));
	const dsh = mkdtempSync(join(tmpdir(), "dsh-guard-snap-verify-dsh-"));
	mkdirSync(join(dsh, "storages"), { recursive: true });
	mkdirSync(join(dsh, "sessions", "s1"), { recursive: true });
	mkdirSync(join(dsh, "profiles", "desktop"), { recursive: true });
	writeFileSync(join(dsh, "storages", "workspace.json"), "{}\n", "utf8");
	writeFileSync(join(dsh, "profiles", "desktop", "package.json"), '{"name":"p"}\n', "utf8");
	writeFileSync(join(dsh, "sessions", "s1", "session.v4.jsonl.zstd"), ZSTD_MAGIC);

	const r = runSnapshot(root, dsh);
	check("Snapshot 输出 @@GUARD:SNAPSHOT-OK@@ 标记（C2）", () => {
		assert.match(r.out, /@@GUARD:SNAPSHOT-OK@@/);
	});
	check("确实落盘了一份非空快照（C2）", () => {
		const dirs = readdirSync(root, { withFileTypes: true }).filter((e) => e.isDirectory());
		assert.ok(dirs.length >= 1, "应有快照目录");
		const d = join(root, dirs[0].name);
		const size = readdirSync(d).length;
		assert.ok(size > 0, "快照目录不应为空");
	});
	rmSync(root, { recursive: true, force: true });
	rmSync(dsh, { recursive: true, force: true });
}

// ---------- 场景 8：带 INCOMPLETE.txt 的快照绝不能被当成健康快照（回归） ----------
// robocopy 中途失败会缺文件，但快照自身看着自洽。若判为健康，可能被选来回滚 → 丢数据。
{
	const root = mkdtempSync(join(tmpdir(), "dsh-guard-incomplete-"));
	const dsh = makeDsh("ok");
	const good = makeSnapshot(root, "20260101-000000", 3600_000);
	const bad = makeSnapshot(root, "20260102-000000", 3600_000);
	writeFileSync(join(bad, "INCOMPLETE.txt"), "robocopy sessions 失败（exit 8）\n", "utf8");

	const r = runVerify(root, dsh);
	check("不完整快照不被判为健康（回归）", () => {
		assert.ok(r.out.includes("20260101-000000"), "健康快照应被列出");
		assert.ok(!r.out.includes("20260102-000000"), "带 INCOMPLETE.txt 的快照不应被列出");
	});
	rmSync(root, { recursive: true, force: true });
	rmSync(dsh, { recursive: true, force: true });
}

// ---------- 场景 9：恢复后 profile 以快照为准（回归） ----------
// profiles 不在 coveredTop 里，会从旧目录整棵回迁；若快照先写、回迁后写，
// 刚恢复的 profile 会被旧值覆盖回去（实测：快照 SNAPSHOT → 回滚后 BROKEN）。
{
	const dsh = makeDsh("BROKEN");
	const root = join(dsh, "guard-backup");
	const snap = join(root, "20260101-000000");
	mkdirSync(join(snap, "profile"), { recursive: true });
	mkdirSync(join(snap, "sessions", "s1"), { recursive: true });
	writeFileSync(join(snap, "workspace.json"), JSON.stringify({ marker: "SNAPSHOT" }) + "\n", "utf8");
	writeFileSync(join(snap, "profile", "package.json"), JSON.stringify({ marker: "SNAPSHOT" }) + "\n", "utf8");
	writeFileSync(join(snap, "sessions", "s1", "session.v4.jsonl.zstd"), ZSTD_MAGIC);

	const r = runRestore(root, dsh);
	check("恢复后 profile 以快照为准，不被旧目录覆盖（回归）", () => {
		assert.equal(r.status, 0, `exit=${r.status}\n${r.out}`);
		const profile = JSON.parse(readFileSync(join(dsh, "profiles", "desktop", "package.json"), "utf8"));
		assert.equal(profile.marker, "SNAPSHOT", "profile 被旧目录覆盖了");
		const ws = JSON.parse(readFileSync(join(dsh, "storages", "workspace.json"), "utf8"));
		assert.equal(ws.marker, "SNAPSHOT", "workspace.json 应为快照内容");
	});
	rmSync(dsh, { recursive: true, force: true });
}

console.log(`\n${passed} 项通过`);
