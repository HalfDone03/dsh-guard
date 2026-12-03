/**
 * dsh-guard bom-test —— 守护脚本必须是 UTF-8 with BOM。
 *
 * 为什么值得单独一条测试：
 * PowerShell 5.1 在 Windows 上按系统 ANSI（中文机器是 GBK）读取**没有** BOM 的 .ps1。
 * 脚本里全是中文，一旦 BOM 掉了，-WindowStyle Hidden 下所有中文输出变成乱码，
 * 插件的 FAULT_RE（靠中文关键词识别异常）直接失效 —— 而且不会有任何报错，
 * 只是"守护看起来正常但永远不报警"。
 *
 * 这个 BOM 在编辑过程中被工具链反复剥掉过（本次审计就掉了三次），
 * 所以必须由测试守住，而不是靠人记得。
 *
 * 运行：node scripts/bom-test.mjs
 */
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const SCRIPT = join(here, "dsh-guard.ps1");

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

console.log("dsh-guard bom-test");

const raw = readFileSync(SCRIPT);

check("dsh-guard.ps1 以 UTF-8 BOM 开头", () => {
	assert.equal(raw[0], 0xef, "缺少 BOM 第一个字节 0xEF（PS 5.1 会按 GBK 读取导致中文乱码）");
	assert.equal(raw[1], 0xbb, "缺少 BOM 第二个字节 0xBB");
	assert.equal(raw[2], 0xbf, "缺少 BOM 第三个字节 0xBF");
});

check("只有一个 BOM，不是双 BOM", () => {
	// 编辑工具链在"读入含 BOM 的文本再写回"时容易叠加出 EF BB BF EF BB BF。
	// 双 BOM 下 PS 会把第二个 BOM 当成正文，报 "The assignment expression is not valid"。
	assert.notEqual(raw[3], 0xef, "文件开头有双 BOM（EF BB BF EF …），PowerShell 会解析失败");
});

check("文件可按 UTF-8 正常解码", () => {
	const text = raw.toString("utf8");
	assert.ok(!text.includes("\uFFFD"), "含 U+FFFD，说明文件不是合法 UTF-8");
});

check("关键中文关键词在文件里以 UTF-8 存在", () => {
	const text = raw.toString("utf8");
	for (const kw of ["检测到故障", "没有任何健康快照", "恢复动作完成"]) {
		assert.ok(text.includes(kw), `缺少关键词「${kw}」，插件将无法识别该状态`);
	}
});

check("确定性 ASCII 标记存在（不依赖编码）", () => {
	const text = raw.toString("utf8");
	for (const marker of ["@@GUARD:RESTORE-BEGIN@@", "@@GUARD:RESTORE-END@@", "@@GUARD:NO-HEALTHY-SNAPSHOT@@"]) {
		assert.ok(text.includes(marker), `缺少标记 ${marker}`);
	}
});

check("不再有硬编码的 40 份隐式轮转", () => {
	const text = raw.toString("utf8");
	assert.ok(
		!/\$auto\.Count -gt 40/.test(text),
		"Snapshot 里仍有硬编码 40 份轮转，会绕过 Prune 安全闸门",
	);
});

console.log(`\n${passed} 项通过`);
