/**
 * dsh-guard — DSH 自救守护插件（Host 侧）。
 *
 * 把原本靠 Windows 计划任务跑的三件事搬到 DSH 进程内定时调度：
 *   · 每 2 小时快照 .dsh 状态
 *   · 每 10 分钟检测批量清零
 *   · 每 30 分钟体检配置完整性
 *
 * 为什么改成插件：计划任务的 LogonType=Interactive 会在用户会话里创建真实可见的
 * PowerShell 窗口，`-WindowStyle Hidden` 挡不住（窗口已创建，只是藏起来）。
 * 插件跑在 DSH 进程里，用 spawn + windowsHide 调用，完全不创建控制台。
 *
 * 设计取舍：插件**不重写**快照/恢复逻辑，只做调度。真正的活由包内自带的
 * `scripts/dsh-guard.ps1` 干 —— -Mode Snapshot / Watch / Verify / Prune
 * 四条分支都有对应测试，复用比重写安全。
 *
 * 已知边界：插件随 DSH 进程存活。DSH 崩了插件也停，所以「崩了之后把 DSH 拉起来」
 * 这件事仍需外部机制（见包内 launch.vbs）。
 *
 * @module dsh-guard
 */

import { spawn } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

/** cordis 实例标识。 */
export const name = "guard";

/** 插件版本，会写进状态文件，便于事后排查。 */
export const version = "1.3.3";

/**
 * 定位包内自带的 dsh-guard.ps1。
 * 插件可能通过软链接安装，Node 的 ESM 会把 import.meta.url 解析到真实路径，
 * 所以直接拼 scripts/dsh-guard.ps1 即可；找不到时 runGuard 会给出清晰报错。
 * @returns {string} 脚本绝对路径
 */
function bundledScript() {
	return join(dirname(fileURLToPath(import.meta.url)), "scripts", "dsh-guard.ps1");
}

/**
 * 插件默认配置。与 cordis.patch.yml 里的值保持一致；
 * 用户覆盖层按 id 覆盖时，缺的字段用这里的默认值补齐。
 * 所有路径均为可移植默认值，不写死任何用户目录。
 */
const DEFAULTS = {
	enabled: true,
	guardScript: bundledScript(),
	backupRoot: join(homedir(), ".dsh", "guard-backup"),
	snapshotMinutes: 120,
	watchMinutes: 10,
	verifyMinutes: 30,
	pruneMinutes: 720,
	runOnStart: true,
	timeoutMinutes: 10,
	idleTimeoutMinutes: 3,
	logMaxBytes: 2 * 1024 * 1024,
	notifyOnError: true,
	notifyOnFault: true,
	// 保留份数按"实际占用"定，不按"天"定：单份快照约等于 sessions 全量
	// （本机实测 270 MB/份，其中 sessions 226 MB 已是 zstd 压缩，没法再压）。
	// 40 份 = 10.5 GB，加手动 20 份共 15.8 GB —— 对普通机器太重。
	// 12 份 ≈ 1 天（每 2 小时一份）+ 6 份手动现场 ≈ 4.9 GB，更合理。
	keepAutoSnapshots: 12,
	keepManualSnapshots: 6,
	pruneOlderThanDays: 0,
};

// ---------------------------------------------------------------- 配置校验

/**
 * 取一个数字字段并校验区间。
 * @param {Record<string, unknown>} input 用户配置
 * @param {string} key 字段名
 * @param {number} min 下限（含）
 * @param {number} max 上限（含）
 * @param {number} fallback 缺省值
 * @returns {number} 合法值
 */
function pickNumber(input, key, min, max, fallback) {
	const raw = input[key];
	if (raw === undefined || raw === null) return fallback;
	const n = Number(raw);
	if (!Number.isFinite(n) || n < min || n > max) {
		throw new RangeError(`dsh-guard: ${key} 必须是 ${min}–${max} 之间的数字，收到 ${JSON.stringify(raw)}`);
	}
	return n;
}

/**
 * 取一个布尔字段。
 * @param {Record<string, unknown>} input 用户配置
 * @param {string} key 字段名
 * @param {boolean} fallback 缺省值
 * @returns {boolean} 合法值
 */
function pickBoolean(input, key, fallback) {
	const raw = input[key];
	if (raw === undefined || raw === null) return fallback;
	if (typeof raw !== "boolean") {
		throw new TypeError(`dsh-guard: ${key} 必须是布尔值，收到 ${JSON.stringify(raw)}`);
	}
	return raw;
}

/**
 * 取一个字符串字段（允许空串，表示「用内置默认」）。
 * @param {Record<string, unknown>} input 用户配置
 * @param {string} key 字段名
 * @param {string} fallback 缺省值
 * @returns {string} 合法值
 */
function pickString(input, key, fallback) {
	const raw = input[key];
	if (raw === undefined || raw === null) return fallback;
	if (typeof raw !== "string") {
		throw new TypeError(`dsh-guard: ${key} 必须是字符串，收到 ${JSON.stringify(raw)}`);
	}
	return raw;
}

/**
 * 合并并校验配置；非法值抛错（cordis 会把它变成启动期 ValidationError）。
 * @param {unknown} raw 部署配置
 * @returns {typeof DEFAULTS} 完整配置
 */
export function normalizeConfig(raw) {
	if (raw !== undefined && raw !== null && typeof raw !== "object") {
		throw new TypeError("dsh-guard: config 必须是对象");
	}
	const input = raw ?? {};
	return {
		enabled: pickBoolean(input, "enabled", DEFAULTS.enabled),
		guardScript: pickString(input, "guardScript", DEFAULTS.guardScript),
		backupRoot: pickString(input, "backupRoot", DEFAULTS.backupRoot),
		snapshotMinutes: pickNumber(input, "snapshotMinutes", 30, 720, DEFAULTS.snapshotMinutes),
		watchMinutes: pickNumber(input, "watchMinutes", 5, 60, DEFAULTS.watchMinutes),
		verifyMinutes: pickNumber(input, "verifyMinutes", 10, 240, DEFAULTS.verifyMinutes),
		pruneMinutes: pickNumber(input, "pruneMinutes", 30, 1440, DEFAULTS.pruneMinutes),
		runOnStart: pickBoolean(input, "runOnStart", DEFAULTS.runOnStart),
		timeoutMinutes: pickNumber(input, "timeoutMinutes", 1, 60, DEFAULTS.timeoutMinutes),
		idleTimeoutMinutes: pickNumber(input, "idleTimeoutMinutes", 1, 30, DEFAULTS.idleTimeoutMinutes),
		logMaxBytes: pickNumber(input, "logMaxBytes", 262144, 67108864, DEFAULTS.logMaxBytes),
		notifyOnError: pickBoolean(input, "notifyOnError", DEFAULTS.notifyOnError),
		notifyOnFault: pickBoolean(input, "notifyOnFault", DEFAULTS.notifyOnFault),
		keepAutoSnapshots: pickNumber(input, "keepAutoSnapshots", 1, 200, DEFAULTS.keepAutoSnapshots),
		keepManualSnapshots: pickNumber(input, "keepManualSnapshots", 0, 200, DEFAULTS.keepManualSnapshots),
		pruneOlderThanDays: pickNumber(input, "pruneOlderThanDays", 0, 365, DEFAULTS.pruneOlderThanDays),
	};
}

// ---------------------------------------------------------------- 日志

/** 日志文件：<DSH_HOME>/logs/dsh-guard.log，与 DSH 其它日志放一起。 */
function logPath() {
	const home = process.env.DSH_HOME || join(homedir(), ".dsh");
	return join(home, "logs", "dsh-guard.log");
}

/** 日志轮转阈值，apply 时按配置覆盖。 */
let logMaxBytes = DEFAULTS.logMaxBytes;

/**
 * 日志超过阈值就轮转成 `.1`（只保留一代），避免长期运行无限增长。
 * @param {string} path 日志文件
 * @returns {void}
 */
function rotateLogIfNeeded(path) {
	try {
		if (statSync(path).size <= logMaxBytes) return;
		renameSync(path, `${path}.1`);
	} catch {
		// 文件还不存在，或改名被占用：继续写当前文件
	}
}

/**
 * 追加一行日志。写文件失败不抛错 —— 日志是辅助，不该影响守护本身。
 * @param {string} level INFO / WARN / ERR
 * @param {string} text 内容
 * @returns {void}
 */
function log(level, text) {
	const line = `[${new Date().toISOString()}] [${level}] ${text}\n`;
	try {
		const p = logPath();
		mkdirSync(dirname(p), { recursive: true });
		rotateLogIfNeeded(p);
		appendFileSync(p, line, "utf8");
	} catch {
		// 日志写不进去就算了，下面还会走 logger
	}
}

// ---------------------------------------------------------------- 状态文件

/**
 * 状态文件：<DSH_HOME>/logs/dsh-guard-status.json。
 * 记录每个模式最近一次运行结果、下次运行时间、是否忙、是否有待恢复标记，
 * 方便用户/其它插件一眼看到守护是否正常，而不用去 tail 日志。
 * @returns {string} 绝对路径
 */
function statusPath() {
	const home = process.env.DSH_HOME || join(homedir(), ".dsh");
	return join(home, "logs", "dsh-guard-status.json");
}

/** @type {{version: string, updatedAt: string|null, busy: {mode: string, since: string}|null, pendingRestore: boolean, runs: Record<string, object>, nextRuns: Record<string, string>}|null} */
let statusCache = null;

/**
 * 读取（并缓存）状态文件；不存在或损坏时给一份空状态。
 * @returns {NonNullable<typeof statusCache>} 状态对象
 */
function loadStatus() {
	if (statusCache !== null) return statusCache;
	const base = { version, updatedAt: null, busy: null, pendingRestore: false, runs: {}, nextRuns: {} };
	try {
		const parsed = JSON.parse(readFileSync(statusPath(), "utf8"));
		if (parsed !== null && typeof parsed === "object") {
			statusCache = {
				...base,
				...parsed,
				version,
				runs: { ...(parsed.runs ?? {}) },
				nextRuns: { ...(parsed.nextRuns ?? {}) },
			};
			return statusCache;
		}
	} catch {
		// 首次运行没有状态文件，或文件损坏：用空状态
	}
	statusCache = base;
	return statusCache;
}

/**
 * 原子写回状态文件（先写 tmp 再 rename），失败只影响可观测性。
 * @returns {void}
 */
function saveStatus() {
	const s = loadStatus();
	s.updatedAt = new Date().toISOString();
	s.version = version;
	try {
		const p = statusPath();
		mkdirSync(dirname(p), { recursive: true });
		const tmp = `${p}.${process.pid}.tmp`;
		writeFileSync(tmp, `${JSON.stringify(s, null, 2)}\n`, "utf8");
		renameSync(tmp, p);
	} catch {
		// 状态文件写不进去不影响守护本身
	}
}

/**
 * 清理状态文件写入过程中残留的 `.tmp`。
 *
 * `saveStatus` 走 tmp → rename 保证原子，但如果在两步之间进程被强杀（超时 taskkill、
 * 崩溃），就会留下 `dsh-guard-status.json.<pid>.tmp`。长期运行会越积越多。
 *
 * @returns {void}
 */
function cleanupStatusTemps() {
	try {
		const p = statusPath();
		const dir = dirname(p);
		const base = `${basename(p)}.`;
		for (const name of readdirSync(dir)) {
			if (name.startsWith(base) && name.endsWith(".tmp")) {
				try { rmSync(join(dir, name), { force: true }); } catch { /* 被占用就算了 */ }
			}
		}
	} catch {
		// 目录还不存在：没有可清理的
	}
}

/** 当前是否有守护脚本在跑；同一时刻只允许一个，避免 Watch/Verify 抢 IO。 */
let inflight = null;

/** 因并发互斥被跳过、等待补跑的模式。跑完当前这轮后立刻补上，不丢触发。 */
const deferred = new Set();

/** 每个模式的最近一次提醒时间，用于冷却，避免每 10 分钟刷屏。 */
const nudgeAt = new Map();

/**
 * 同一类提醒在冷却期内只发一次。
 * @param {string} key 提醒类别
 * @param {number} cooldownMs 冷却时长
 * @returns {boolean} 是否应该发
 */
function shouldNotify(key, cooldownMs = 30 * 60_000) {
	const last = nudgeAt.get(key) ?? 0;
	if (Date.now() - last < cooldownMs) return false;
	nudgeAt.set(key, Date.now());
	return true;
}

// ---------------------------------------------------------------- 调用守护脚本

/**
 * 杀掉 PowerShell 及其子进程（robocopy / node 等），避免超时后留下孤儿。
 * @param {import('node:child_process').ChildProcess} child 子进程
 * @returns {void}
 */
function killTree(child) {
	try {
		if (child.pid !== undefined) {
			spawn("taskkill", ["/PID", String(child.pid), "/T", "/F"], { windowsHide: true, stdio: "ignore" });
			return;
		}
	} catch {
		// 落到 child.kill()
	}
	try { child.kill(); } catch { /* 已经退出了 */ }
}

/**
 * 跑一次 dsh-guard.ps1 的指定模式。
 *
 * 关键在 `windowsHide: true`：它直接告诉 CreateProcess 不要创建控制台窗口。
 * 这比 PowerShell 自己的 `-WindowStyle Hidden` 可靠 —— 后者是「窗口建好再藏起来」，
 * 任务栏仍会闪一下，这也是原计划任务每 10 分钟弹窗的原因。
 *
 * 超时有两层：
 *   · timeoutMinutes —— 硬上限；
 *   · idleTimeoutMinutes —— 多久没有新输出就判定卡住（Verify 正常也要 90 秒，靠这个区分「慢」和「死」）。
 *
 * @param {typeof DEFAULTS} config 已校验的配置
 * @param {string} mode Verify / Snapshot / Watch
 * @param {{ info: Function, warn: Function, error: Function }} logger cordis logger
 * @returns {Promise<{ ok: boolean, code: number|null, stdout: string, stderr: string, timedOut: boolean, idleTimedOut: boolean }>}
 */
function runGuard(config, mode, logger) {
	return new Promise((resolve) => {
		if (!existsSync(config.guardScript)) {
			const msg = `守护脚本不存在：${config.guardScript}`;
			log("ERR", msg);
			logger.warn(`dsh-guard: ${msg}`);
			resolve({ ok: false, code: null, stdout: "", stderr: msg, timedOut: false, idleTimedOut: false });
			return;
		}

		let stdout = "";
		let stderr = "";
		let settled = false;
		let timedOut = false;
		let idleTimedOut = false;

		// 始终把 -BackupRoot 传给脚本：插件找 pending-restore.json 的目录
		// 必须和脚本写日志/快照的目录一致，否则两边对不上。
		const args = [
			"-NoProfile",
			"-NonInteractive",
			"-ExecutionPolicy", "Bypass",
			"-WindowStyle", "Hidden",
			"-File", config.guardScript,
			"-Mode", mode,
			"-BackupRoot", config.backupRoot,
			"-Auto",
		];
		// Prune 模式带上保留策略参数
		if (mode === "Prune") {
			args.push("-KeepAuto", String(config.keepAutoSnapshots));
			args.push("-KeepManual", String(config.keepManualSnapshots));
			args.push("-OlderThanDays", String(config.pruneOlderThanDays));
		}

		const child = spawn("powershell.exe", args, {
			windowsHide: true,
			stdio: ["ignore", "pipe", "pipe"],
		});

		/** 回滚进行中：恢复要搬几十上百 MB，期间可能长时间没有输出，不能按"卡住"处理。 */
		let restoring = false;

		/** @type {NodeJS.Timeout|null} */
		let hardTimer = null;
		/**
		 * 重设硬超时。
		 * @param {number} minutes 分钟
		 * @returns {void}
		 */
		const armHard = (minutes) => {
			if (hardTimer !== null) clearTimeout(hardTimer);
			hardTimer = setTimeout(() => {
				timedOut = true;
				killTree(child);
			}, minutes * 60 * 1000);
		};
		armHard(config.timeoutMinutes);

		/** @type {NodeJS.Timeout|null} */
		let idleTimer = null;
		const bumpIdle = () => {
			if (idleTimer !== null) clearTimeout(idleTimer);
			idleTimer = setTimeout(() => {
				// 回滚期间安静是正常的（robocopy / pnpm install），只续期不杀
				if (restoring) {
					bumpIdle();
					return;
				}
				idleTimedOut = true;
				timedOut = true;
				killTree(child);
			}, config.idleTimeoutMinutes * 60 * 1000);
		};
		bumpIdle();

		/**
		 * 吃到输出：续 idle；识别到"进入回滚"时把硬超时放宽到至少 30 分钟。
		 * @param {string} chunk 文本
		 * @returns {void}
		 */
		const onChunk = (chunk) => {
			if (!restoring && RESTORE_BEGIN_RE.test(stdout.slice(-4000))) {
				restoring = true;
				armHard(Math.max(config.timeoutMinutes, 30));
			}
			bumpIdle();
		};

		child.stdout?.on("data", (chunk) => {
			stdout += String(chunk);
			onChunk(String(chunk));
		});
		child.stderr?.on("data", (chunk) => {
			stderr += String(chunk);
			onChunk(String(chunk));
		});

		/**
		 * 收尾：只跑一次，超时杀进程和正常退出可能同时到。
		 * @param {number|null} code 退出码
		 * @returns {void}
		 */
		const finish = (code) => {
			if (settled) return;
			settled = true;
			clearTimeout(hardTimer);
			if (idleTimer !== null) clearTimeout(idleTimer);
			const ok = !timedOut && code === 0;
			resolve({ ok, code, stdout, stderr, timedOut, idleTimedOut });
		};

		child.on("error", (err) => {
			stderr += String(err?.message ?? err);
			finish(null);
		});
		child.on("close", (code) => { finish(code); });
	});
}

// ---------------------------------------------------------------- 输出解读

/** 脚本判定「发现异常 / 隔离 / 回滚」的关键词。
 *
 * 除中文关键词外，还识别脚本输出的确定性 ASCII 标记。原因是：中文靠 stdout 传输，
 * 编码一旦不一致（PS 5.1 默认 GBK / 某些环境强制 OEM 代码页）关键词就匹配不到，
 * 而"安全网已经消失"这类事必须能被可靠感知 —— 本机曾连续 10 小时 Verify 都在报
 * 「没有任何健康快照」，插件却记成 fault=false（2026-12-02 实证）。
 */
const FAULT_RE =
	/检测到故障|已隔离损坏会话|尝试自动回滚|回滚成功|恢复动作完成|会话异常|损坏或截断|没有任何健康快照|快照判定不健康|GUARD_BACKUP_ROOT_MISSING|@@GUARD:NO-HEALTHY-SNAPSHOT@@|@@GUARD:RESTORE-BEGIN@@/;

/** 脚本用来告知「正在回滚」的确定性标记（不依赖中文编码）。 */
const RESTORE_BEGIN_RE = /@@GUARD:RESTORE-BEGIN@@|尝试自动回滚|从快照恢复|旧状态改名保留/;

/**
 * 判断一次输出里有没有故障信号（脚本 exit 0 也可能报告故障，必须单独识别）。
 * @param {unknown} output stdout/stderr 文本
 * @returns {boolean} 是否发现异常
 */
export function hasFault(output) {
	return FAULT_RE.test(String(output ?? ""));
}

/**
 * 从脚本输出里挑出最有信息量的几行，用于日志和 nudge 卡片。
 * 优先 ERR/WARN 行，其次故障关键词行，最后退回尾部若干行。
 * @param {unknown} output stdout/stderr 文本
 * @param {number} limit 最多保留几行
 * @returns {string} 摘要
 */
export function summarize(output, limit = 6) {
	const lines = String(output ?? "")
		.split(/\r?\n/)
		.map((line) => line.trim())
		.filter(Boolean);
	const key = lines.filter((line) => /\[(ERR|WARN)\]/.test(line) || FAULT_RE.test(line));
	const picked = (key.length > 0 ? key : lines).slice(-limit);
	return picked.join("；").slice(0, 800);
}

// ---------------------------------------------------------------- 提醒

/**
 * 尽力让提醒落到用户眼前。
 *
 * 历史实现这里猜了 nudge 的 API：`ctx.get("nudge")` 然后调 `.notify(payload)` 或
 * `.push(payload)`。两者都不对 ——
 *   · dsh-nudge 没有把 AlertCenter 注册成 cordis 服务（`createPlugin` 返回普通局部变量，
 *     全文无 `ctx.set`），所以 `ctx.get("nudge")` 恒为 undefined；
 *   · 它的真实签名是 `push(kind, detail)`，kind 只能是
 *     'completed' | 'needs_choice' | 'failed'，传对象会被 `config.kinds[kind] !== true` 挡掉。
 * 结果是 notifyOnError / notifyOnFault / notifyPending 三个开关全成了摆设，
 * 脚本发现故障、回滚、回滚未完成时用户永远收不到通知，而且没有任何报错。
 *
 * 现在改成：拿不到 nudge 就明确降级为写日志，绝不假装发成功。这样「守护没提醒你」
 * 这件事至少能在日志里查到，而不是静默消失。
 *
 * @param {import('cordis').Context} ctx cordis 上下文
 * @param {string} title 标题
 * @param {string} detail 明细
 * @param {'info'|'warn'|'error'} level 级别
 * @returns {boolean} 是否真的发出去了
 */
function notifyNudge(ctx, title, detail, level = "error") {
	// 提示：dsh-nudge 目前不暴露可调用的服务，这里只做能力探测，不做猜测式调用。
	try {
		const nudge = ctx.get?.("nudge");
		if (nudge && typeof nudge.push === "function") {
			// 兼容未来 dsh-nudge 真的注册了服务：按它的真实签名调用（kind, detail）。
			const kind = level === "error" ? "failed" : level === "warn" ? "failed" : "completed";
			const accepted = nudge.push(kind, { title, detail });
			if (accepted !== false) {
				log("INFO", `提醒已交给 nudge：${title}`);
				return true;
			}
		}
	} catch (err) {
		log("WARN", `nudge 提醒失败：${String(err?.message ?? err)}`);
	}
	// 降级：写日志，保证「提醒没送达」这件事可查，而不是静默吞掉。
	log(level === "error" ? "ERR" : "WARN", `提醒（未送达桌面）：${title} —— ${detail}`);
	return false;
}

/**
 * 待恢复标记的路径，与 dsh-guard.ps1 的 -BackupRoot 对应。
 * @param {typeof DEFAULTS} config 配置
 * @returns {string} 路径
 */
function pendingRestoreFile(config) {
	return join(config.backupRoot, "pending-restore.json");
}

/**
 * 是否存在「上次回滚没跑完」的标记。
 * @param {typeof DEFAULTS} config 配置
 * @returns {boolean} 是否存在
 */
function pendingRestoreExists(config) {
	try {
		return existsSync(pendingRestoreFile(config));
	} catch {
		return false;
	}
}

/**
 * 快照根目录下是否存在任何快照目录（自动 `YYYYMMDD-HHMMSS` 或手动 `manual-*`）。
 *
 * 用途是启动自检：`backupRoot` 存在不代表有备份 —— 本机曾出现目录被重建、
 * 里面只剩 guard.log 的情况（10+ 小时没有任何快照，而每轮 Snapshot 都报 ok）。
 * 只有真的数到快照目录，才认为安全网有效。
 *
 * @param {typeof DEFAULTS} config 配置
 * @returns {boolean} 是否有至少一份快照
 */
function hasAnySnapshot(config) {
	try {
		const names = readdirSync(config.backupRoot, { withFileTypes: true });
		return names.some(
			(entry) => entry.isDirectory() && (/^\d{8}-\d{6}$/.test(entry.name) || entry.name.startsWith("manual-")),
		);
	} catch {
		return false;
	}
}

/**
 * 提醒用户上次回滚未完成 —— 看门狗为避免反复杀应用已经停止自动重试。
 * @param {import('cordis').Context} ctx cordis 上下文
 * @param {typeof DEFAULTS} config 配置
 * @returns {void}
 */
function notifyPending(ctx, config) {
	notifyNudge(
		ctx,
		"DSH 守护 · 上次回滚未完成",
		`检测到 ${pendingRestoreFile(config)}：为避免反复关闭应用，看门狗已停止自动重试。请手动执行 powershell -ExecutionPolicy Bypass -File "${config.guardScript}" -Mode Restore`,
		"error",
	);
}

// ---------------------------------------------------------------- 调度

/**
 * 某个模式的运行间隔。
 * @param {typeof DEFAULTS} config 配置
 * @param {string} mode 模式
 * @returns {number} 分钟
 */
const MODE_INTERVAL_KEYS = {
	Snapshot: "snapshotMinutes",
	Watch: "watchMinutes",
	Verify: "verifyMinutes",
	Prune: "pruneMinutes",
};

function intervalFor(config, mode) {
	const key = MODE_INTERVAL_KEYS[mode] ?? "verifyMinutes";
	const minutes = Number(config[key]);
	if (Number.isFinite(minutes) && minutes > 0) return minutes;
	return DEFAULTS[key];
}

/**
 * 跑一次并记录结果；失败 / 发现异常时按冷却期提醒。
 *
 * 导出仅为测试使用（scripts/runtime-test.mjs），不是插件公开 API。
 *
 * @param {import('cordis').Context} ctx cordis 上下文
 * @param {typeof DEFAULTS} config 配置
 * @param {string} mode 模式名
 * @param {string} reason 触发原因（startup / timer）
 * @returns {Promise<void>}
 */
export async function runAndReport(ctx, config, mode, reason = "timer") {
	// 并发互斥：Watch 与 Verify 在同一秒触发过（2026-12-02 01:41:43），
	// 两个 PowerShell 同时扫 .dsh / 校验快照只会互相拖慢，回滚时还可能打架。
	if (inflight !== null) {
		const busySec = Math.round((Date.now() - inflight.startedAt) / 1000);
		// 不丢掉这次调用：记进待补跑集合，当前这轮结束后补上。
		// 旧实现直接 return，导致 Verify 每 30 分钟被 Watch 撞掉一次（本机日志实证：
		// "09:26:13 Verify 跳过 / 10:35:22 Watch 跳过 / 11:05:22 Watch 跳过"），
		// 实际体检频率远低于配置值，而且 nextRuns 显示的"下次运行"永远不来。
		if (!deferred.has(mode)) deferred.add(mode);
		log("WARN", `${mode} 跳过：${inflight.mode} 仍在运行（${busySec} 秒），本轮结束后补跑`);
		ctx.logger.debug?.(`dsh-guard: ${mode} 跳过（${inflight.mode} 未结束），已排队补跑`);
		return;
	}

	inflight = { mode, startedAt: Date.now() };
	const status = loadStatus();
	status.busy = { mode, since: new Date().toISOString() };
	saveStatus();

	const started = Date.now();
	let result;
	try {
		result = await runGuard(config, mode, ctx.logger);
	} catch (err) {
		result = { ok: false, code: null, stdout: "", stderr: String(err?.message ?? err), timedOut: false, idleTimedOut: false };
	}
	const ms = Date.now() - started;
	inflight = null;
	status.busy = null;

	const fault = hasFault(result.stdout) || hasFault(result.stderr);
	const summary = fault || !result.ok ? summarize(`${result.stdout}\n${result.stderr}`) : "";
	const pending = pendingRestoreExists(config);

	status.runs[mode] = {
		at: new Date().toISOString(),
		ok: result.ok,
		fault,
		ms,
		code: result.code,
		timedOut: Boolean(result.timedOut),
		idleTimedOut: Boolean(result.idleTimedOut),
		summary,
		reason,
	};
	status.pendingRestore = pending;
	status.nextRuns[mode] = new Date(Date.now() + intervalFor(config, mode) * 60_000).toISOString();
	saveStatus();

	if (result.ok && !fault) {
		log("INFO", `${mode} 完成（${ms} ms）`);
		ctx.logger.debug?.(`dsh-guard: ${mode} 完成（${ms} ms）`);
		return drainDeferred(ctx, config);
	}

	if (result.ok && fault) {
		log("WARN", `${mode} 完成但发现异常（${ms} ms）：${summary}`);
		ctx.logger.warn(`dsh-guard: ${mode} 发现异常`);
		if (config.notifyOnFault && shouldNotify(`fault:${mode}`)) {
			notifyNudge(ctx, `DSH 守护 · ${mode} 发现异常`, summary || "详见 guard.log", "warn");
		}
		if (pending && shouldNotify("pending")) notifyPending(ctx, config);
		return drainDeferred(ctx, config);
	}

	const tail =
		(result.idleTimedOut
			? `卡住超过 ${config.idleTimeoutMinutes} 分钟`
			: result.timedOut
				? `超时（${config.timeoutMinutes} 分钟）`
				: `退出码 ${result.code}`) + (summary ? `：${summary}` : "");
	log("ERR", `${mode} 失败：${tail}`);
	ctx.logger.warn(`dsh-guard: ${mode} 失败（${tail}）`);
	if (config.notifyOnError && shouldNotify(`error:${mode}`)) {
		notifyNudge(ctx, `DSH 守护 · ${mode} 失败`, tail, "error");
	}
	if (pending && shouldNotify("pending")) notifyPending(ctx, config);
	return drainDeferred(ctx, config);
}

/**
 * 补跑那些被并发互斥挡掉的模式。
 *
 * 同一时刻只跑一个脚本是对的，但"跳过"不该等于"这次就算了"：Watch 与 Verify 的间隔
 * 都是 10 的倍数，天然会在同一秒撞上（本机实测每 30 分钟撞一次）。
 * 这里在当前这轮收尾后，把排队的模式按顺序补跑，保证每类任务都真的按配置频率执行过。
 *
 * @param {import('cordis').Context} ctx cordis 上下文
 * @param {typeof DEFAULTS} config 配置
 * @returns {Promise<void>}
 */
async function drainDeferred(ctx, config) {
	while (deferred.size > 0) {
		const next = deferred.values().next();
		if (next.done) break;
		const mode = next.value;
		deferred.delete(mode);
		log("INFO", `${mode} 补跑（此前被并发的脚本挡下）`);
		try {
			await runAndReport(ctx, config, mode, "deferred");
		} catch (err) {
			log("ERR", `${mode} 补跑失败：${String(err?.message ?? err)}`);
		}
	}
}

// ---------------------------------------------------------------- Config 导出

/**
 * 手写的 StandardSchema（纯 node 下没有 schemastery 时兜底）。
 * 校验行为与 schemastery 版一致，只是设置页里不显示表单。
 */
const STANDARD_CONFIG = {
	"~standard": {
		version: 1,
		vendor: "dsh-guard",
		validate(value) {
			try {
				return { value: normalizeConfig(value) };
			} catch (err) {
				return { issues: [{ message: String(err?.message ?? err) }] };
			}
		},
	},
};

/**
 * 几个可能装得到 schemastery 的目录：宿主 cwd、命令行里出现的目录
 * （宿主会把 profile 目录当参数传进来）、node 自己所在的目录、当前 profile 目录。
 *
 * 注意这里用的是 `import(pathToFileURL(resolved))` —— 也就是**执行**解析到的模块。
 * 因此候选目录必须尽力收窄：旧实现会把 `~/.dsh/profiles` 下每一个子目录都当候选，
 * 任何能往那里写文件的进程都能让插件在启动时加载它的代码。
 * 现在只认「确实存在 node_modules/@deepseek-ai/schemastery」的目录，并且要求它
 * 要么是当前 profile，要么在 node 的安装路径里，不再无差别遍历。
 *
 * @returns {string[]} 存在的目录
 */
function schemasteryBases() {
	const bases = [];
	const add = (dir) => {
		if (typeof dir !== "string" || dir === "") return;
		try {
			if (!statSync(dir).isDirectory()) return;
		} catch {
			return;
		}
		if (!bases.includes(dir)) bases.push(dir);
	};

	// 宿主 cwd 与命令行参数（宿主会把 profile 目录当参数传进来）
	add(process.cwd());
	for (const dir of process.argv.slice(1)) add(dir);
	// node 自己的安装目录
	add(dirname(process.execPath));

	// 只加「确实装了 schemastery」的目录：先看当前 profile，再看 profiles/desktop。
	const candidates = [process.env.DSH_HOME ? join(process.env.DSH_HOME, "profiles", "desktop") : ""]
		.concat([join(homedir(), ".dsh", "profiles", "desktop")]);
	for (const dir of candidates) {
		if (!dir) continue;
		try {
			if (!statSync(join(dir, "node_modules", "@deepseek-ai", "schemastery")).isDirectory()) continue;
		} catch {
			continue;
		}
		add(dir);
	}
	return bases;
}

/**
 * 试着 import 宿主的 schemastery；纯 node 下没有这个包，返回 null 走手写 Config。
 *
 * 不能只写一行 `import("@deepseek-ai/schemastery")`：插件是从 profile 的
 * `node_modules/dsh-guard` 装进来的，那里是链接，ESM 会先把它解析成真实路径
 * （`E:\\Project\\dsh-guard`），再顺着真实路径往上找 node_modules。真实路径旁边
 * 没有这个包，于是永远走手写 Config —— 而 dsh-settings 只给「有 toJSON 的
 * schemastery schema」出表单，手写 Config 会被直接跳过，设置页整页点不动。
 * 所以 import 失败时再按 CJS 规则从候选目录解析一遍：CJS 不做这层真实路径解析，能穿过链接。
 * @returns {Promise<any>} schemastery 入口或 null
 */
async function loadSchemastery() {
	const pick = (mod) => {
		const api = mod?.default ?? mod;
		return typeof api?.object === "function" ? api : null;
	};
	try {
		const direct = pick(await import("@deepseek-ai/schemastery"));
		if (direct !== null) return direct;
	} catch {
		// 落到下面按目录找
	}
	for (const base of schemasteryBases()) {
		try {
			const resolved = createRequire(join(base, "noop.js")).resolve("@deepseek-ai/schemastery");
			const found = pick(await import(pathToFileURL(resolved).href));
			if (found !== null) return found;
		} catch {
			// 这个目录没有就换下一个
		}
	}
	return null;
}

/**
 * 用 schemastery 生成带描述的表单 schema。
 * @param {any} z schemastery 入口
 * @returns {any} schema
 */
function buildConfigSchema(z) {
	return z.object({
		enabled: z.boolean().default(DEFAULTS.enabled)
			.description("总开关。关掉后所有定时任务都不再触发，插件仍留在列表里"),
		guardScript: z.string().default(DEFAULTS.guardScript)
			.description("守护脚本路径。默认用插件包内自带的 dsh-guard.ps1，一般不用改"),
		backupRoot: z.string().default(DEFAULTS.backupRoot)
			.description("快照根目录，默认 ~/.dsh/guard-backup。插件会把它作为 -BackupRoot 传给脚本，用于识别 pending-restore.json"),
		snapshotMinutes: z.number().min(30).max(720).default(DEFAULTS.snapshotMinutes)
			.description("快照间隔（分钟）。默认 120，即每 2 小时给 .dsh 打一份快照"),
		watchMinutes: z.number().min(5).max(60).default(DEFAULTS.watchMinutes)
			.description("批量清零检测间隔（分钟）。默认 10"),
		verifyMinutes: z.number().min(10).max(240).default(DEFAULTS.verifyMinutes)
			.description("配置完整性体检间隔（分钟）。默认 30"),
		pruneMinutes: z.number().min(30).max(1440).default(DEFAULTS.pruneMinutes)
			.description("清理多余快照的间隔（分钟）。默认 720，即每 12 小时清理一次"),
		runOnStart: z.boolean().default(DEFAULTS.runOnStart)
			.description("DSH 启动后先跑一次体检，确认当前状态"),
		timeoutMinutes: z.number().min(1).max(60).default(DEFAULTS.timeoutMinutes)
			.description("单次调用的硬超时（分钟）。超时算失败并杀掉整个进程树"),
		idleTimeoutMinutes: z.number().min(1).max(30).default(DEFAULTS.idleTimeoutMinutes)
			.description("脚本多久没有新输出就判定卡住并结束（分钟）。默认 3"),
		logMaxBytes: z.number().min(262144).max(67108864).default(DEFAULTS.logMaxBytes)
			.description("插件日志超过多少字节后轮转为 .1（默认 2 MB），避免无限增长"),
		notifyOnError: z.boolean().default(DEFAULTS.notifyOnError)
			.description("调用失败（退出码非 0 / 超时）时通过 dsh-nudge 弹卡片提醒"),
		notifyOnFault: z.boolean().default(DEFAULTS.notifyOnFault)
			.description("脚本报告发现异常（隔离会话 / 触发回滚）时弹卡片提醒，即使退出码是 0"),
		keepAutoSnapshots: z.number().min(1).max(200).default(DEFAULTS.keepAutoSnapshots)
			.description("清理时保留最新多少份自动快照（每 2 小时一份）。默认 12 ≈ 1 天。注意单份约等于 sessions 全量大小，不宜设太大"),
		keepManualSnapshots: z.number().min(0).max(200).default(DEFAULTS.keepManualSnapshots)
			.description("清理时保留最新多少份手动/故障现场快照。默认 6，0 表示全删"),
		pruneOlderThanDays: z.number().min(0).max(365).default(DEFAULTS.pruneOlderThanDays)
			.description("额外删除超过多少天的快照。默认 0 表示不按天淘汰，只按份数保留"),
	});
}

const schemastery = await loadSchemastery();

/** 设置页用的 Config：有 schemastery 就出表单，没有就退回手写校验。 */
export const Config = schemastery === null ? STANDARD_CONFIG : buildConfigSchema(schemastery);

// ---------------------------------------------------------------- 插件主体

/**
 * 挂载守护插件。
 *
 * 三个定时器都用 `ctx.effect` 包一层原生 `setInterval`：timer 句柄挂在当前 fiber 上，
 * 插件禁用/卸载时自动清理，不需要手动 clearInterval。
 *
 * @param {import('cordis').Context} ctx cordis 上下文
 * @param {unknown} rawConfig 部署配置
 * @returns {void}
 */
export function apply(ctx, rawConfig) {
	const config = normalizeConfig(rawConfig);
	logMaxBytes = config.logMaxBytes;

	if (!config.enabled) {
		log("INFO", "守护已关闭（enabled=false）");
		ctx.logger.info("dsh-guard: 已关闭");
		return;
	}

	log("INFO", `守护启动 v${version}：快照 ${config.snapshotMinutes}min / 检测 ${config.watchMinutes}min / 体检 ${config.verifyMinutes}min`);
	ctx.logger.info("dsh-guard: 守护已启动");

	const status = loadStatus();
	status.pendingRestore = pendingRestoreExists(config);
	saveStatus();

	// 清掉上次异常退出留下的状态临时文件（写 tmp → rename 之间被强杀会留下 .tmp）。
	cleanupStatusTemps();

	/**
	 * 用 ctx.effect + 原生 setInterval 管理定时器。
	 * 不直接用 ctx.interval/ctx.timeout：那是 timer 服务的 mixin，
	 * 访问它需要 inject 生效，某些加载路径下会报 "cannot get property timer without inject"。
	 * ctx.effect 是 cordis 核心能力，不需要额外 inject，且会在插件卸载时自动清理返回的回调。
	 */
	const own = (fn, label) => {
		try {
			return ctx.effect(fn, label);
		} catch {
			// 极端情况下没有 effect，退化为裸调用（定时器仍会跑，只是不随插件卸载清理）
			return fn();
		}
	};

	/**
	 * 定时器里跑任务：捕获所有异常，避免 unhandled rejection 把宿主拖下水。
	 * @param {string} mode 模式
	 * @param {string} reason 触发原因
	 * @returns {void}
	 */
	const runSafely = (mode, reason) => {
		void runAndReport(ctx, config, mode, reason).catch((err) => {
			log("ERR", `${mode} 未捕获异常：${String(err?.message ?? err)}`);
		});
	};

	// 启动时先体检一次，确认当前状态；延迟 10 秒，别和 DSH 自己的启动流程抢 IO
	if (config.runOnStart) {
		own(() => {
			const t = setTimeout(() => {
				runSafely("Verify", "startup");
				if (pendingRestoreExists(config) && shouldNotify("pending")) notifyPending(ctx, config);
				// 若一份快照都没有，说明安全网是空的（可能 backupRoot 被删过、或快照清理把最后
				// 一份删了）。这时光体检没有意义 —— 必须马上补一份，否则坏了无从恢复。
				if (!hasAnySnapshot(config)) {
					log("WARN", `启动体检发现没有任何快照，立即补拍一份（${config.backupRoot}）`);
					runSafely("Snapshot", "startup-bootstrap");
				}
			}, 10_000);
			return () => clearTimeout(t);
		}, "dsh-guard startup verify");
	}

	// 错峰：四个定时器如果都从"插件加载那一刻"起算，间隔又都是 10 的倍数，
	// 就会在同一秒一起触发，互相顶掉（本机日志里 Prune/Verify/Watch 三者同秒跳过过）。
	// 给每个模式一个固定偏移，让它们自然错开，从源头减少碰撞。
	const schedules = [
		["Snapshot", config.snapshotMinutes, 0],
		["Watch", config.watchMinutes, 20],
		["Verify", config.verifyMinutes, 40],
		["Prune", config.pruneMinutes, 60],
	];
	for (const [mode, minutes, offsetSec] of schedules) {
		const s = loadStatus();
		s.nextRuns[mode] = new Date(Date.now() + offsetSec * 1000 + minutes * 60_000).toISOString();
		saveStatus();
		own(() => {
			let interval = null;
			const kickoff = setTimeout(() => {
				// 先按精确间隔起周期，首次触发已经由偏移等待过了
				runSafely(mode, "timer");
				interval = setInterval(() => { runSafely(mode, "timer"); }, minutes * 60_000);
			}, offsetSec * 1000 + minutes * 60_000);
			return () => {
				clearTimeout(kickoff);
				if (interval !== null) clearInterval(interval);
			};
		}, `dsh-guard ${mode}`);
	}
}

export default apply;
