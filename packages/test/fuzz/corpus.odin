#+vet explicit-allocators
package fuzz

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:hash/xxhash"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"

// Single (edge_id, bucket) coverage observation returned by the V8 worker.
Edge_Hit :: struct {
	edge_id: u32,
	bucket:  u8,
}

// Per-edge global tracking for AFL bucket novelty and Entropic rarity weighting.
Edge_Stats :: struct {
	bucket_mask: u16,
	seed_hits:   u32,
}

// Single seed stored in the in-memory corpus.
Corpus_Entry :: struct {
	wire:          []u8,
	edges:         []u32,
	exec_count:    u32,
	discovered_at: u64,
}

// Entropic coverage-guided corpus and edge bitmap tracker.
Corpus :: struct {
	entries:        [dynamic]Corpus_Entry,
	edge_stats:     map[u32]Edge_Stats,
	seen_wire_hash: map[u64]struct{},
	total_edges:    u32,
	allocator:      mem.Allocator,
}

// AFL-style log2 hit-count bucketing: 0, 1, 2, 3, 4-7, 8-15, 16-31, 32-127, 128+.
@(require_results)
afl_hit_bucket :: #force_inline proc "contextless" (count: u32) -> u8 {
	if count == 0 {
		return 0
	}
	if count <= 3 {
		return u8(count)
	}
	if count <= 7 {
		return 4
	}
	if count <= 15 {
		return 5
	}
	if count <= 31 {
		return 6
	}
	if count <= 127 {
		return 7
	}
	return 8
}

@(require_results)
corpus_init :: proc(c: ^Corpus, allocator: mem.Allocator) -> mem.Allocator_Error {
	c^ = Corpus{allocator = allocator}
	entries, eerr := make([dynamic]Corpus_Entry, 0, 64, allocator)
	if eerr != .None {
		return eerr
	}
	stats, serr := make(map[u32]Edge_Stats, 256, allocator)
	if serr != .None {
		delete(entries)
		return serr
	}
	hashes, herr := make(map[u64]struct{}, 128, allocator)
	if herr != .None {
		delete(entries)
		delete(stats)
		return herr
	}
	c.entries = entries
	c.edge_stats = stats
	c.seen_wire_hash = hashes
	return .None
}

corpus_destroy :: proc(c: ^Corpus) {
	if c == nil {
		return
	}
	alloc := c.allocator
	if alloc.procedure != nil {
		for e in c.entries {
			if len(e.wire) > 0 {
				delete(e.wire, alloc)
			}
			if len(e.edges) > 0 {
				delete(e.edges, alloc)
			}
		}
	}
	delete(c.entries)
	delete(c.edge_stats)
	delete(c.seen_wire_hash)
	c^ = {}
}

// Check whether any (edge_id, bucket) in `hits` is brand-new (without mutating corpus state).
@(require_results)
corpus_has_novel_coverage :: proc(c: ^Corpus, hits: []Edge_Hit) -> bool {
	if c == nil || len(hits) == 0 {
		return false
	}
	for h in hits {
		b := min(h.bucket, u8(8))
		bit := u16(1) << b
		if st, ok := c.edge_stats[h.edge_id]; !ok || (st.bucket_mask & bit) == 0 {
			return true
		}
	}
	return false
}

// Record coverage observations into the global bitmap; returns true iff new (edge, bucket) coverage was found.
@(require_results)
corpus_record_coverage :: proc(c: ^Corpus, hits: []Edge_Hit) -> bool {
	if c == nil || len(hits) == 0 {
		return false
	}
	novel := false
	for h in hits {
		b := min(h.bucket, u8(8))
		bit := u16(1) << b
		st, existed := c.edge_stats[h.edge_id]
		if !existed {
			c.total_edges += 1
			novel = true
			c.edge_stats[h.edge_id] = Edge_Stats{bucket_mask = bit, seed_hits = 0}
		} else if (st.bucket_mask & bit) == 0 {
			novel = true
			st.bucket_mask |= bit
			c.edge_stats[h.edge_id] = st
		}
	}
	return novel
}

// Add a wire seed and its observed edges to the corpus (deduplicating identical wire payloads).
// Returns true iff the seed was inserted.
@(require_results)
corpus_add_seed :: proc(
	c: ^Corpus,
	wire: []u8,
	hits: []Edge_Hit,
	run_index: u64,
) -> bool {
	if c == nil || len(wire) == 0 {
		return false
	}
	h := xxhash.XXH3_64(wire)
	if _, dup := c.seen_wire_hash[h]; dup {
		return false
	}

	wire_copy, werr := make([]u8, len(wire), c.allocator)
	if werr != .None {
		return false
	}
	copy(wire_copy, wire)

	edges_copy: []u32
	if len(hits) > 0 {
		ed, eerr := make([]u32, len(hits), c.allocator)
		if eerr != .None {
			delete(wire_copy, c.allocator)
			return false
		}
		for hit, i in hits {
			ed[i] = hit.edge_id
			st := c.edge_stats[hit.edge_id]
			st.seed_hits += 1
			c.edge_stats[hit.edge_id] = st
		}
		edges_copy = ed
	}

	entry := Corpus_Entry{
		wire          = wire_copy,
		edges         = edges_copy,
		exec_count    = 0,
		discovered_at = run_index,
	}
	if _, aerr := append(&c.entries, entry); aerr != .None {
		delete(wire_copy, c.allocator)
		if len(edges_copy) > 0 {
			delete(edges_copy, c.allocator)
		}
		return false
	}
	c.seen_wire_hash[h] = {}
	return true
}

// Entropic energy score favoring seeds exercising rare edges, fewer executions, and compact wire sizes.
@(require_results)
corpus_entry_energy :: proc(c: ^Corpus, idx: int) -> f64 {
	if c == nil || idx < 0 || idx >= len(c.entries) {
		return 0.0
	}
	e := &c.entries[idx]
	rarity := 0.25
	for eid in e.edges {
		st, ok := c.edge_stats[eid]
		hits := st.seed_hits if (ok && st.seed_hits > 0) else u32(1)
		rarity += 1.0 / f64(hits)
	}
	exec_decay := 1.0 / (1.0 + f64(e.exec_count) * 0.2)
	size_penalty := 1.0 / (1.0 + math.ln(f64(max(1, len(e.wire)))))
	return max(0.05, rarity * exec_decay * size_penalty)
}

// Pick a corpus entry index using Entropic energy-weighted sampling and bump its exec_count.
@(require_results)
corpus_pick_entropic :: proc(c: ^Corpus, rng: ^Rng) -> (int, bool) {
	if c == nil || len(c.entries) == 0 {
		return -1, false
	}
	if len(c.entries) == 1 {
		c.entries[0].exec_count += 1
		return 0, true
	}

	total := 0.0
	for i in 0 ..< len(c.entries) {
		total += corpus_entry_energy(c, i)
	}
	target := rng_f64_unit(rng) * total
	acc := 0.0
	picked := len(c.entries) - 1
	for i in 0 ..< len(c.entries) {
		acc += corpus_entry_energy(c, i)
		if acc >= target {
			picked = i
			break
		}
	}
	c.entries[picked].exec_count += 1
	return picked, true
}

// =============================================================================
// Persistent Cache & Crash Artifact Storage
// =============================================================================

// Persisted JSON crash artifact for deterministic `--repro <crash-file>` and `--regression`.
Crash_Record :: struct {
	version:         int    `json:"version"`,
	target:          string `json:"target"`,
	file:            string `json:"file"`,
	export_name:     string `json:"export"`,
	oracle:          string `json:"oracle"`,
	error_name:      string `json:"error_name"`,
	error_message:   string `json:"error_message"`,
	stack:           string `json:"stack"`,
	polluted_target: string `json:"polluted_target"`,
	polluted_key:    string `json:"polluted_key"`,
	seed:            u64    `json:"seed"`,
	args_js:         string `json:"args_js"`,
	wire_base64:     string `json:"wire_base64"`,
}

crash_record_destroy :: proc(rec: ^Crash_Record, allocator: mem.Allocator) {
	if rec == nil {
		return
	}
	delete(rec.target, allocator)
	delete(rec.file, allocator)
	delete(rec.export_name, allocator)
	delete(rec.oracle, allocator)
	delete(rec.error_name, allocator)
	delete(rec.error_message, allocator)
	delete(rec.stack, allocator)
	delete(rec.polluted_target, allocator)
	delete(rec.polluted_key, allocator)
	delete(rec.args_js, allocator)
	delete(rec.wire_base64, allocator)
	rec^ = {}
}

// Compute a filesystem-safe deterministic target cache directory slug `<sanitized>-<8hex>`.
@(require_results)
target_cache_key :: proc(target_id: string, allocator: mem.Allocator) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, min(len(target_id), 48) + 12, allocator)
	written := 0
	for i in 0 ..< len(target_id) {
		if written >= 40 {
			break
		}
		ch := target_id[i]
		is_ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-'
		if is_ok {
			strings.write_byte(&b, ch)
		} else {
			strings.write_byte(&b, '_')
		}
		written += 1
	}
	h := xxhash.XXH3_64(transmute([]u8)target_id)
	strings.write_byte(&b, '-')
	hex_buf: [16]u8 = ---
	hex_str := strconv.write_uint(hex_buf[:], u64(u32(h)), 16)
	for _ in len(hex_str) ..< 8 {
		strings.write_byte(&b, '0')
	}
	strings.write_string(&b, hex_str)
	return strings.to_string(b)
}

// Ensure `<project_root>/.mimir/.gitignore` exists when caching under `.mimir/`.
ensure_mimir_gitignore :: proc(project_root: string, cache_dir: string, allocator: mem.Allocator) {
	if len(project_root) == 0 || !strings.contains(cache_dir, ".mimir") {
		return
	}
	mimir_dir, jerr := os.join_path({project_root, ".mimir"}, allocator)
	if jerr != .None {
		return
	}
	defer delete(mimir_dir, allocator)

	_ = os.make_directory_all(mimir_dir)

	gi_path, perr := os.join_path({mimir_dir, ".gitignore"}, allocator)
	if perr != .None {
		return
	}
	defer delete(gi_path, allocator)

	if os.exists(gi_path) {
		return
	}
	_ = atomic_write_file(gi_path, transmute([]u8)string("cache/\n"), allocator)
}

@(private = "file")
_atomic_seq: u64 = 0

// Atomically write `data` to `dest_path` using a sibling temp file + rename.
@(require_results)
atomic_write_file :: proc(dest_path: string, data: []u8, allocator: mem.Allocator) -> os.Error {
	parent := _path_dirname(dest_path)
	if len(parent) > 0 && parent != "." && !os.is_directory(parent) {
		if mk_err := os.make_directory_all(parent); mk_err != nil && mk_err != .Exist {
			return mk_err
		}
	}

	seq := sync.atomic_add(&_atomic_seq, 1) + 1
	pid := u64(posix.getpid())
	tmp_path := fmt.aprintf("%s.tmp.%d.%d", dest_path, pid, seq, allocator = allocator)
	defer delete(tmp_path, allocator)

	if werr := os.write_entire_file(tmp_path, data); werr != nil {
		_ = os.remove(tmp_path)
		return werr
	}
	if rerr := os.rename(tmp_path, dest_path); rerr != nil {
		_ = os.remove(tmp_path)
		return rerr
	}
	return nil
}

// Persist a newly discovered corpus wire payload to `<cache_dir>/corpus/<target-key>/<hash>.bin`.
persist_corpus_seed :: proc(cache_dir: string, target_key: string, wire: []u8, allocator: mem.Allocator) {
	if len(cache_dir) == 0 || len(target_key) == 0 || len(wire) == 0 {
		return
	}
	h := xxhash.XXH3_64(wire)
	fname := fmt.aprintf("%016x.bin", h, allocator = allocator)
	defer delete(fname, allocator)

	path, err := os.join_path({cache_dir, "corpus", target_key, fname}, allocator)
	if err != .None {
		return
	}
	defer delete(path, allocator)

	if os.exists(path) {
		return
	}
	_ = atomic_write_file(path, wire, allocator)
}

// Load persisted raw wire seeds from `<cache_dir>/corpus/<target-key>/*.bin`.
@(require_results)
load_persisted_corpus :: proc(
	cache_dir: string,
	target_key: string,
	allocator: mem.Allocator,
) -> [dynamic][]u8 {
	out, err := make([dynamic][]u8, 0, 16, allocator)
	if err != .None || len(cache_dir) == 0 || len(target_key) == 0 {
		return out
	}

	dir, jerr := os.join_path({cache_dir, "corpus", target_key}, allocator)
	if jerr != .None {
		return out
	}
	defer delete(dir, allocator)

	if !os.is_directory(dir) {
		return out
	}

	infos, rerr := os.read_all_directory_by_path(dir, allocator)
	if rerr != nil {
		return out
	}
	defer os.file_info_slice_delete(infos, allocator)

	for fi in infos {
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".bin") {
			continue
		}
		if fi.size <= 0 || fi.size > MAX_WIRE_BYTES {
			continue
		}
		raw, ferr := os.read_entire_file(fi.fullpath, allocator)
		if ferr != nil {
			continue
		}
		if _, aerr := append(&out, raw); aerr != .None {
			delete(raw, allocator)
			break
		}
	}
	return out
}

// Persist a crash finding as a JSON artifact in `<cache_dir>/crashes/<target-key>/crash-<oracle>-<hash>.json`.
// Returns the persisted file path (allocated on `allocator`), or empty string on failure.
@(require_results)
persist_crash_finding :: proc(
	cache_dir: string,
	target_key: string,
	f: ^Fuzz_Finding,
	allocator: mem.Allocator,
) -> string {
	if len(cache_dir) == 0 || len(target_key) == 0 || f == nil {
		return ""
	}
	b64, b64_err := base64.encode(f.wire_payload, allocator = allocator)
	if b64_err != .None {
		return ""
	}
	defer delete(b64, allocator)

	rec := Crash_Record{
		version         = 1,
		target          = f.target_id,
		file            = f.file_path,
		export_name     = f.export_name,
		oracle          = oracle_name(f.oracle),
		error_name      = f.error_name,
		error_message   = f.error_message,
		stack           = f.stack,
		polluted_target = f.polluted_target,
		polluted_key    = f.polluted_key,
		seed            = f.seed,
		args_js         = f.args_js,
		wire_base64     = b64,
	}

	encoded, merr := json.marshal(rec, json.Marshal_Options{pretty = true}, allocator)
	if merr != nil {
		return ""
	}
	defer delete(encoded, allocator)

	h := xxhash.XXH3_64(f.wire_payload)
	fname := fmt.aprintf("crash-%s-%08x.json", oracle_name(f.oracle), u32(h), allocator = allocator)
	defer delete(fname, allocator)

	path, jerr := os.join_path({cache_dir, "crashes", target_key, fname}, allocator)
	if jerr != .None {
		return ""
	}

	if werr := atomic_write_file(path, encoded, allocator); werr != nil {
		delete(path, allocator)
		return ""
	}
	return path
}

// Load a persisted JSON crash file and decode its base64 wire payload.
@(require_results)
load_crash_file :: proc(
	path: string,
	allocator: mem.Allocator,
) -> (
	rec: Crash_Record,
	wire: []u8,
	ok: bool,
) {
	raw, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return {}, nil, false
	}
	defer delete(raw, allocator)

	uerr := json.unmarshal(raw, &rec, allocator = allocator)
	if uerr != nil {
		if uf, is_uf := uerr.(json.Unknown_Field_Error); is_uf {
			delete(uf.field, allocator)
		}
		crash_record_destroy(&rec, allocator)
		return {}, nil, false
	}

	decoded, derr := base64.decode(rec.wire_base64, allocator = allocator)
	if derr != nil {
		crash_record_destroy(&rec, allocator)
		return {}, nil, false
	}
	return rec, decoded, true
}
