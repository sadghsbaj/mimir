#+vet explicit-allocators
package fuzz

// Self-contained zero-dependency Node.js / V8 ESM worker embedded directly into Mimir.
// Communicates over dedicated FD 3 (command input) and FD 4 (binary reply output) using "MMFZ" frames
// so target stdout/stderr (FD 1 / FD 2) never corrupt framing.
WORKER_JS_SOURCE :: `import fs from "node:fs";
import path from "node:path";
import module from "node:module";
import inspector from "node:inspector";
import { pathToFileURL, fileURLToPath } from "node:url";

const MAGIC0 = 0x4d; // 'M'
const MAGIC1 = 0x4d; // 'M'
const MAGIC2 = 0x46; // 'F'
const MAGIC3 = 0x5a; // 'Z'

const MSG_INIT = 1;
const MSG_RUN_BATCH = 2;
const MSG_SHUTDOWN = 3;
const MSG_INIT_OK = 101;
const MSG_INIT_ERR = 102;
const MSG_BATCH_RESULT = 103;

const ORACLE_NONE = 0;
const ORACLE_THREW_ERROR = 1;
const ORACLE_ASYNC_REJECTION = 2;
const ORACLE_PROTO_POLLUTION = 4;

const CMD_FD = 3;
const REP_FD = 4;

const textDecoder = new TextDecoder("utf-8");
const textEncoder = new TextEncoder();

const BUILTIN_ERROR_NAMES = new Set([
	"Error",
	"TypeError",
	"RangeError",
	"ReferenceError",
	"SyntaxError",
	"URIError",
	"EvalError",
	"AggregateError",
	"AssertionError",
	"DOMException",
]);

const ASSET_EXTS = new Set([
	".css", ".scss", ".sass", ".less", ".styl",
	".svg", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".avif", ".ico",
	".woff", ".woff2", ".ttf", ".eot", ".otf",
	".mp3", ".mp4", ".wav", ".ogg", ".webm", ".wasm",
]);

const TS_EXTS = new Set([".ts", ".mts", ".cts", ".tsx"]);

function readExact(fd, len) {
	const buf = Buffer.allocUnsafe(len);
	let off = 0;
	while (off < len) {
		let n = 0;
		try {
			n = fs.readSync(fd, buf, off, len - off, null);
		} catch (e) {
			if (e && (e.code === "EINTR" || e.code === "EAGAIN")) {
				continue;
			}
			return null;
		}
		if (n === 0) {
			return null;
		}
		off += n;
	}
	return buf;
}

function writeExact(fd, buf) {
	let off = 0;
	while (off < buf.length) {
		try {
			const n = fs.writeSync(fd, buf, off, buf.length - off);
			if (n <= 0) {
				break;
			}
			off += n;
		} catch (e) {
			if (e && (e.code === "EINTR" || e.code === "EAGAIN")) {
				continue;
			}
			throw e;
		}
	}
}

function readFrame() {
	const hdr = readExact(CMD_FD, 12);
	if (!hdr) return null;
	if (hdr[0] !== MAGIC0 || hdr[1] !== MAGIC1 || hdr[2] !== MAGIC2 || hdr[3] !== MAGIC3) {
		throw new Error("Invalid MMFZ frame magic");
	}
	const type = hdr[4];
	const payloadLen = hdr.readUInt32LE(8);
	const payload = payloadLen > 0 ? readExact(CMD_FD, payloadLen) : Buffer.alloc(0);
	if (payloadLen > 0 && !payload) return null;
	return { type, payload };
}

function writeFrame(type, payloadBuf) {
	const p = payloadBuf || Buffer.alloc(0);
	const frame = Buffer.allocUnsafe(12 + p.length);
	frame[0] = MAGIC0;
	frame[1] = MAGIC1;
	frame[2] = MAGIC2;
	frame[3] = MAGIC3;
	frame[4] = type;
	frame[5] = 0;
	frame[6] = 0;
	frame[7] = 0;
	frame.writeUInt32LE(p.length, 8);
	if (p.length > 0) {
		p.copy(frame, 12);
	}
	writeExact(REP_FD, frame);
}

function writeJsonFrame(type, obj) {
	writeFrame(type, Buffer.from(JSON.stringify(obj), "utf8"));
}

// =============================================================================
// Compact Binary Wire Decoder (Fresh JS Values on Every Call!)
// =============================================================================

function decodeWireArgs(buf, startOff, endOff) {
	const dv = new DataView(buf.buffer, buf.byteOffset + startOff, endOff - startOff);
	const bytes = new Uint8Array(buf.buffer, buf.byteOffset + startOff, endOff - startOff);
	let pos = 0;

	function readVal(depth) {
		if (depth > 32 || pos >= bytes.length) return undefined;
		const tag = bytes[pos++];
		switch (tag) {
			case 0: return undefined;
			case 1: return null;
			case 2: return bytes[pos++] !== 0;
			case 3: {
				const lo = dv.getUint32(pos, true);
				const hi = dv.getInt32(pos + 4, true);
				pos += 8;
				return lo + hi * 4294967296;
			}
			case 4: {
				const v = dv.getFloat64(pos, true);
				pos += 8;
				return v;
			}
			case 5: {
				const n = dv.getUint32(pos, true);
				pos += 4;
				const s = textDecoder.decode(bytes.subarray(pos, pos + n));
				pos += n;
				return s;
			}
			case 6: {
				const n = dv.getUint32(pos, true);
				pos += 4;
				const copy = new Uint8Array(n);
				copy.set(bytes.subarray(pos, pos + n));
				pos += n;
				return copy;
			}
			case 7: {
				const n = dv.getUint32(pos, true);
				pos += 4;
				const arr = new Array(n);
				for (let i = 0; i < n; i++) arr[i] = readVal(depth + 1);
				return arr;
			}
			case 8: {
				const n = dv.getUint32(pos, true);
				pos += 4;
				const obj = {};
				for (let i = 0; i < n; i++) {
					const klen = dv.getUint32(pos, true);
					pos += 4;
					const key = textDecoder.decode(bytes.subarray(pos, pos + klen));
					pos += klen;
					const val = readVal(depth + 1);
					// Define own enumerable property cleanly even when key === "__proto__".
					Object.defineProperty(obj, key, {
						value: val,
						enumerable: true,
						writable: true,
						configurable: true,
					});
				}
				return obj;
			}
			case 9: {
				const n = dv.getUint32(pos, true);
				pos += 4;
				const m = new Map();
				for (let i = 0; i < n; i++) {
					const k = readVal(depth + 1);
					const v = readVal(depth + 1);
					m.set(k, v);
				}
				return m;
			}
			case 10: {
				const n = dv.getUint32(pos, true);
				pos += 4;
				const s = new Set();
				for (let i = 0; i < n; i++) s.add(readVal(depth + 1));
				return s;
			}
			case 11: {
				const ms = dv.getFloat64(pos, true);
				pos += 8;
				return new Date(ms);
			}
			case 12: {
				const n = dv.getUint32(pos, true);
				pos += 4;
				const s = textDecoder.decode(bytes.subarray(pos, pos + n));
				pos += n;
				return BigInt(s || "0");
			}
			default:
				return undefined;
		}
	}

	if (bytes.length < 2) return [];
	const argCount = dv.getUint16(0, true);
	pos = 2;
	const args = new Array(argCount);
	for (let i = 0; i < argCount; i++) {
		args[i] = readVal(0);
	}
	return args;
}

// =============================================================================
// Prototype Pollution Oracle (Own Keys + Property Descriptor Snapshot)
// =============================================================================

const WATCHED_PROTOS = [
	{ name: "Object.prototype", proto: Object.prototype },
	{ name: "Array.prototype", proto: Array.prototype },
	{ name: "Function.prototype", proto: Function.prototype },
];

function snapshotPrototypes() {
	return WATCHED_PROTOS.map(({ name, proto }) => {
		const keys = Reflect.ownKeys(proto);
		const map = new Map();
		for (const k of keys) {
			map.set(k, Object.getOwnPropertyDescriptor(proto, k));
		}
		return { name, proto, keyCount: keys.length, map };
	});
}

function checkPrototypePollution(snaps) {
	for (let i = 0; i < snaps.length; i++) {
		const snap = snaps[i];
		const curKeys = Reflect.ownKeys(snap.proto);
		if (curKeys.length !== snap.keyCount) {
			for (const k of curKeys) {
				if (!snap.map.has(k)) {
					return { target: snap.name, key: String(k) };
				}
			}
			for (const k of snap.map.keys()) {
				if (!Object.prototype.hasOwnProperty.call(snap.proto, k)) {
					return { target: snap.name, key: String(k) };
				}
			}
		}
		for (let j = 0; j < curKeys.length; j++) {
			const k = curKeys[j];
			const orig = snap.map.get(k);
			if (!orig) {
				return { target: snap.name, key: String(k) };
			}
			const cur = Object.getOwnPropertyDescriptor(snap.proto, k);
			if (
				!cur ||
				!Object.is(cur.value, orig.value) ||
				cur.get !== orig.get ||
				cur.set !== orig.set ||
				cur.writable !== orig.writable ||
				cur.enumerable !== orig.enumerable ||
				cur.configurable !== orig.configurable
			) {
				return { target: snap.name, key: String(k) };
			}
		}
	}
	return null;
}

// =============================================================================
// Error Classification (allowThrows Policy)
// =============================================================================

function parseAllowThrows(policyStr) {
	const raw = (policyStr || "").trim();
	if (raw === "" || raw === "none") return { mode: "none", names: null };
	if (raw === "all") return { mode: "all", names: null };
	if (raw === "custom") return { mode: "custom", names: null };
	const set = new Set();
	for (const part of raw.split(",")) {
		const trimmed = part.trim();
		if (trimmed.length > 0) set.add(trimmed);
	}
	return { mode: "list", names: set };
}

function extractErrorInfo(err) {
	if (err instanceof Error || (err && typeof err === "object")) {
		const ctorName = err.constructor && typeof err.constructor.name === "string" ? err.constructor.name : "";
		const name = typeof err.name === "string" && err.name.length > 0 ? err.name : (ctorName || "Error");
		const message = typeof err.message === "string" ? err.message : String(err);
		const stack = typeof err.stack === "string" ? err.stack : "";
		return { name, ctorName, message, stack };
	}
	return { name: "ThrownValue", ctorName: "", message: String(err), stack: "" };
}

function isErrorAllowed(info, policy) {
	if (policy.mode === "all") return true;
	if (policy.mode === "none") return false;
	if (policy.mode === "custom") {
		if (BUILTIN_ERROR_NAMES.has(info.name)) return false;
		if (info.ctorName && BUILTIN_ERROR_NAMES.has(info.ctorName)) return false;
		return info.name !== "ThrownValue" && info.name.length > 0;
	}
	return policy.names.has(info.name) || (info.ctorName.length > 0 && policy.names.has(info.ctorName));
}

// =============================================================================
// V8 Profiler.takePreciseCoverage + unhitHoles Zero-to-Nonzero Promotion
// =============================================================================

function aflBucket(count) {
	if (count <= 0) return 0;
	if (count <= 3) return count;
	if (count <= 7) return 4;
	if (count <= 15) return 5;
	if (count <= 31) return 6;
	if (count <= 127) return 7;
	return 8;
}

function fnv1aStr(s) {
	let h = 2166136261 >>> 0;
	for (let i = 0; i < s.length; i++) {
		h ^= s.charCodeAt(i);
		h = Math.imul(h, 16777619) >>> 0;
	}
	return h;
}

function hashEdge(urlHash, startOffset, endOffset) {
	let h = urlHash;
	h ^= startOffset >>> 0;
	h = Math.imul(h, 16777619) >>> 0;
	h ^= endOffset >>> 0;
	h = Math.imul(h, 16777619) >>> 0;
	return h >>> 0;
}

// Persistent per-script known branch holes: url -> Map<"start:end", { start, end, edgeId }>
const knownHolesByUrl = new Map();
const urlHashCache = new Map();

function getUrlHash(url) {
	let h = urlHashCache.get(url);
	if (h === undefined) {
		h = fnv1aStr(url);
		urlHashCache.set(url, h);
	}
	return h;
}

function collectCoverageEdges(covResult, workspaceUrlPrefix, selfUrl, emitEdges) {
	const outEdges = []; // flat [edgeId, bucket, edgeId, bucket, ...]
	if (!covResult || !Array.isArray(covResult.result)) return outEdges;

	const scripts = covResult.result;
	for (let si = 0; si < scripts.length; si++) {
		const script = scripts[si];
		const url = script.url;
		if (!url || !url.startsWith(workspaceUrlPrefix)) continue;
		if (url === selfUrl || url.includes("/node_modules/")) continue;

		const urlHash = getUrlHash(url);
		let scriptHoles = knownHolesByUrl.get(url);
		if (!scriptHoles) {
			scriptHoles = new Map();
			knownHolesByUrl.set(url, scriptHoles);
		}

		const zeroRanges = [];
		const hitRanges = [];
		const seenEdgeThisBatch = new Map(); // edgeId -> maxBucket

		const funcs = script.functions;
		for (let fi = 0; fi < funcs.length; fi++) {
			const ranges = funcs[fi].ranges;
			if (!ranges || ranges.length === 0) continue;

			// O(R) stack sweep over V8's pre-sorted nested coverage ranges.
			const stack = [];
			for (let ri = 0; ri < ranges.length; ri++) {
				const r = ranges[ri];
				while (stack.length > 0 && stack[stack.length - 1].endOffset <= r.startOffset) {
					stack.pop();
				}
				const edgeId = hashEdge(urlHash, r.startOffset, r.endOffset);
				if (r.count === 0) {
					zeroRanges.push(r);
					const hk = r.startOffset + ":" + r.endOffset;
					if (!scriptHoles.has(hk)) {
						scriptHoles.set(hk, { start: r.startOffset, end: r.endOffset, edgeId });
					}
				} else {
					hitRanges.push(r);
					if (emitEdges) {
						const b = aflBucket(r.count);
						const prev = seenEdgeThisBatch.get(edgeId) || 0;
						if (b > prev) seenEdgeThisBatch.set(edgeId, b);
					}
				}
				stack.push(r);
			}
		}

		// Zero-to-nonzero promotion: if a previously seen unhit hole is NOT enclosed by any
		// current count===0 range AND IS enclosed by an active count>0 range, synthesize a hit!
		if (emitEdges && scriptHoles.size > 0 && hitRanges.length > 0) {
			for (const hole of scriptHoles.values()) {
				let stillZero = false;
				for (let zi = 0; zi < zeroRanges.length; zi++) {
					const z = zeroRanges[zi];
					if (z.startOffset <= hole.start && z.endOffset >= hole.end) {
						stillZero = true;
						break;
					}
				}
				if (stillZero) continue;

				let bestCount = 0;
				let bestSpan = Infinity;
				for (let hi = 0; hi < hitRanges.length; hi++) {
					const hr = hitRanges[hi];
					if (hr.startOffset <= hole.start && hr.endOffset >= hole.end) {
						const span = hr.endOffset - hr.startOffset;
						if (span < bestSpan) {
							bestSpan = span;
							bestCount = hr.count;
						}
					}
				}
				if (bestCount > 0) {
					const b = aflBucket(bestCount);
					const prev = seenEdgeThisBatch.get(hole.edgeId) || 0;
					if (b > prev) seenEdgeThisBatch.set(hole.edgeId, b);
				}
			}
		}

		if (emitEdges) {
			for (const [edgeId, bucket] of seenEdgeThisBatch.entries()) {
				outEdges.push(edgeId, bucket);
			}
		}
	}
	return outEdges;
}

// =============================================================================
// Binary Batch Reply Encoder
// =============================================================================

function encodeBatchReply(crashed, oracle, executedCount, flatEdges, errInfo, pollution) {
	const edgeCount = flatEdges.length >>> 1;
	const encName = crashed && errInfo ? textEncoder.encode(errInfo.name || "") : null;
	const encMsg = crashed && errInfo ? textEncoder.encode(errInfo.message || "") : null;
	const encStack = crashed && errInfo ? textEncoder.encode(errInfo.stack || "") : null;
	const encPTarget = crashed && pollution ? textEncoder.encode(pollution.target || "") : null;
	const encPKey = crashed && pollution ? textEncoder.encode(pollution.key || "") : null;

	let size = 10 + edgeCount * 5;
	if (crashed) {
		size += 20;
		if (encName) size += encName.length;
		if (encMsg) size += encMsg.length;
		if (encStack) size += encStack.length;
		if (encPTarget) size += encPTarget.length;
		if (encPKey) size += encPKey.length;
	}

	const out = Buffer.allocUnsafe(size);
	let off = 0;
	out[off++] = crashed ? 1 : 0;
	out[off++] = oracle;
	out.writeUInt32LE(executedCount >>> 0, off); off += 4;
	out.writeUInt32LE(edgeCount >>> 0, off); off += 4;

	for (let i = 0; i < flatEdges.length; i += 2) {
		out.writeUInt32LE(flatEdges[i] >>> 0, off); off += 4;
		out[off++] = flatEdges[i + 1] & 0xff;
	}

	if (crashed) {
		const writeStr = (bytes) => {
			if (!bytes || bytes.length === 0) {
				out.writeUInt32LE(0, off); off += 4;
				return;
			}
			out.writeUInt32LE(bytes.length >>> 0, off); off += 4;
			Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).copy(out, off);
			off += bytes.length;
		};
		writeStr(encName);
		writeStr(encMsg);
		writeStr(encStack);
		writeStr(encPTarget);
		writeStr(encPKey);
	}
	return out;
}

// =============================================================================
// Worker Main Loop
// =============================================================================

let pendingUnhandled = null;
process.on("unhandledRejection", (reason) => {
	if (pendingUnhandled === null) {
		pendingUnhandled = reason !== undefined ? reason : new Error("Unhandled Promise rejection");
	}
});

async function main() {
	const selfUrl = import.meta.url;

	// 1. Read MSG_INIT frame.
	const initFrame = readFrame();
	if (!initFrame || initFrame.type !== MSG_INIT) {
		process.exit(1);
	}

	let cfg;
	try {
		cfg = JSON.parse(initFrame.payload.toString("utf8"));
	} catch (e) {
		writeJsonFrame(MSG_INIT_ERR, { code: "bad_init_json", message: String(e), stack: "" });
		process.exit(1);
	}

	const hasRegisterHooks = typeof module.registerHooks === "function";
	const hasStripTypes = typeof module.stripTypeScriptTypes === "function";

	// Build O(1) lookup tables from Mimir's workspace-only non-.d.ts resolveMap.
	const resolveMap = new Map();
	if (Array.isArray(cfg.resolveEdges)) {
		for (const edge of cfg.resolveEdges) {
			resolveMap.set(edge.from + "\0" + edge.spec, edge.target);
		}
	}
	const fileFormats = new Map();
	if (Array.isArray(cfg.fileFormats)) {
		for (const ff of cfg.fileFormats) {
			fileFormats.set(ff.file, ff.format);
		}
	}

	const inferFormat = (filePath) => {
		const mapped = fileFormats.get(filePath);
		if (mapped) return mapped;
		if (filePath.endsWith(".cjs") || filePath.endsWith(".cts")) return "commonjs";
		return "module";
	};

	const projectRoot = cfg.projectRoot || path.dirname(cfg.targetPath);
	const resolvedRoot = path.resolve(projectRoot);
	const rootWithSep = resolvedRoot.endsWith(path.sep) ? resolvedRoot : resolvedRoot + path.sep;
	const workspaceUrlPrefix = pathToFileURL(rootWithSep).href;

	if (hasRegisterHooks) {
		module.registerHooks({
			resolve(specifier, context, nextResolve) {
				if (cfg.stubAssets) {
					const cleanSpec = specifier.split("?")[0].split("#")[0];
					const ext = path.extname(cleanSpec).toLowerCase();
					if (ASSET_EXTS.has(ext)) {
						return {
							shortCircuit: true,
							url: "mimir-stub:" + encodeURIComponent(specifier),
							format: "module",
						};
					}
				}
				if (context && context.parentURL && context.parentURL.startsWith("file://")) {
					const parentPath = fileURLToPath(context.parentURL);
					const mapped = resolveMap.get(parentPath + "\0" + specifier);
					if (mapped) {
						return {
							shortCircuit: true,
							url: pathToFileURL(mapped).href,
							format: inferFormat(mapped),
						};
					}
				}
				return nextResolve(specifier, context);
			},
			load(url, context, nextLoad) {
				if (url.startsWith("mimir-stub:")) {
					return {
						shortCircuit: true,
						format: "module",
						source: "export default '';",
					};
				}
				if (url.startsWith("file://")) {
					const filePath = fileURLToPath(url);
					const ext = path.extname(filePath).toLowerCase();
					if (TS_EXTS.has(ext) && !filePath.includes(path.sep + "node_modules" + path.sep)) {
						if (!hasStripTypes) {
							throw new Error("Node runtime lacks module.stripTypeScriptTypes");
						}
						const raw = fs.readFileSync(filePath, "utf8");
						const stripped = module.stripTypeScriptTypes(raw, {
							mode: "transform",
							sourceUrl: url,
						});
						return {
							shortCircuit: true,
							format: inferFormat(filePath),
							source: stripped,
						};
					}
				}
				return nextLoad(url, context);
			},
		});
	}

	// 2. Start V8 precise coverage BEFORE importing target module so all function ranges are tracked.
	const session = new inspector.Session();
	session.connect();
	const post = (method, params) => new Promise((res, rej) => {
		session.post(method, params, (err, r) => (err ? rej(err) : res(r)));
	});

	let targetFn = null;
	let dynamicParams = null;

	try {
		await post("Profiler.enable");
		await post("Profiler.startPreciseCoverage", { callCount: true, detailed: true });

		const targetUrl = pathToFileURL(cfg.targetPath).href;
		const mod = await import(targetUrl);

		let exported = cfg.exportName === "default" ? mod.default : mod[cfg.exportName];
		if (exported === undefined && mod.default && typeof mod.default === "object") {
			exported = mod.default[cfg.exportName];
		}

		if (typeof exported === "function") {
			targetFn = exported;
		} else if (exported && typeof exported === "object" && typeof exported.run === "function") {
			targetFn = exported.run.bind(exported);
			if (Array.isArray(exported.params)) {
				dynamicParams = exported.params;
			}
		} else {
			writeJsonFrame(MSG_INIT_ERR, {
				code: "export_not_callable",
				message: "Export '" + cfg.exportName + "' is not a callable function or { params, run } descriptor",
				stack: "",
			});
			process.exit(1);
		}

		// Baseline coverage snapshot: discards module-init counts and seeds knownHoles for top-level functions.
		const baseline = await post("Profiler.takePreciseCoverage");
		collectCoverageEdges(baseline, workspaceUrlPrefix, selfUrl, false);
	} catch (e) {
		const info = extractErrorInfo(e);
		writeJsonFrame(MSG_INIT_ERR, {
			code: "import_error",
			message: info.name + ": " + info.message,
			stack: info.stack,
		});
		process.exit(1);
	}

	const protoSnaps = snapshotPrototypes();
	const allowPolicy = parseAllowThrows(cfg.allowThrows);

	writeJsonFrame(MSG_INIT_OK, {
		ok: true,
		nodeVersion: process.version,
		hasRegisterHooks,
		hasStripTypes,
		dynamicParams,
	});

	// 3. Hot binary execution loop.
	while (true) {
		const frame = readFrame();
		if (!frame || frame.type === MSG_SHUTDOWN) {
			break;
		}
		if (frame.type !== MSG_RUN_BATCH) {
			continue;
		}

		const p = frame.payload;
		if (p.length < 5) {
			writeFrame(MSG_BATCH_RESULT, encodeBatchReply(false, ORACLE_NONE, 0, [], null, null));
			continue;
		}

		const wantCoverage = p[0] !== 0;
		const count = p.readUInt32LE(1);
		let off = 5;

		let crashed = false;
		let oracle = ORACLE_NONE;
		let executed = 0;
		let errInfo = null;
		let pollution = null;

		for (let i = 0; i < count; i++) {
			if (off + 4 > p.length) break;
			const itemLen = p.readUInt32LE(off);
			off += 4;
			const itemStart = off;
			const itemEnd = off + itemLen;
			off = itemEnd;
			if (itemEnd > p.length) break;

			// Raw wire re-decode on EVERY call so mutated JS objects never leak between executions.
			const args = decodeWireArgs(p, itemStart, itemEnd);
			pendingUnhandled = null;

			try {
				const ret = targetFn(...args);
				if (ret !== null && ret !== undefined && (typeof ret === "object" || typeof ret === "function") && typeof ret.then === "function") {
					try {
						await ret;
					} catch (rejErr) {
						const info = extractErrorInfo(rejErr);
						if (!isErrorAllowed(info, allowPolicy)) {
							crashed = true;
							oracle = ORACLE_ASYNC_REJECTION;
							errInfo = info;
							executed = i;
							break;
						}
					}
				}
			} catch (syncErr) {
				const info = extractErrorInfo(syncErr);
				if (!isErrorAllowed(info, allowPolicy)) {
					crashed = true;
					oracle = ORACLE_THREW_ERROR;
					errInfo = info;
					executed = i;
					break;
				}
			}

			if (pendingUnhandled !== null) {
				const info = extractErrorInfo(pendingUnhandled);
				pendingUnhandled = null;
				if (!isErrorAllowed(info, allowPolicy)) {
					crashed = true;
					oracle = ORACLE_ASYNC_REJECTION;
					errInfo = info;
					executed = i;
					break;
				}
			}

			const pol = checkPrototypePollution(protoSnaps);
			if (pol !== null) {
				crashed = true;
				oracle = ORACLE_PROTO_POLLUTION;
				pollution = pol;
				errInfo = {
					name: "PrototypePollutionError",
					message: "Mutated " + pol.target + "." + pol.key,
					stack: "",
				};
				executed = i;
				break;
			}

			executed = i + 1;
		}

		let flatEdges = [];
		if (wantCoverage && !crashed) {
			try {
				const cov = await post("Profiler.takePreciseCoverage");
				flatEdges = collectCoverageEdges(cov, workspaceUrlPrefix, selfUrl, true);
			} catch {
				flatEdges = [];
			}
		}

		writeFrame(MSG_BATCH_RESULT, encodeBatchReply(crashed, oracle, executed, flatEdges, errInfo, pollution));
	}

	try {
		session.disconnect();
	} catch {
		// ignore
	}
	process.exit(0);
}

main().catch((err) => {
	const info = extractErrorInfo(err);
	try {
		writeJsonFrame(MSG_INIT_ERR, {
			code: "worker_fatal",
			message: info.name + ": " + info.message,
			stack: info.stack,
		});
	} catch {
		// ignore
	}
	process.exit(1);
});
`
