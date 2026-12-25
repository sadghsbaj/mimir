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

// =============================================================================
// Primordials Captured BEFORE Target Code Loads (Immune to Prototype Pollution)
// =============================================================================

const ReflectOwnKeys = Reflect.ownKeys;
const ObjGetOwnPropertyDescriptor = Object.getOwnPropertyDescriptor;
const ObjDefineProperty = Object.defineProperty;
const ObjIs = Object.is;
const ObjHasOwn = Object.hasOwn;
const ObjGetPrototypeOf = Object.getPrototypeOf;
const ObjProtoIsPrototypeOf = Object.prototype.isPrototypeOf;
const FnCall = Function.prototype.call;
const StrCharCodeAt = String.prototype.charCodeAt;
const ArrIsArray = Array.isArray;
const ArrSlice = Array.prototype.slice;
const MapCtor = Map;
const MapGet = Map.prototype.get;
const MapSet = Map.prototype.set;
const MapHas = Map.prototype.has;
const SetCtor = Set;
const SetAdd = Set.prototype.add;
const SetHas = Set.prototype.has;
const SymToString = Symbol.prototype.toString;
const ErrProto = Error.prototype;
const ErrIsError = typeof Error.isError === "function" ? Error.isError : null;
const BigIntCtor = BigInt;
const DateCtor = Date;
const Uint8ArrayCtor = Uint8Array;
const JsonStringify = JSON.stringify;
const PromiseCtor = Promise;
const PromiseResolve = Promise.resolve.bind(Promise);
const SetImmediate = globalThis.setImmediate;
const SetTimeout = globalThis.setTimeout;
const ClearTimeout = globalThis.clearTimeout;
const GetActiveResourcesInfo = typeof process.getActiveResourcesInfo === "function" ? process.getActiveResourcesInfo.bind(process) : null;

const MAGIC0 = 0x4d; // 'M'
const MAGIC1 = 0x4d; // 'M'
const MAGIC2 = 0x46; // 'F'
const MAGIC3 = 0x5a; // 'Z'
const MAX_FRAME_BYTES = 32 * 1024 * 1024;
const MAX_WIRE_ELEMS = 65536;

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

const BUILTIN_ERROR_NAMES = new SetCtor([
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

const ASSET_EXTS = new SetCtor([
	".css", ".scss", ".sass", ".less", ".styl",
	".svg", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".avif", ".ico",
	".woff", ".woff2", ".ttf", ".eot", ".otf",
	".mp3", ".mp4", ".wav", ".ogg", ".webm", ".wasm",
]);

const TS_EXTS = new SetCtor([".ts", ".mts", ".cts"]);

function keyToSafeString(k) {
	if (typeof k === "string") return k;
	if (typeof k === "symbol") {
		try {
			return FnCall.call(SymToString, k);
		} catch {
			return "Symbol(?)";
		}
	}
	try {
		return "" + k;
	} catch {
		return "<unprintable>";
	}
}

function isAsciiJsIdent(s) {
	if (typeof s !== "string" || s.length === 0) return false;
	const c0 = FnCall.call(StrCharCodeAt, s, 0);
	const ok0 =
		(c0 >= 65 && c0 <= 90) ||
		(c0 >= 97 && c0 <= 122) ||
		c0 === 95 ||
		c0 === 36;
	if (!ok0) return false;
	for (let i = 1; i < s.length; i++) {
		const c = FnCall.call(StrCharCodeAt, s, i);
		const ok =
			(c >= 65 && c <= 90) ||
			(c >= 97 && c <= 122) ||
			(c >= 48 && c <= 57) ||
			c === 95 ||
			c === 36;
		if (!ok) return false;
	}
	return true;
}

function formatProtoProp(protoName, key) {
	if (isAsciiJsIdent(key)) {
		return protoName + "." + key;
	}
	const safeKey = typeof key === "string" ? key : keyToSafeString(key);
	let quoted;
	try {
		quoted = JsonStringify(safeKey);
	} catch {
		quoted = '""';
	}
	if (typeof quoted !== "string") {
		quoted = '""';
	}
	return protoName + "[" + quoted + "]";
}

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
				throw new Error("Short zero write on IPC reply FD");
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
	if (payloadLen > MAX_FRAME_BYTES) {
		throw new Error("MMFZ frame exceeds 32 MiB limit");
	}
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
// Compact Binary Wire Decoder (Strict Bounds Checks + Fresh Values Every Call)
// =============================================================================

function decodeWireArgs(buf, startOff, endOff) {
	const totalLen = endOff - startOff;
	if (totalLen < 2) return [];
	const dv = new DataView(buf.buffer, buf.byteOffset + startOff, totalLen);
	const bytes = new Uint8ArrayCtor(buf.buffer, buf.byteOffset + startOff, totalLen);
	let pos = 0;
	let budget = MAX_WIRE_ELEMS;

	function readVal(depth) {
		if (depth > 32 || budget <= 0 || pos >= bytes.length) return undefined;
		budget--;
		const tag = bytes[pos++];
		switch (tag) {
			case 0: return undefined;
			case 1: return null;
			case 2: {
				if (pos + 1 > bytes.length) return false;
				return bytes[pos++] !== 0;
			}
			case 3: {
				if (pos + 8 > bytes.length) return 0;
				const lo = dv.getUint32(pos, true);
				const hi = dv.getInt32(pos + 4, true);
				pos += 8;
				return lo + hi * 4294967296;
			}
			case 4: {
				if (pos + 8 > bytes.length) return 0;
				const v = dv.getFloat64(pos, true);
				pos += 8;
				return v;
			}
			case 5: {
				if (pos + 4 > bytes.length) return "";
				const n = dv.getUint32(pos, true);
				pos += 4;
				if (n > bytes.length - pos) return "";
				const s = textDecoder.decode(bytes.subarray(pos, pos + n));
				pos += n;
				return s;
			}
			case 6: {
				if (pos + 4 > bytes.length) return new Uint8ArrayCtor(0);
				const n = dv.getUint32(pos, true);
				pos += 4;
				if (n > bytes.length - pos) return new Uint8ArrayCtor(0);
				const copy = new Uint8ArrayCtor(n);
				copy.set(bytes.subarray(pos, pos + n));
				pos += n;
				return copy;
			}
			case 7: {
				if (pos + 4 > bytes.length) return [];
				const n = dv.getUint32(pos, true);
				pos += 4;
				if (n > MAX_WIRE_ELEMS || n > bytes.length - pos || n > budget) return [];
				const arr = new Array(n);
				for (let i = 0; i < n; i++) arr[i] = readVal(depth + 1);
				return arr;
			}
			case 8: {
				if (pos + 4 > bytes.length) return {};
				const n = dv.getUint32(pos, true);
				pos += 4;
				if (n > MAX_WIRE_ELEMS || n * 5 > bytes.length - pos || n > budget) return {};
				const obj = {};
				for (let i = 0; i < n; i++) {
					if (pos + 4 > bytes.length) break;
					const klen = dv.getUint32(pos, true);
					pos += 4;
					if (klen > bytes.length - pos) break;
					const key = textDecoder.decode(bytes.subarray(pos, pos + klen));
					pos += klen;
					const val = readVal(depth + 1);
					ObjDefineProperty(obj, key, {
						value: val,
						enumerable: true,
						writable: true,
						configurable: true,
					});
				}
				return obj;
			}
			case 9: {
				if (pos + 4 > bytes.length) return new MapCtor();
				const n = dv.getUint32(pos, true);
				pos += 4;
				if (n > MAX_WIRE_ELEMS || n * 2 > bytes.length - pos || n * 2 > budget) return new MapCtor();
				const m = new MapCtor();
				for (let i = 0; i < n; i++) {
					const k = readVal(depth + 1);
					const v = readVal(depth + 1);
					FnCall.call(MapSet, m, k, v);
				}
				return m;
			}
			case 10: {
				if (pos + 4 > bytes.length) return new SetCtor();
				const n = dv.getUint32(pos, true);
				pos += 4;
				if (n > MAX_WIRE_ELEMS || n > bytes.length - pos || n > budget) return new SetCtor();
				const s = new SetCtor();
				for (let i = 0; i < n; i++) {
					FnCall.call(SetAdd, s, readVal(depth + 1));
				}
				return s;
			}
			case 11: {
				if (pos + 8 > bytes.length) return new DateCtor(NaN);
				const ms = dv.getFloat64(pos, true);
				pos += 8;
				return new DateCtor(ms);
			}
			case 12: {
				if (pos + 4 > bytes.length) return 0n;
				const n = dv.getUint32(pos, true);
				pos += 4;
				if (n > bytes.length - pos) return 0n;
				const s = textDecoder.decode(bytes.subarray(pos, pos + n));
				pos += n;
				try {
					return BigIntCtor(s || "0");
				} catch {
					return 0n;
				}
			}
			default:
				return undefined;
		}
	}

	const argCount = dv.getUint16(0, true);
	pos = 2;
	if (argCount > 256) return [];
	const args = new Array(argCount);
	for (let i = 0; i < argCount; i++) {
		args[i] = readVal(0);
	}
	return args;
}

// =============================================================================
// Prototype Pollution Oracle (100% Primordial-Safe, Zero Iterator Reliance)
// =============================================================================

const WATCHED_PROTOS = [
	{ name: "Object.prototype", proto: Object.prototype },
	{ name: "Array.prototype", proto: Array.prototype },
	{ name: "Function.prototype", proto: Function.prototype },
	{ name: "Map.prototype", proto: Map.prototype },
	{ name: "Set.prototype", proto: Set.prototype },
	{ name: "String.prototype", proto: String.prototype },
	{ name: "Number.prototype", proto: Number.prototype },
	{ name: "Boolean.prototype", proto: Boolean.prototype },
	{ name: "Date.prototype", proto: Date.prototype },
	{ name: "RegExp.prototype", proto: RegExp.prototype },
	{ name: "Error.prototype", proto: Error.prototype },
	{ name: "Promise.prototype", proto: Promise.prototype },
];

function snapshotPrototypes() {
	const snaps = new Array(WATCHED_PROTOS.length);
	for (let i = 0; i < WATCHED_PROTOS.length; i++) {
		const entry = WATCHED_PROTOS[i];
		const keys = ReflectOwnKeys(entry.proto);
		const map = new MapCtor();
		for (let j = 0; j < keys.length; j++) {
			const k = keys[j];
			FnCall.call(MapSet, map, k, ObjGetOwnPropertyDescriptor(entry.proto, k));
		}
		snaps[i] = { name: entry.name, proto: entry.proto, origKeys: keys, keyCount: keys.length, map };
	}
	return snaps;
}

function checkPrototypePollution(snaps) {
	for (let i = 0; i < snaps.length; i++) {
		const snap = snaps[i];
		const curKeys = ReflectOwnKeys(snap.proto);
		if (curKeys.length !== snap.keyCount) {
			for (let j = 0; j < curKeys.length; j++) {
				const k = curKeys[j];
				if (!FnCall.call(MapHas, snap.map, k)) {
					return { target: snap.name, key: keyToSafeString(k) };
				}
			}
			for (let j = 0; j < snap.origKeys.length; j++) {
				const k = snap.origKeys[j];
				if (!ObjHasOwn(snap.proto, k)) {
					return { target: snap.name, key: keyToSafeString(k) };
				}
			}
		}
		for (let j = 0; j < curKeys.length; j++) {
			const k = curKeys[j];
			const orig = FnCall.call(MapGet, snap.map, k);
			if (!orig) {
				return { target: snap.name, key: keyToSafeString(k) };
			}
			const cur = ObjGetOwnPropertyDescriptor(snap.proto, k);
			if (
				!cur ||
				!ObjIs(cur.value, orig.value) ||
				cur.get !== orig.get ||
				cur.set !== orig.set ||
				cur.writable !== orig.writable ||
				cur.enumerable !== orig.enumerable ||
				cur.configurable !== orig.configurable
			) {
				return { target: snap.name, key: keyToSafeString(k) };
			}
		}
	}
	return null;
}

// =============================================================================
// Error Classification (Safe Extraction + Accurate allowThrows Policy)
// =============================================================================

function parseAllowThrows(policyStr) {
	const raw = (policyStr || "").trim();
	if (raw === "" || raw === "none") return { mode: "none", names: null };
	if (raw === "all") return { mode: "all", names: null };
	if (raw === "custom") return { mode: "custom", names: null };
	if (raw === "error") return { mode: "error", names: null };
	const set = new SetCtor();
	const parts = raw.split(",");
	for (let i = 0; i < parts.length; i++) {
		const trimmed = parts[i].trim();
		if (trimmed.length > 0) FnCall.call(SetAdd, set, trimmed);
	}
	return { mode: "list", names: set };
}

function safeIsErrorInstance(err) {
	if (err === null || (typeof err !== "object" && typeof err !== "function")) return false;
	try {
		if (ErrIsError && ErrIsError(err)) return true;
	} catch {
		// fall through
	}
	try {
		return FnCall.call(ObjProtoIsPrototypeOf, ErrProto, err);
	} catch {
		return false;
	}
}

function safePreviewObject(val) {
	try {
		const j = JsonStringify(val);
		if (typeof j === "string") {
			return j.length > 120 ? j.slice(0, 117) + "..." : j;
		}
	} catch {
		// circular reference, BigInt, or throwing getter/toJSON -> fall through
	}
	return null;
}

function safeStringify(val) {
	if (typeof val === "string") return val;
	try {
		if (val === null) return "null";
		if (val === undefined) return "undefined";
		if (typeof val === "symbol") return FnCall.call(SymToString, val);
		if (typeof val === "object") {
			if (ObjGetPrototypeOf(val) === null) {
				const preview = safePreviewObject(val);
				return preview !== null ? preview : "[Object: null prototype]";
			}
			const s = String(val);
			if (s === "[object Object]") {
				const preview = safePreviewObject(val);
				if (preview !== null) return preview;
			}
			return s;
		}
		return String(val);
	} catch {
		return "<unprintable thrown value>";
	}
}

function extractErrorInfo(err) {
	const isErrorInstance = safeIsErrorInstance(err);
	if (err !== null && (typeof err === "object" || typeof err === "function")) {
		let ctorName = "";
		try {
			const c = err.constructor;
			if (c && typeof c.name === "string") ctorName = c.name;
		} catch {
			ctorName = "";
		}
		let name = "";
		try {
			if (typeof err.name === "string" && err.name.length > 0) name = err.name;
		} catch {
			name = "";
		}
		let message = "";
		try {
			if (typeof err.message === "string") {
				message = err.message;
			} else if (!isErrorInstance && typeof err === "object") {
				const preview = safePreviewObject(err);
				message = preview !== null ? preview : safeStringify(err);
			} else {
				message = safeStringify(err);
			}
		} catch {
			message = "<throwing message getter>";
		}
		let stack = "";
		try {
			if (typeof err.stack === "string") stack = err.stack;
		} catch {
			stack = "";
		}
		const effectiveName = name || ctorName || (isErrorInstance ? "Error" : "ThrownObject");
		return { isErrorInstance, name: effectiveName, ctorName, message, stack };
	}
	return { isErrorInstance: false, name: "ThrownValue", ctorName: "", message: safeStringify(err), stack: "" };
}

function isErrorAllowed(info, policy) {
	if (policy.mode === "all") return true;
	if (policy.mode === "none") return false;
	if (policy.mode === "error") return info.isErrorInstance === true;
	if (policy.mode === "custom") {
		// Require a genuine Error subclass whose constructor/name is NOT a JS built-in Error type.
		if (!info.isErrorInstance) return false;
		const primary = info.ctorName || info.name;
		if (primary.length === 0) return false;
		if (FnCall.call(SetHas, BUILTIN_ERROR_NAMES, primary)) return false;
		// Allow 'class CustomErr extends Error {}' even when 'err.name' was not overridden from "Error".
		if (info.ctorName.length > 0 && info.ctorName !== "Error") return true;
		return !FnCall.call(SetHas, BUILTIN_ERROR_NAMES, info.name);
	}
	if (info.name.length > 0 && FnCall.call(SetHas, policy.names, info.name)) return true;
	if (info.ctorName.length > 0 && FnCall.call(SetHas, policy.names, info.ctorName)) return true;
	return false;
}

// =============================================================================
// V8 Profiler.takePreciseCoverage + Per-Function Stack-Sweep Hole Promotion
// =============================================================================

const MAX_TRACKED_SCRIPTS = 256;
const MAX_HOLES_PER_FUNC = 1024;
const MAX_URL_HASH_CACHE = 512;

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

// Per-script -> Per-function ("fStart:fEnd") -> sorted list & Map of known zero holes
const knownHolesByUrl = new MapCtor();
const urlHashCache = new MapCtor();

function getUrlHash(url) {
	let h = FnCall.call(MapGet, urlHashCache, url);
	if (h === undefined) {
		h = fnv1aStr(url);
		if (urlHashCache.size < MAX_URL_HASH_CACHE) {
			FnCall.call(MapSet, urlHashCache, url, h);
		}
	}
	return h;
}

function isWorkspaceScriptUrl(url, prefixes, selfUrl) {
	if (!url || url === selfUrl || url.indexOf("/node_modules/") !== -1) return false;
	for (let i = 0; i < prefixes.length; i++) {
		if (url.startsWith(prefixes[i])) return true;
	}
	return false;
}

function collectCoverageEdges(covResult, workspacePrefixes, selfUrl, emitEdges) {
	const outEdges = [];
	if (!covResult || !ArrIsArray(covResult.result)) return outEdges;

	const scripts = covResult.result;
	for (let si = 0; si < scripts.length; si++) {
		const script = scripts[si];
		const url = script.url;
		if (!isWorkspaceScriptUrl(url, workspacePrefixes, selfUrl)) continue;

		const urlHash = getUrlHash(url);
		let funcsHolesMap = FnCall.call(MapGet, knownHolesByUrl, url);
		if (!funcsHolesMap) {
			if (knownHolesByUrl.size >= MAX_TRACKED_SCRIPTS) continue;
			funcsHolesMap = new MapCtor();
			FnCall.call(MapSet, knownHolesByUrl, url, funcsHolesMap);
		}

		const seenEdgeThisBatch = new MapCtor(); // edgeId -> maxBucket
		const funcs = script.functions;
		for (let fi = 0; fi < funcs.length; fi++) {
			const ranges = funcs[fi].ranges;
			if (!ranges || ranges.length === 0) continue;

			const rootRange = ranges[0];
			const funcKey = rootRange.startOffset + ":" + rootRange.endOffset;
			let funcHoles = FnCall.call(MapGet, funcsHolesMap, funcKey);
			if (!funcHoles) {
				funcHoles = { map: new MapCtor(), list: [], dirty: false };
				FnCall.call(MapSet, funcsHolesMap, funcKey, funcHoles);
			}

			// Single-pass O(R) stack sweep over V8's pre-sorted nested coverage ranges:
			// record zero holes for THIS function and build flat disjoint segments with effective counts.
			const stack = [];
			const segStarts = [];
			const segEnds = [];
			const segCounts = [];
			let cursor = rootRange.startOffset;

			for (let ri = 0; ri < ranges.length; ri++) {
				const r = ranges[ri];
				// Flush active stack frames ending at or before r.startOffset.
				while (stack.length > 0 && stack[stack.length - 1].endOffset <= r.startOffset) {
					const top = stack.pop();
					if (cursor < top.endOffset) {
						segStarts.push(cursor);
						segEnds.push(top.endOffset);
						segCounts.push(top.count);
						cursor = top.endOffset;
					}
				}
				// Flush gap between cursor and r.startOffset under current parent.
				if (stack.length > 0 && cursor < r.startOffset) {
					segStarts.push(cursor);
					segEnds.push(r.startOffset);
					segCounts.push(stack[stack.length - 1].count);
				}
				cursor = r.startOffset;
				stack.push(r);

				const edgeId = hashEdge(urlHash, r.startOffset, r.endOffset);
				if (r.count === 0) {
					const hk = r.startOffset + ":" + r.endOffset;
					if (!FnCall.call(MapHas, funcHoles.map, hk) && funcHoles.list.length < MAX_HOLES_PER_FUNC) {
						const entry = { start: r.startOffset, end: r.endOffset, edgeId };
						FnCall.call(MapSet, funcHoles.map, hk, entry);
						funcHoles.list.push(entry);
						funcHoles.dirty = true;
					}
				} else if (emitEdges) {
					const b = aflBucket(r.count);
					const prev = FnCall.call(MapGet, seenEdgeThisBatch, edgeId) || 0;
					if (b > prev) FnCall.call(MapSet, seenEdgeThisBatch, edgeId, b);
				}
			}
			while (stack.length > 0) {
				const top = stack.pop();
				if (cursor < top.endOffset) {
					segStarts.push(cursor);
					segEnds.push(top.endOffset);
					segCounts.push(top.count);
					cursor = top.endOffset;
				}
			}

			// Single-pass two-pointer check over THIS function's sorted knownHoles vs disjoint segments!
			// A hole [h.start, h.end) is promoted iff it overlaps ANY segment with count > 0!
			if (emitEdges && funcHoles.list.length > 0 && segStarts.length > 0) {
				if (funcHoles.dirty) {
					funcHoles.list.sort((a, b) => a.start - b.start || b.end - a.end);
					funcHoles.dirty = false;
				}
				const holes = funcHoles.list;
				let si2 = 0;
				const segLen = segStarts.length;
				for (let hi = 0; hi < holes.length; hi++) {
					const h = holes[hi];
					while (si2 < segLen && segEnds[si2] <= h.start) {
						si2++;
					}
					let maxCount = 0;
					for (let k = si2; k < segLen && segStarts[k] < h.end; k++) {
						if (segCounts[k] > maxCount) {
							maxCount = segCounts[k];
						}
					}
					if (maxCount > 0) {
						const b = aflBucket(maxCount);
						const prev = FnCall.call(MapGet, seenEdgeThisBatch, h.edgeId) || 0;
						if (b > prev) FnCall.call(MapSet, seenEdgeThisBatch, h.edgeId, b);
					}
				}
			}
		}

		if (emitEdges) {
			seenEdgeThisBatch.forEach((bucket, edgeId) => {
				outEdges.push(edgeId, bucket);
			});
		}
	}
	return outEdges;
}

// =============================================================================
// Binary Batch Reply Encoder
// =============================================================================

function encodeBatchReply(crashed, dirtyProto, oracle, executedCount, flatEdges, errInfo, pollution) {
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
	out[off++] = (crashed ? 1 : 0) | (dirtyProto ? 2 : 0);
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

let pendingAsyncErr = null;
let pendingAsyncOracle = ORACLE_ASYNC_REJECTION;

process.on("unhandledRejection", (reason) => {
	if (pendingAsyncErr === null) {
		pendingAsyncErr = reason !== undefined ? reason : new Error("Unhandled Promise rejection");
		pendingAsyncOracle = ORACLE_ASYNC_REJECTION;
	}
});

process.on("uncaughtException", (err) => {
	if (pendingAsyncErr === null) {
		pendingAsyncErr = err !== undefined ? err : new Error("Uncaught asynchronous exception");
		pendingAsyncOracle = ORACLE_THREW_ERROR;
	}
});

function tryRealpath(p) {
	try {
		return fs.realpathSync(p);
	} catch {
		return p;
	}
}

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
		writeJsonFrame(MSG_INIT_ERR, { code: "bad_init_json", message: safeStringify(e), stack: "" });
		process.exit(1);
	}

	const hasRegisterHooks = typeof module.registerHooks === "function";
	const hasStripTypes = typeof module.stripTypeScriptTypes === "function";

	const targetExt = path.extname(cfg.targetPath || "").toLowerCase();
	if (targetExt === ".tsx") {
		writeJsonFrame(MSG_INIT_ERR, {
			code: "unsupported_tsx",
			message: "TSX/JSX fuzz targets are not yet supported by the native Node TypeScript loader",
			stack: "",
		});
		process.exit(1);
	}

	const needsTsSupport = FnCall.call(SetHas, TS_EXTS, targetExt) ||
		(ArrIsArray(cfg.fileFormats) && cfg.fileFormats.some((ff) => FnCall.call(SetHas, TS_EXTS, path.extname(ff.file).toLowerCase())));
	if (needsTsSupport && (!hasRegisterHooks || !hasStripTypes)) {
		writeJsonFrame(MSG_INIT_ERR, {
			code: "node_unsupported",
			message: "Node " + process.version + " lacks module.registerHooks / module.stripTypeScriptTypes required for TypeScript fuzzing (Node >= 22.15 recommended)",
			stack: "",
		});
		process.exit(1);
	}

	// Build O(1) lookup tables indexing BOTH raw and fs.realpathSync paths (macOS /var -> /private/var).
	const resolveMap = new MapCtor();
	if (ArrIsArray(cfg.resolveEdges)) {
		for (let i = 0; i < cfg.resolveEdges.length; i++) {
			const edge = cfg.resolveEdges[i];
			const realFrom = tryRealpath(edge.from);
			const realTarget = tryRealpath(edge.target);
			FnCall.call(MapSet, resolveMap, edge.from + "\0" + edge.spec, edge.target);
			if (realFrom !== edge.from) {
				FnCall.call(MapSet, resolveMap, realFrom + "\0" + edge.spec, realTarget);
			}
		}
	}

	const fileFormats = new MapCtor();
	if (ArrIsArray(cfg.fileFormats)) {
		for (let i = 0; i < cfg.fileFormats.length; i++) {
			const ff = cfg.fileFormats[i];
			FnCall.call(MapSet, fileFormats, ff.file, ff.format);
			const realFile = tryRealpath(ff.file);
			if (realFile !== ff.file) {
				FnCall.call(MapSet, fileFormats, realFile, ff.format);
			}
		}
	}

	const inferFormat = (filePath) => {
		const mapped = FnCall.call(MapGet, fileFormats, filePath);
		if (mapped) return mapped;
		if (filePath.endsWith(".json")) return "json";
		if (filePath.endsWith(".cjs") || filePath.endsWith(".cts")) return "commonjs";
		return "module";
	};

	const projectRoot = cfg.projectRoot || path.dirname(cfg.targetPath);
	const resolvedRoot = path.resolve(projectRoot);
	const realRoot = tryRealpath(resolvedRoot);
	const makeUrlPrefix = (dir) => {
		const withSep = dir.endsWith(path.sep) ? dir : dir + path.sep;
		return pathToFileURL(withSep).href;
	};
	const workspacePrefixes = [makeUrlPrefix(resolvedRoot)];
	const realPrefix = makeUrlPrefix(realRoot);
	if (realPrefix !== workspacePrefixes[0]) {
		workspacePrefixes.push(realPrefix);
	}

	const isInsideWorkspace = (absPath) => {
		const r = tryRealpath(absPath);
		const rootCheck = realRoot.endsWith(path.sep) ? realRoot : realRoot + path.sep;
		return (r === realRoot || r.startsWith(rootCheck)) && r.indexOf(path.sep + "node_modules" + path.sep) === -1;
	};

	const tryWorkspaceFallbackResolve = (parentPath, specifier) => {
		if (!specifier.startsWith("./") && !specifier.startsWith("../")) return null;
		const base = path.resolve(path.dirname(parentPath), specifier);
		const candidates = [];
		if (base.endsWith(".js")) {
			const stem = base.slice(0, -3);
			candidates.push(stem + ".ts", stem + ".mts", stem + ".cts");
		} else if (base.endsWith(".mjs")) {
			candidates.push(base.slice(0, -4) + ".mts");
		} else if (base.endsWith(".cjs")) {
			candidates.push(base.slice(0, -4) + ".cts");
		} else {
			candidates.push(base + ".ts", base + ".mts", base + ".cts", base + ".js", base + ".mjs", base + ".json", path.join(base, "index.ts"), path.join(base, "index.js"));
		}
		for (let i = 0; i < candidates.length; i++) {
			const c = candidates[i];
			if (isInsideWorkspace(c) && fs.existsSync(c) && fs.statSync(c).isFile()) {
				return c;
			}
		}
		return null;
	};

	if (hasRegisterHooks) {
		module.registerHooks({
			resolve(specifier, context, nextResolve) {
				if (cfg.stubAssets) {
					const cleanSpec = specifier.split("?")[0].split("#")[0];
					const ext = path.extname(cleanSpec).toLowerCase();
					if (FnCall.call(SetHas, ASSET_EXTS, ext)) {
						return {
							shortCircuit: true,
							url: "mimir-stub:" + encodeURIComponent(specifier),
							format: "module",
						};
					}
				}
				if (context && context.parentURL && context.parentURL.startsWith("file://")) {
					const parentPath = fileURLToPath(context.parentURL);
					const mapped = FnCall.call(MapGet, resolveMap, parentPath + "\0" + specifier);
					if (mapped) {
						return {
							shortCircuit: true,
							url: pathToFileURL(mapped).href,
							format: inferFormat(mapped),
						};
					}
					try {
						return nextResolve(specifier, context);
					} catch (resErr) {
						const fb = tryWorkspaceFallbackResolve(parentPath, specifier);
						if (fb) {
							return {
								shortCircuit: true,
								url: pathToFileURL(fb).href,
								format: inferFormat(fb),
							};
						}
						throw resErr;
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
					if (ext === ".tsx") {
						throw new Error("TSX/JSX imports are not yet supported by the native Node TypeScript loader: " + filePath);
					}
					if (ext === ".json" && isInsideWorkspace(filePath)) {
						const raw = fs.readFileSync(filePath, "utf8");
						if (context && context.importAttributes && context.importAttributes.type === "json") {
							return { shortCircuit: true, format: "json", source: raw };
						}
						// Allow TypeScript-style 'import data from "./x.json"' without requiring import attributes.
						const validated = JSON.stringify(JSON.parse(raw));
						return { shortCircuit: true, format: "module", source: "export default " + validated + ";" };
					}
					if (FnCall.call(SetHas, TS_EXTS, ext) && filePath.indexOf(path.sep + "node_modules" + path.sep) === -1) {
						if (!hasStripTypes) {
							throw new Error("Node runtime lacks module.stripTypeScriptTypes");
						}
						const raw = fs.readFileSync(filePath, "utf8");
						let stripped;
						try {
							stripped = module.stripTypeScriptTypes(raw, {
								mode: "strip",
								sourceUrl: url,
							});
						} catch (stripErr) {
							if (stripErr && stripErr.code === "ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX") {
								stripped = module.stripTypeScriptTypes(raw, {
									mode: "transform",
									sourceMap: true,
									sourceUrl: url,
								});
							} else {
								throw stripErr;
							}
						}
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
			if (ArrIsArray(exported.params)) {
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

		const baseline = await post("Profiler.takePreciseCoverage");
		collectCoverageEdges(baseline, workspacePrefixes, selfUrl, false);
	} catch (e) {
		const info = extractErrorInfo(e);
		const errCode = info.message.indexOf("TSX/JSX") !== -1 ? "unsupported_tsx" : "import_error";
		writeJsonFrame(MSG_INIT_ERR, {
			code: errCode,
			message: info.name + ": " + info.message,
			stack: info.stack,
		});
		process.exit(1);
	}

	const protoSnaps = snapshotPrototypes();
	const allowPolicy = parseAllowThrows(cfg.allowThrows);
	const hasRest = Boolean(cfg.hasRest);

	const countActiveTimeouts = () => {
		if (!GetActiveResourcesInfo) return 0;
		try {
			const res = GetActiveResourcesInfo();
			let n = 0;
			for (let k = 0; k < res.length; k++) {
				if (res[k] === "Timeout") n++;
			}
			return n;
		} catch {
			return 0;
		}
	};

	const baselineTimeouts = countActiveTimeouts();

	// Flush pending floating Promise rejections (unhandledRejection) and async timer throws
	// (setTimeout(..., 0) -> uncaughtException) with minimal overhead on clean sync batches:
	// 1 setImmediate per batch (~20us), plus a 2ms timer flush ONLY if target scheduled timers.
	const flushAsyncErrors = async () => {
		await new PromiseCtor((r) => SetImmediate(r));
		if (pendingAsyncErr === null && countActiveTimeouts() > baselineTimeouts) {
			await new PromiseCtor((r) => SetTimeout(r, 2));
			await new PromiseCtor((r) => SetImmediate(r));
		}
	};

	const invokeItemRaw = async (p, start, end) => {
		const args = decodeWireArgs(p, start, end);
		let ret;
		if (hasRest && args.length > 0 && ArrIsArray(args[args.length - 1])) {
			const prefix = FnCall.call(ArrSlice, args, 0, args.length - 1);
			const tail = args[args.length - 1];
			ret = targetFn(...prefix, ...tail);
		} else {
			ret = targetFn(...args);
		}
		if (ret !== null && ret !== undefined && (typeof ret === "object" || typeof ret === "function") && typeof ret.then === "function") {
			const keepAlive = SetTimeout(() => {}, 2147483647);
			try {
				await ret;
			} finally {
				ClearTimeout(keepAlive);
			}
		}
	};

	// When an unhandled async rejection or timer throw surfaces after a multi-item batch,
	// binary-search [0..maxIdx] with per-slice async flushing to pinpoint the exact offending item.
	const pinpointAsyncFailure = async (p, itemStarts, itemEnds, maxIdx, fallbackInfo, fallbackOracle) => {
		if (maxIdx <= 0) {
			return { idx: 0, info: fallbackInfo, oracle: fallbackOracle };
		}
		let lo = 0;
		let hi = maxIdx;
		let bestInfo = fallbackInfo;
		let bestOracle = fallbackOracle;
		while (lo < hi) {
			const mid = (lo + hi) >> 1;
			pendingAsyncErr = null;
			for (let j = lo; j <= mid; j++) {
				try {
					await invokeItemRaw(p, itemStarts[j], itemEnds[j]);
				} catch {
					// ignore sync/awaited throws during async-error isolation
				}
			}
			await flushAsyncErrors();
			if (pendingAsyncErr !== null) {
				const subErr = pendingAsyncErr;
				const subOrc = pendingAsyncOracle;
				pendingAsyncErr = null;
				const subInfo = extractErrorInfo(subErr);
				if (!isErrorAllowed(subInfo, allowPolicy)) {
					bestInfo = subInfo;
					bestOracle = subOrc;
					hi = mid;
					continue;
				}
			}
			lo = mid + 1;
		}
		// Confirm single isolated item so exact error metadata matches 'lo'.
		pendingAsyncErr = null;
		try {
			await invokeItemRaw(p, itemStarts[lo], itemEnds[lo]);
		} catch {
			// ignore
		}
		await flushAsyncErrors();
		if (pendingAsyncErr !== null) {
			const subErr = pendingAsyncErr;
			const subOrc = pendingAsyncOracle;
			pendingAsyncErr = null;
			const subInfo = extractErrorInfo(subErr);
			if (!isErrorAllowed(subInfo, allowPolicy)) {
				bestInfo = subInfo;
				bestOracle = subOrc;
			}
		}
		return { idx: lo, info: bestInfo, oracle: bestOracle };
	};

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
			writeFrame(MSG_BATCH_RESULT, encodeBatchReply(false, false, ORACLE_NONE, 0, [], null, null));
			continue;
		}

		const wantCoverage = p[0] !== 0;
		const count = p.readUInt32LE(1);
		let off = 5;

		let crashed = false;
		let dirtyProto = false;
		let oracle = ORACLE_NONE;
		let executed = 0;
		let errInfo = null;
		let pollution = null;

		const itemStarts = new Array(count);
		const itemEnds = new Array(count);
		let parsedCount = 0;

		for (let i = 0; i < count; i++) {
			if (off + 4 > p.length) break;
			const itemLen = p.readUInt32LE(off);
			off += 4;
			const itemStart = off;
			const itemEnd = off + itemLen;
			off = itemEnd;
			if (itemEnd > p.length) break;

			itemStarts[i] = itemStart;
			itemEnds[i] = itemEnd;
			parsedCount = i + 1;

			// If an unhandled async error from an earlier item arrived between ticks, pinpoint it!
			if (pendingAsyncErr !== null) {
				const prevErr = pendingAsyncErr;
				const prevOrc = pendingAsyncOracle;
				pendingAsyncErr = null;
				const info = extractErrorInfo(prevErr);
				if (!isErrorAllowed(info, allowPolicy)) {
					const maxPrev = i > 0 ? i - 1 : 0;
					const pin = await pinpointAsyncFailure(p, itemStarts, itemEnds, maxPrev, info, prevOrc);
					crashed = true;
					oracle = pin.oracle;
					errInfo = pin.info;
					executed = pin.idx;
					break;
				}
			}

			// Raw wire re-decode on EVERY call so mutated JS objects never leak between executions.
			const args = decodeWireArgs(p, itemStart, itemEnd);

			let callThrewDisallowed = false;
			try {
				let ret;
				if (hasRest && args.length > 0 && ArrIsArray(args[args.length - 1])) {
					const prefix = FnCall.call(ArrSlice, args, 0, args.length - 1);
					const tail = args[args.length - 1];
					ret = targetFn(...prefix, ...tail);
				} else {
					ret = targetFn(...args);
				}
				if (ret !== null && ret !== undefined && (typeof ret === "object" || typeof ret === "function") && typeof ret.then === "function") {
					// Keep Node's event loop ref'd while awaiting ret so unsettled promises
					// ('await new Promise(() => {})') stay alive until host watchdog fires X19105!
					const keepAlive = SetTimeout(() => {}, 2147483647);
					try {
						await ret;
					} catch (rejErr) {
						const info = extractErrorInfo(rejErr);
						if (!isErrorAllowed(info, allowPolicy)) {
							callThrewDisallowed = true;
							crashed = true;
							oracle = ORACLE_ASYNC_REJECTION;
							errInfo = info;
							executed = i;
						}
					} finally {
						ClearTimeout(keepAlive);
					}
				}
			} catch (syncErr) {
				const info = extractErrorInfo(syncErr);
				if (!isErrorAllowed(info, allowPolicy)) {
					callThrewDisallowed = true;
					crashed = true;
					oracle = ORACLE_THREW_ERROR;
					errInfo = info;
					executed = i;
				}
			}

			// ALWAYS check prototype pollution even if the call threw or rejected!
			const pol = checkPrototypePollution(protoSnaps);
			if (pol !== null) {
				dirtyProto = true;
				if (!callThrewDisallowed) {
					crashed = true;
					oracle = ORACLE_PROTO_POLLUTION;
					pollution = pol;
					errInfo = {
						name: "PrototypePollutionError",
						message: "Mutated " + formatProtoProp(pol.target, pol.key),
						stack: "",
					};
					executed = i;
					break;
				}
			}

			if (callThrewDisallowed) {
				break;
			}

			if (pendingAsyncErr !== null) {
				const curErr = pendingAsyncErr;
				const curOrc = pendingAsyncOracle;
				pendingAsyncErr = null;
				const info = extractErrorInfo(curErr);
				if (!isErrorAllowed(info, allowPolicy)) {
					const pin = await pinpointAsyncFailure(p, itemStarts, itemEnds, i, info, curOrc);
					crashed = true;
					oracle = pin.oracle;
					errInfo = pin.info;
					executed = pin.idx;
					break;
				}
			}

			executed = i + 1;
		}

		// Flush macrotask turn after batch so detached floating Promise rejections and
		// async timer throws surface deterministically and pinpoint the exact offending input!
		if (!crashed) {
			await flushAsyncErrors();
			if (pendingAsyncErr !== null) {
				const lateErr = pendingAsyncErr;
				const lateOrc = pendingAsyncOracle;
				pendingAsyncErr = null;
				const info = extractErrorInfo(lateErr);
				if (!isErrorAllowed(info, allowPolicy)) {
					const maxIdx = parsedCount > 0 ? parsedCount - 1 : 0;
					const pin = await pinpointAsyncFailure(p, itemStarts, itemEnds, maxIdx, info, lateOrc);
					crashed = true;
					oracle = pin.oracle;
					errInfo = pin.info;
					executed = pin.idx;
				}
			}
		}

		let flatEdges = [];
		if (wantCoverage && !crashed) {
			try {
				const cov = await post("Profiler.takePreciseCoverage");
				flatEdges = collectCoverageEdges(cov, workspacePrefixes, selfUrl, true);
			} catch {
				flatEdges = [];
			}
			// Re-check pending async errors that may have surfaced while awaiting inspector.post.
			if (pendingAsyncErr !== null) {
				const lateErr = pendingAsyncErr;
				const lateOrc = pendingAsyncOracle;
				pendingAsyncErr = null;
				const info = extractErrorInfo(lateErr);
				if (!isErrorAllowed(info, allowPolicy)) {
					const maxIdx = parsedCount > 0 ? parsedCount - 1 : 0;
					const pin = await pinpointAsyncFailure(p, itemStarts, itemEnds, maxIdx, info, lateOrc);
					crashed = true;
					oracle = pin.oracle;
					errInfo = pin.info;
					executed = pin.idx;
				}
			}
		}

		writeFrame(MSG_BATCH_RESULT, encodeBatchReply(crashed, dirtyProto, oracle, executed, flatEdges, errInfo, pollution));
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
