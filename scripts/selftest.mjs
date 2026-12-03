/**
 * dsh-guard selftest —— 纯 node 下验证配置校验、输出解读与状态工具，不依赖 DSH 宿主。
 * 运行：node scripts/selftest.mjs
 */
import assert from "node:assert/strict";
import { homedir } from "node:os";
import { join } from "node:path";
import { hasFault, normalizeConfig, summarize } from "../index.js";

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

console.log("dsh-guard selftest");

check("默认值正确", () => {
	const c = normalizeConfig({});
	assert.equal(c.enabled, true);
	assert.equal(c.snapshotMinutes, 120);
	assert.equal(c.watchMinutes, 10);
	assert.equal(c.verifyMinutes, 30);
	assert.equal(c.timeoutMinutes, 10);
	assert.equal(c.idleTimeoutMinutes, 3);
	assert.equal(c.logMaxBytes, 2 * 1024 * 1024);
	assert.equal(c.backupRoot, join(homedir(), ".dsh", "guard-backup"));
	assert.ok(c.guardScript.endsWith(join("scripts", "dsh-guard.ps1")), "默认脚本应指向包内 ps1");
	assert.equal(c.pruneMinutes, 720);
	assert.equal(c.keepAutoSnapshots, 12);
	assert.equal(c.keepManualSnapshots, 6);
	assert.equal(c.pruneOlderThanDays, 0);
	assert.equal(c.runOnStart, true);
	assert.equal(c.notifyOnError, true);
	assert.equal(c.notifyOnFault, true);
});

check("保留策略不会让备份无限膨胀", () => {
	// 单份快照约等于 sessions 全量（本机实测 270 MB，且 sessions 已是 zstd，
	// 没有可再压缩的空间）。默认份数直接决定长期磁盘占用，所以在这里钉死上限：
	// 40+20 份 ≈ 15.8 GB，对普通机器太重；12+6 份 ≈ 4.9 GB 更合理。
	const c = normalizeConfig({});
	const SLOT_MB = 270;
	const totalMb = (c.keepAutoSnapshots + c.keepManualSnapshots) * SLOT_MB;
	assert.ok(
		totalMb <= 8 * 1024,
		`默认保留 ${c.keepAutoSnapshots}+${c.keepManualSnapshots} 份约 ${(totalMb / 1024).toFixed(1)} GB，超过 8 GB 上限`,
	);
});

check("用户覆盖生效", () => {
	const c = normalizeConfig({ watchMinutes: 15, enabled: false });
	assert.equal(c.watchMinutes, 15);
	assert.equal(c.enabled, false);
	assert.equal(c.snapshotMinutes, 120); // 没给的走默认
});

check("数字越界被拒", () => {
	assert.throws(() => normalizeConfig({ watchMinutes: 0 }), /watchMinutes/);
	assert.throws(() => normalizeConfig({ snapshotMinutes: 1000 }), /snapshotMinutes/);
	assert.throws(() => normalizeConfig({ idleTimeoutMinutes: 0 }), /idleTimeoutMinutes/);
	assert.throws(() => normalizeConfig({ idleTimeoutMinutes: 60 }), /idleTimeoutMinutes/);
	assert.throws(() => normalizeConfig({ logMaxBytes: 1024 }), /logMaxBytes/);
	assert.throws(() => normalizeConfig({ logMaxBytes: 999999999 }), /logMaxBytes/);
	assert.throws(() => normalizeConfig({ pruneMinutes: 10 }), /pruneMinutes/);
	assert.throws(() => normalizeConfig({ pruneMinutes: 2000 }), /pruneMinutes/);
	assert.throws(() => normalizeConfig({ keepAutoSnapshots: 0 }), /keepAutoSnapshots/);
	assert.throws(() => normalizeConfig({ keepManualSnapshots: -1 }), /keepManualSnapshots/);
	assert.throws(() => normalizeConfig({ pruneOlderThanDays: 400 }), /pruneOlderThanDays/);
});

check("类型错误被拒", () => {
	assert.throws(() => normalizeConfig({ enabled: "yes" }), /enabled/);
	assert.throws(() => normalizeConfig({ guardScript: 123 }), /guardScript/);
	assert.throws(() => normalizeConfig({ backupRoot: 123 }), /backupRoot/);
	assert.throws(() => normalizeConfig({ notifyOnFault: 1 }), /notifyOnFault/);
});

check("非对象配置被拒", () => {
	assert.throws(() => normalizeConfig("oops"), /config 必须是对象/);
});

check("健康输出不误报故障", () => {
	const ok = "\n====================================================================\n  DSH 守护脚本  模式=Watch\n====================================================================\n2026-12-02 01:41:43 [INFO] DSH_HOME = C:\\Users\\tester\\.dsh\n";
	assert.equal(hasFault(ok), false);
	assert.equal(hasFault(""), false);
	assert.equal(hasFault(undefined), false);
});

check("故障输出能被识别", () => {
	assert.equal(hasFault("[ERR] 看门狗：检测到故障"), true);
	assert.equal(hasFault("[WARN] 已隔离损坏会话：C:\\x\\session.v4.jsonl.zstd"), true);
	assert.equal(hasFault("2026-12-02 01:10:03 [INFO]   尝试自动回滚到：manual-20261113-002113"), true);
	assert.equal(hasFault("1 个会话文件损坏或截断"), true);
});

check("摘要优先取 ERR/WARN 行", () => {
	const out = [
		"  DSH 守护脚本  模式=Watch",
		"2026-12-02 01:06:03 [ERR] 看门狗：检测到故障",
		"2026-12-02 01:06:05 [ERR]   1 个会话文件损坏或截断",
		"2026-12-02 01:10:04 [INFO] 关闭 8 个 DeepSeekRuntime 进程",
	].join("\n");
	const s = summarize(out, 6);
	assert.match(s, /检测到故障/);
	assert.match(s, /损坏或截断/);
	assert.ok(!s.includes("DSH 守护脚本"), "不应把标题算进摘要");
	assert.ok(s.length <= 800);
});

check("摘要长度受限", () => {
	const long = Array.from({ length: 50 }, (_, i) => `[ERR] 第 ${i} 行错误`).join("\n");
	assert.ok(summarize(long, 6).length <= 800);
});

// 与其它测试脚本保持一致：没有汇总行时，npm test 的输出里看不出它到底跑了几项
console.log(`\n${passed} 项通过`);
