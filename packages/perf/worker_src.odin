#+vet explicit-allocators
package mimir_perf

// Self-contained zero-dependency Node.js 22+ ESM performance & leak profiling worker.
// Communicates over dedicated FD 3 (command input) and FD 4 (framed JSON reply output)
// using "MMPF" 12-byte framing so target stdout/stderr (FD 1 / FD 2) never corrupt IPC.
WORKER_JS_SOURCE :: `import fs from "node:fs";
import path from "node:path";
import module from "node:module";
import inspector from "node:inspector";
import { pathToFileURL, fileURLToPath } from "node:url";

const MAGIC0 = 0x4d; // 'M'
const MAGIC1 = 0x4d; // 'M'
const MAGIC2 = 0x50; // 'P'
const MAGIC3 = 0x46; // 'F'
const MAX_FRAME_BYTES = 32 * 1024 * 1024;

const MSG_DISCOVER = 1;
const MSG_RUN_TARGET = 2;
const MSG_SHUTDOWN = 3;

const MSG_DISCOVER_OK = 101;
const MSG_RUN_OK = 102;
const MSG_ERROR = 103;

const CMD_FD = 3;
const REP_FD = 4;

const ASSET_EXTS = new Set([
	".css", ".scss", ".sass", ".less", ".styl",
	".svg", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".avif", ".ico",
	".woff", ".woff2", ".ttf", ".eot", ".otf",
	".mp3", ".mp4", ".wav", ".ogg", ".webm", ".wasm",
]);

const TS_EXTS = new Set([".ts", ".mts", ".cts"]);
const sourceMapCache = new Map();
let hooksRegistered = false;
let stubAssetsEnabled = true;

// Megamorphic dispatch helpers primed at startup so V8 TurboFan cannot inline small
// synchronous benchmark targets into this harness during Phase B CPU/heap profiling
// (while Phase A timing still calls invokeOnce() directly with zero dispatch overhead).
const _profDummies = [
	() => 1,
	() => 2,
	() => 3,
	() => 4,
	() => 5,
	() => 6,
];
const _profBox = { fn: _profDummies[0] };
function _profCall0(fn) {
	return fn();
}
function _profCall1(fn, arg) {
	return fn(arg);
}
function _profCallSpread(fn, args) {
	return fn(...args);
}
for (let _p = 0; _p < 64; _p++) {
	for (let _d = 0; _d < _profDummies.length; _d++) {
		_profBox.fn = _profDummies[_d];
		globalThis.__mimirBlackhole = _profCall0(_profBox.fn);
		globalThis.__mimirBlackhole = _profCall1(_profBox.fn, _p);
		globalThis.__mimirBlackhole = _profCallSpread(_profBox.fn, []);
	}
}

function readExact(fd, len) {
	const buf = Buffer.allocUnsafe(len);
	let off = 0;
	while (off < len) {
		let n = 0;
		try {
			n = fs.readSync(fd, buf, off, len - off, null);
		} catch (e) {
			if (e && (e.code === "EINTR" || e.code === "EAGAIN")) continue;
			return null;
		}
		if (n === 0) return null;
		off += n;
	}
	return buf;
}

function writeExact(fd, buf) {
	let off = 0;
	while (off < buf.length) {
		try {
			const n = fs.writeSync(fd, buf, off, buf.length - off);
			if (n <= 0) throw new Error("Short zero write on IPC reply FD");
			off += n;
		} catch (e) {
			if (e && (e.code === "EINTR" || e.code === "EAGAIN")) continue;
			throw e;
		}
	}
}

function readFrame() {
	const hdr = readExact(CMD_FD, 12);
	if (!hdr) return null;
	if (hdr[0] !== MAGIC0 || hdr[1] !== MAGIC1 || hdr[2] !== MAGIC2 || hdr[3] !== MAGIC3) {
		throw new Error("Invalid MMPF frame magic");
	}
	const type = hdr[4];
	const payloadLen = hdr.readUInt32LE(8);
	if (payloadLen > MAX_FRAME_BYTES) {
		throw new Error("MMPF frame exceeds 32 MiB limit");
	}
	const payload = payloadLen > 0 ? readExact(CMD_FD, payloadLen) : Buffer.alloc(0);
	if (payloadLen > 0 && !payload) return null;
	return { type, payload };
}

function writeJsonFrame(type, obj) {
	const payload = Buffer.from(JSON.stringify(obj), "utf8");
	const frame = Buffer.allocUnsafe(12 + payload.length);
	frame[0] = MAGIC0;
	frame[1] = MAGIC1;
	frame[2] = MAGIC2;
	frame[3] = MAGIC3;
	frame[4] = type;
	frame[5] = 0;
	frame[6] = 0;
	frame[7] = 0;
	frame.writeUInt32LE(payload.length, 8);
	if (payload.length > 0) payload.copy(frame, 12);
	writeExact(REP_FD, frame);
}

function extractInlineSourceMap(code) {
	const marker = "sourceMappingURL=";
	const idx = code.lastIndexOf(marker);
	if (idx < 0) return null;
	let rest = code.slice(idx + marker.length).trim();
	const nl = rest.indexOf("\n");
	if (nl >= 0) rest = rest.slice(0, nl).trim();
	if (rest.endsWith("*/")) rest = rest.slice(0, -2).trim();
	return rest.length > 0 ? rest : null;
}

function ensureHooks(stubAssets) {
	stubAssetsEnabled = !!stubAssets;
	if (hooksRegistered) return;
	hooksRegistered = true;

	if (typeof module.registerHooks !== "function") {
		return;
	}

	module.registerHooks({
		resolve(specifier, context, nextResolve) {
			try {
				const ext = path.extname(specifier.split("?")[0]).toLowerCase();
				if (stubAssetsEnabled && ASSET_EXTS.has(ext) && (specifier.startsWith(".") || specifier.startsWith("/"))) {
					const parentDir = context.parentURL && context.parentURL.startsWith("file://")
						? path.dirname(fileURLToPath(context.parentURL))
						: process.cwd();
					const absPath = path.resolve(parentDir, specifier.split("?")[0]);
					return {
						url: pathToFileURL(absPath).href + "?mimir_asset_stub=1",
						shortCircuit: true,
					};
				}
				return nextResolve(specifier, context);
			} catch (err) {
				if ((specifier.startsWith(".") || specifier.startsWith("/")) && context.parentURL && context.parentURL.startsWith("file://")) {
					const parentDir = path.dirname(fileURLToPath(context.parentURL));
					const cleanSpec = specifier.split("?")[0];
					const base = path.resolve(parentDir, cleanSpec);
					const candidates = [];
					if (cleanSpec.endsWith(".js")) {
						const stem = base.slice(0, -3);
						candidates.push(stem + ".ts", stem + ".mts", stem + ".cts");
					} else if (cleanSpec.endsWith(".mjs")) {
						const stem = base.slice(0, -4);
						candidates.push(stem + ".mts", stem + ".ts");
					} else if (!path.extname(cleanSpec)) {
						candidates.push(base + ".ts", base + ".mts", base + ".js", base + ".mjs", path.join(base, "index.ts"), path.join(base, "index.js"));
					}
					for (const cand of candidates) {
						if (fs.existsSync(cand) && fs.statSync(cand).isFile()) {
							return {
								url: pathToFileURL(cand).href,
								shortCircuit: true,
							};
						}
					}
				}
				throw err;
			}
		},

		load(url, context, nextLoad) {
			if (url.includes("?mimir_asset_stub=1")) {
				return {
					format: "module",
					source: "export default '';",
					shortCircuit: true,
				};
			}
			if (url.startsWith("file://")) {
				const filePath = fileURLToPath(url);
				const ext = path.extname(filePath).toLowerCase();
				if (TS_EXTS.has(ext)) {
					const code = fs.readFileSync(filePath, "utf8");
					let transformed = "";
					if (typeof module.stripTypeScriptTypes === "function") {
						try {
							transformed = module.stripTypeScriptTypes(code, {
								mode: "strip",
								sourceUrl: url,
							});
						} catch (e) {
							if (e && e.code === "ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX") {
								transformed = module.stripTypeScriptTypes(code, {
									mode: "transform",
									sourceMap: true,
									sourceUrl: url,
								});
								const smUrl = extractInlineSourceMap(transformed);
								if (smUrl) {
									sourceMapCache.set(url, smUrl);
									sourceMapCache.set(filePath, smUrl);
								}
							} else {
								throw e;
							}
						}
					} else {
						transformed = code;
					}
					return {
						format: ext === ".cts" ? "commonjs" : "module",
						source: transformed,
						shortCircuit: true,
					};
				}
			}
			return nextLoad(url, context);
		},
	});
}

function isDescriptor(v) {
	return v !== null && typeof v === "object" && typeof v.run === "function";
}

function isBenchCandidate(name, val) {
	if (!name || name.startsWith("_")) return false;
	return typeof val === "function" || isDescriptor(val);
}

function sessionPost(session, method, params) {
	return new Promise((resolve, reject) => {
		session.post(method, params || {}, (err, res) => {
			if (err) reject(err);
			else resolve(res);
		});
	});
}

function collectReferencedSourceMaps(cpuProfile, heapProfile) {
	const urls = new Set();
	if (cpuProfile && Array.isArray(cpuProfile.nodes)) {
		for (const n of cpuProfile.nodes) {
			if (n && n.callFrame && n.callFrame.url) urls.add(n.callFrame.url);
		}
	}
	function walkHeap(node) {
		if (!node) return;
		if (node.callFrame && node.callFrame.url) urls.add(node.callFrame.url);
		if (Array.isArray(node.children)) {
			for (const ch of node.children) walkHeap(ch);
		}
	}
	if (heapProfile && heapProfile.head) walkHeap(heapProfile.head);

	const out = {};
	for (const u of urls) {
		if (!u || u.startsWith("node:")) continue;
		if (sourceMapCache.has(u)) {
			out[u] = sourceMapCache.get(u);
			continue;
		}
		if (u.startsWith("file://")) {
			try {
				const fp = fileURLToPath(u);
				if (sourceMapCache.has(fp)) {
					out[u] = sourceMapCache.get(fp);
					continue;
				}
				// Check sibling .map file or inline sourceMappingURL for JS files.
				const siblingMap = fp + ".map";
				if (fs.existsSync(siblingMap) && fs.statSync(siblingMap).isFile()) {
					out[u] = fs.readFileSync(siblingMap, "utf8");
					continue;
				}
				if (fs.existsSync(fp) && fs.statSync(fp).isFile()) {
					const src = fs.readFileSync(fp, "utf8");
					const smUrl = extractInlineSourceMap(src);
					if (smUrl) {
						if (smUrl.startsWith("data:")) {
							out[u] = smUrl;
						} else {
							const relMap = path.resolve(path.dirname(fp), smUrl);
							if (fs.existsSync(relMap) && fs.statSync(relMap).isFile()) {
								out[u] = fs.readFileSync(relMap, "utf8");
							}
						}
					}
				}
			} catch {
				// Ignore unreadable sourcemap files.
			}
		}
	}
	return out;
}

async function handleDiscover(req) {
	ensureHooks(req.stub_assets !== false);
	const fileUrl = pathToFileURL(path.resolve(req.file_path)).href;
	const mod = await import(fileUrl);
	const filter = typeof req.filter === "string" ? req.filter : "";
	const exportsList = [];
	const keys = Object.keys(mod).sort();
	for (const k of keys) {
		if (!isBenchCandidate(k, mod[k])) continue;
		if (filter.length > 0 && !k.includes(filter)) continue;
		exportsList.push(k);
	}
	writeJsonFrame(MSG_DISCOVER_OK, {
		node_version: process.version,
		exports: exportsList,
	});
}

async function handleRunTarget(req) {
	ensureHooks(req.stub_assets !== false);
	const absFile = path.resolve(req.file_path);
	const fileUrl = pathToFileURL(absFile).href;
	const mod = await import(fileUrl);

	const expName = req.export_name || "default";
	if (!(expName in mod) || mod[expName] === undefined) {
		writeJsonFrame(MSG_ERROR, {
			code: "target_not_found",
			message: "export '" + expName + "' not found in " + req.file_path,
		});
		return;
	}
	const exported = mod[expName];
	if (typeof exported !== "function" && !isDescriptor(exported)) {
		writeJsonFrame(MSG_ERROR, {
			code: "target_not_found",
			message: "export '" + expName + "' in " + req.file_path + " is not a callable function or benchmark descriptor",
		});
		return;
	}

	const desc = isDescriptor(exported) ? exported : { run: exported };
	const runFn = desc.run;
	const hasSetup = typeof desc.setup === "function";
	const hasTeardown = typeof desc.teardown === "function";

	let baseArgs = [];
	let hasArgs = false;
	if (typeof req.args_json === "string" && req.args_json.length > 0) {
		const parsed = JSON.parse(req.args_json);
		baseArgs = Array.isArray(parsed) ? parsed : [parsed];
		hasArgs = true;
	} else if (Array.isArray(desc.args)) {
		baseArgs = desc.args;
		hasArgs = true;
	} else if (desc.args !== undefined) {
		baseArgs = [desc.args];
		hasArgs = true;
	}
	const cloneArgs = !!req.clone_args;

	const warmupMs = (typeof req.warmup_ms === "number" && req.warmup_ms >= 0)
		? Math.floor(req.warmup_ms)
		: (typeof desc.warmupMs === "number" && desc.warmupMs >= 0 ? Math.floor(desc.warmupMs) : 250);
	const timeMs = req.time_ms > 0 ? req.time_ms : 500;
	const cpuMs = req.cpu_ms > 0 ? req.cpu_ms : 500;
	const allocMs = req.alloc_ms > 0 ? req.alloc_ms : 300;
	const explicitIterations = req.iterations > 0 ? req.iterations : (typeof desc.iterations === "number" && desc.iterations > 0 ? Math.floor(desc.iterations) : 0);
	const noProfile = !!req.no_profile;
	const noLeak = !!req.no_leak;
	const leakCycles = req.leak_cycles > 0 ? req.leak_cycles : 8;

	let ctx = undefined;
	if (hasSetup) {
		ctx = await desc.setup();
	}

	function invokeOnce() {
		if (hasSetup) {
			return runFn(ctx);
		}
		if (hasArgs) {
			const callArgs = cloneArgs ? structuredClone(baseArgs) : baseArgs;
			return runFn(...callArgs);
		}
		return runFn();
	}

	try {
		// Detect sync vs async on first call.
		const firstRes = invokeOnce();
		const isAsync = firstRes !== null && (typeof firstRes === "object" || typeof firstRes === "function") && typeof firstRes.then === "function";
		if (isAsync) {
			globalThis.__mimirBlackhole = await firstRes;
		} else {
			globalThis.__mimirBlackhole = firstRes;
		}

		// =====================================================================
		// Phase A: Pure Timing (ZERO inspector.Session connected!)
		// =====================================================================
		if (warmupMs > 0) {
			const minWarmupCalls = isAsync ? 5 : 20;
			const warmupStart = process.hrtime.bigint();
			const warmupBudgetNs = BigInt(warmupMs) * 1_000_000n;
			let warmupCalls = 1;
			while (warmupCalls < minWarmupCalls || (process.hrtime.bigint() - warmupStart) < warmupBudgetNs) {
				if (isAsync) {
					globalThis.__mimirBlackhole = await invokeOnce();
				} else {
					globalThis.__mimirBlackhole = invokeOnce();
				}
				warmupCalls++;
				if (warmupCalls >= 2_000_000) break;
			}
		}

		// Adaptive batch calibration: target >= 2ms per batch (clamped 1..1_000_000).
		let batchOps = 1;
		const targetBatchNs = 2_000_000n;
		if (!isAsync) {
			while (batchOps < 1_000_000) {
				const t0 = process.hrtime.bigint();
				for (let i = 0; i < batchOps; i++) {
					globalThis.__mimirBlackhole = invokeOnce();
				}
				const dt = process.hrtime.bigint() - t0;
				if (dt >= targetBatchNs) break;
				if (dt <= 0n) {
					batchOps = Math.min(1_000_000, batchOps * 10);
				} else {
					const scale = Number(targetBatchNs) / Number(dt);
					const next = Math.max(batchOps * 2, Math.ceil(batchOps * Math.min(scale * 1.25, 10)));
					batchOps = Math.min(1_000_000, next);
				}
			}
		} else {
			const t0 = process.hrtime.bigint();
			globalThis.__mimirBlackhole = await invokeOnce();
			const dt = process.hrtime.bigint() - t0;
			if (dt > 0n && dt < targetBatchNs) {
				batchOps = Math.min(1000, Math.max(1, Math.ceil(Number(targetBatchNs) / Number(dt))));
			}
		}

		const samplesNs = [];
		if (explicitIterations > 0) {
			for (let s = 0; s < explicitIterations; s++) {
				const t0 = process.hrtime.bigint();
				if (isAsync) {
					for (let i = 0; i < batchOps; i++) {
						globalThis.__mimirBlackhole = await invokeOnce();
					}
				} else {
					for (let i = 0; i < batchOps; i++) {
						globalThis.__mimirBlackhole = invokeOnce();
					}
				}
				const dt = process.hrtime.bigint() - t0;
				samplesNs.push(Number(dt) / batchOps);
			}
		} else {
			const minSamples = 30;
			const maxSamples = 200;
			const budgetNs = BigInt(timeMs) * 1_000_000n;
			const phaseAStart = process.hrtime.bigint();
			while (samplesNs.length < maxSamples) {
				const t0 = process.hrtime.bigint();
				if (isAsync) {
					for (let i = 0; i < batchOps; i++) {
						globalThis.__mimirBlackhole = await invokeOnce();
					}
				} else {
					for (let i = 0; i < batchOps; i++) {
						globalThis.__mimirBlackhole = invokeOnce();
					}
				}
				const dt = process.hrtime.bigint() - t0;
				samplesNs.push(Number(dt) / batchOps);
				if (samplesNs.length >= minSamples && (process.hrtime.bigint() - phaseAStart) >= budgetNs) {
					break;
				}
			}
		}

		// =====================================================================
		// Phase B: Profiler Pass (B1 CPU + B2 Sampling Heap + memoryUsage)
		// =====================================================================
		let cpuProfile = null;
		let heapProfile = null;
		let allocOps = 0;
		let allocDurationSec = 0;
		let memUsage = process.memoryUsage();
		let sourcemaps = {};

		if (!noProfile) {
			const session = new inspector.Session();
			session.connect();
			_profBox.fn = runFn;
			const invokeForProfile = () => {
				const fn = _profBox.fn;
				if (hasSetup) {
					return _profCall1(fn, ctx);
				}
				if (hasArgs) {
					const callArgs = cloneArgs ? structuredClone(baseArgs) : baseArgs;
					return _profCallSpread(fn, callArgs);
				}
				return _profCall0(fn);
			};
			try {
				// B1: V8 CPU Profiler (100us sampling interval)
				await sessionPost(session, "Profiler.enable");
				await sessionPost(session, "Profiler.setSamplingInterval", { interval: 100 });
				await sessionPost(session, "Profiler.start");
				const cpuBudgetNs = BigInt(cpuMs) * 1_000_000n;
				const cpuStart = process.hrtime.bigint();
				let cpuCalls = 0;
				while (cpuCalls < 10 || (process.hrtime.bigint() - cpuStart) < cpuBudgetNs) {
					if (isAsync) {
						globalThis.__mimirBlackhole = await invokeForProfile();
					} else {
						for (let i = 0; i < batchOps; i++) {
							globalThis.__mimirBlackhole = invokeForProfile();
						}
					}
					cpuCalls += isAsync ? 1 : batchOps;
					if (cpuCalls >= 50_000_000) break;
				}
				const cpuStop = await sessionPost(session, "Profiler.stop");
				cpuProfile = cpuStop && cpuStop.profile ? cpuStop.profile : null;
				await sessionPost(session, "Profiler.disable");

				// B2: V8 Sampling Heap Profiler (16 KiB interval, includes collected objects)
				await sessionPost(session, "HeapProfiler.enable");
				await sessionPost(session, "HeapProfiler.startSampling", {
					samplingInterval: 16384,
					includeObjectsCollectedByMajorGC: true,
					includeObjectsCollectedByMinorGC: true,
				});
				const allocBudgetNs = BigInt(allocMs) * 1_000_000n;
				const allocStart = process.hrtime.bigint();
				while (allocOps < 10 || (process.hrtime.bigint() - allocStart) < allocBudgetNs) {
					if (isAsync) {
						globalThis.__mimirBlackhole = await invokeForProfile();
						allocOps += 1;
					} else {
						for (let i = 0; i < batchOps; i++) {
							globalThis.__mimirBlackhole = invokeForProfile();
						}
						allocOps += batchOps;
					}
					if (allocOps >= 50_000_000) break;
				}
				allocDurationSec = Number(process.hrtime.bigint() - allocStart) / 1e9;
				const heapStop = await sessionPost(session, "HeapProfiler.stopSampling");
				heapProfile = heapStop && heapStop.profile ? heapStop.profile : null;
				await sessionPost(session, "HeapProfiler.disable");
			} finally {
				_profBox.fn = _profDummies[0];
				session.disconnect();
			}
			memUsage = process.memoryUsage();
			sourcemaps = collectReferencedSourceMaps(cpuProfile, heapProfile);
		}

		// =====================================================================
		// Phase C: Leak Check (2 unrecorded warmup cycles + N measured cycles)
		// =====================================================================
		let leakRan = false;
		let leakOpsPerCycle = 0;
		const leakHeapSeries = [];
		const leakExternalSeries = [];

		if (!noLeak && typeof globalThis.gc === "function") {
			leakRan = true;
			const avgNs = samplesNs.length > 0
				? samplesNs.reduce((a, b) => a + b, 0) / samplesNs.length
				: 1_000_000;
			// Target ~50ms per cycle, clamped 1..10_000 ops/cycle.
			const estOps = avgNs > 0 ? Math.round(50_000_000 / avgNs) : 100;
			leakOpsPerCycle = Math.max(1, Math.min(10_000, estOps));

			const totalCycles = 2 + leakCycles;
			for (let c = 0; c < totalCycles; c++) {
				if (isAsync) {
					for (let i = 0; i < leakOpsPerCycle; i++) {
						globalThis.__mimirBlackhole = await invokeOnce();
					}
				} else {
					for (let i = 0; i < leakOpsPerCycle; i++) {
						globalThis.__mimirBlackhole = invokeOnce();
					}
				}
				globalThis.__mimirBlackhole = undefined;
				await Promise.resolve();
				globalThis.gc();
				globalThis.gc();
				if (c >= 2) {
					const m = process.memoryUsage();
					leakHeapSeries.push(m.heapUsed);
					// process.memoryUsage().external already includes arrayBuffers in Node/V8.
					leakExternalSeries.push(m.external || 0);
				}
			}
		}

		writeJsonFrame(MSG_RUN_OK, {
			node_version: process.version,
			worker_url: import.meta.url,
			is_async: isAsync,
			batch_ops: batchOps,
			samples_ns: samplesNs,
			cpu_profile: cpuProfile,
			heap_profile: heapProfile,
			alloc_ops: allocOps,
			alloc_duration_sec: allocDurationSec,
			memory: {
				rss: memUsage.rss || 0,
				heap_used: memUsage.heapUsed || 0,
				external: memUsage.external || 0,
				array_buffers: memUsage.arrayBuffers || 0,
			},
			leak: {
				ran: leakRan,
				cycles: leakCycles,
				ops_per_cycle: leakOpsPerCycle,
				heap_series: leakHeapSeries,
				external_series: leakExternalSeries,
			},
			sourcemaps,
		});
	} finally {
		if (hasTeardown) {
			await desc.teardown(ctx);
		}
	}
}

async function main() {
	while (true) {
		const frame = readFrame();
		if (!frame) break;
		if (frame.type === MSG_SHUTDOWN) break;
		try {
			const req = frame.payload.length > 0 ? JSON.parse(frame.payload.toString("utf8")) : {};
			if (frame.type === MSG_DISCOVER) {
				await handleDiscover(req);
			} else if (frame.type === MSG_RUN_TARGET) {
				await handleRunTarget(req);
			} else {
				writeJsonFrame(MSG_ERROR, { message: "Unknown MMPF message type: " + frame.type });
			}
		} catch (err) {
			const msg = err && err.stack ? String(err.stack) : String(err);
			writeJsonFrame(MSG_ERROR, { message: msg });
		}
	}
}

main().catch((err) => {
	try {
		writeJsonFrame(MSG_ERROR, { message: err && err.stack ? String(err.stack) : String(err) });
	} catch {
		// ignore
	}
	process.exit(1);
});
`
