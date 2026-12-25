#+vet explicit-allocators
package fuzz

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:hash/xxhash"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

MAX_CRASH_FILE_BYTES   :: 4 * 1024 * 1024 // 4 MiB guard on persisted crash JSON
MAX_CRASHES_PER_TARGET :: 32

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

// Return true iff `hits` contains an edge_id never seen before (ignores batch-inflated hit buckets).
@(require_results)
corpus_has_unseen_edge_id :: proc(c: ^Corpus, hits: []Edge_Hit) -> bool {
	if c == nil || len(hits) == 0 {
		return false
	}
	for h in hits {
		if _, ok := c.edge_stats[h.edge_id]; !ok {
			return true
		}
	}
	return false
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
// When `record_buckets` is false (multi-input batch), only brand-new unseen edge_ids are marked (bucket 1)
// so batch-inflated hit counts don't pollute single-input AFL bucket tracking.
@(require_results)
corpus_record_coverage :: proc(c: ^Corpus, hits: []Edge_Hit, record_buckets: bool = true) -> bool {
	if c == nil || len(hits) == 0 {
		return false
	}
	novel := false
	for h in hits {
		b := min(h.bucket, u8(8)) if record_buckets else u8(1)
		bit := u16(1) << b
		st, existed := c.edge_stats[h.edge_id]
		if !existed {
			c.total_edges += 1
			novel = true
			c.edge_stats[h.edge_id] = Edge_Stats{bucket_mask = bit, seed_hits = 0}
		} else if record_buckets && (st.bucket_mask & bit) == 0 {
			novel = true
			st.bucket_mask |= bit
			c.edge_stats[h.edge_id] = st
		}
	}
	return novel
}

// Add a wire seed and its observed edges to the corpus (deduplicating identical wire payloads & duplicate edge_ids).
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
		seen_local, slerr := make(map[u32]struct{}, len(hits), c.allocator)
		if slerr != .None {
			delete(wire_copy, c.allocator)
			return false
		}
		defer delete(seen_local)

		uniq, uerr := make([dynamic]u32, 0, len(hits), c.allocator)
		if uerr != .None {
			delete(wire_copy, c.allocator)
			return false
		}
		for hit in hits {
			if _, dup_e := seen_local[hit.edge_id]; dup_e {
				continue
			}
			seen_local[hit.edge_id] = {}
			_, _ = append(&uniq, hit.edge_id)

			b := min(hit.bucket, u8(8))
			bit := u16(1) << b
			st, existed := c.edge_stats[hit.edge_id]
			if !existed {
				c.total_edges += 1
				st = Edge_Stats{bucket_mask = bit, seed_hits = 1}
			} else {
				st.bucket_mask |= bit
				st.seed_hits += 1
			}
			c.edge_stats[hit.edge_id] = st
		}
		if len(uniq) > 0 {
			shrink(&uniq)
			edges_copy = uniq[:]
		} else {
			delete(uniq)
		}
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

// Pick a corpus entry index using Entropic energy-weighted sampling (computing each entry's energy once).
@(require_results)
corpus_pick_entropic :: proc(c: ^Corpus, rng: ^Rng) -> (int, bool) {
	if c == nil || len(c.entries) == 0 {
		return -1, false
	}
	n := len(c.entries)
	if n == 1 {
		c.entries[0].exec_count += 1
		return 0, true
	}

	stack_buf: [128]f64 = ---
	weights := stack_buf[:n] if n <= len(stack_buf) else nil
	heap_weights: []f64
	if weights == nil {
		hw, err := make([]f64, n, c.allocator)
		if err == .None {
			heap_weights = hw
			weights = hw
		}
	}
	defer if len(heap_weights) > 0 {
		delete(heap_weights, c.allocator)
	}

	total := 0.0
	if weights != nil {
		for i in 0 ..< n {
			e := corpus_entry_energy(c, i)
			weights[i] = e
			total += e
		}
		target := rng_f64_unit(rng) * total
		acc := 0.0
		picked := n - 1
		for i in 0 ..< n {
			acc += weights[i]
			if acc >= target {
				picked = i
				break
			}
		}
		c.entries[picked].exec_count += 1
		return picked, true
	}

	picked := rng_index(rng, n)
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

@(private = "file", require_results)
_hash_bytes_safe :: #force_inline proc(b: []u8) -> u64 {
	if len(b) == 0 {
		return 0x9E3779B97F4A7C15
	}
	return xxhash.XXH3_64(b)
}

@(private = "file", require_results)
_hash_str_safe :: #force_inline proc(s: string) -> u64 {
	if len(s) == 0 {
		return 0x9E3779B97F4A7C15
	}
	return xxhash.XXH3_64(transmute([]u8)s)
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
	h := _hash_str_safe(target_id)
	strings.write_byte(&b, '-')
	hex_buf: [16]u8 = ---
	hex_str := strconv.write_uint(hex_buf[:], u64(u32(h)), 16)
	for _ in len(hex_str) ..< 8 {
		strings.write_byte(&b, '0')
	}
	strings.write_string(&b, hex_str)
	return strings.to_string(b)
}

// Check if `child` is strictly inside or equal to `parent` after stripping trailing slashes.
@(private = "package", require_results)
_path_is_within :: proc "contextless" (parent: string, child: string) -> bool {
	p := parent
	for len(p) > 1 && (p[len(p) - 1] == '/' || p[len(p) - 1] == '\\') {
		p = p[:len(p) - 1]
	}
	c := child
	for len(c) > 1 && (c[len(c) - 1] == '/' || c[len(c) - 1] == '\\') {
		c = c[:len(c) - 1]
	}
	if len(p) == 0 || len(c) < len(p) {
		return false
	}
	if c == p {
		return true
	}
	if p == "/" {
		return len(c) > 0 && c[0] == '/'
	}
	return c[:len(p)] == p && (c[len(p)] == '/' || c[len(p)] == '\\')
}

@(private = "file", require_results)
_corpus_mkdir_all_concurrent :: proc(dir: string) -> bool {
	if len(dir) == 0 {
		return false
	}
	if os.is_directory(dir) {
		return true
	}
	attempts := 8
	for i in 0 ..< len(dir) {
		if dir[i] == '/' || dir[i] == '\\' {
			attempts += 1
		}
	}
	for _ in 0 ..< attempts {
		err := os.make_directory_all(dir)
		if err == nil || os.is_directory(dir) {
			return true
		}
		if err != .Exist {
			return false
		}
		if os.exists(dir) && !os.is_directory(dir) {
			return false
		}
	}
	return os.is_directory(dir)
}

@(private = "file", require_results)
_corpus_resolve_realpath :: proc(p: string, allocator: mem.Allocator) -> (string, bool) {
	pc, err := strings.clone_to_cstring(p, allocator)
	if err != .None {
		return "", false
	}
	defer delete(pc, allocator)
	buf: [4096]u8
	res := posix.realpath(pc, &buf[0])
	if res == nil {
		return "", false
	}
	cloned, cerr := strings.clone(string(res), allocator)
	return cloned, cerr == .None
}

@(private = "file", require_results)
_corpus_is_symlink_lstat :: proc(p: string, allocator: mem.Allocator) -> bool {
	pc, err := strings.clone_to_cstring(p, allocator)
	if err != .None {
		return false
	}
	defer delete(pc, allocator)
	st: posix.stat_t
	if posix.lstat(pc, &st) != .OK {
		return false
	}
	return posix.S_ISLNK(st.st_mode)
}

@(private = "file", require_results)
_corpus_is_strictly_within :: proc "contextless" (cand, root: string) -> bool {
	if len(root) == 0 || len(cand) <= len(root) {
		return false
	}
	if root == "/" {
		return cand[0] == '/' && len(cand) > 1
	}
	return cand[:len(root)] == root && cand[len(root)] == '/'
}

@(private = "file", require_results)
_corpus_is_within_or_eq :: proc "contextless" (cand, root: string) -> bool {
	return cand == root || _corpus_is_strictly_within(cand, root)
}

@(private = "file", require_results)
_corpus_lexical_abs_clean :: proc(p: string, allocator: mem.Allocator) -> (string, bool) {
	if filepath.is_abs(p) {
		cl, err := filepath.clean(p, allocator)
		return cl, err == .None
	}
	cwd, cerr := os.get_working_directory(allocator)
	if cerr != nil {
		return "", false
	}
	defer delete(cwd, allocator)
	joined, jerr := filepath.join({cwd, p}, allocator)
	if jerr != .None {
		return "", false
	}
	defer delete(joined, allocator)
	cl, cl_err := filepath.clean(joined, allocator)
	return cl, cl_err == .None
}

@(private = "file", require_results)
_corpus_confine_strict_child :: proc(
	project_root: string,
	candidate: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	if len(project_root) == 0 || len(candidate) == 0 {
		return "", false
	}
	lex_root, lr_ok := _corpus_lexical_abs_clean(project_root, allocator)
	if !lr_ok {
		return "", false
	}
	defer delete(lex_root, allocator)

	canon_root := lex_root
	owns_canon := false
	if rp, ok := _corpus_resolve_realpath(lex_root, allocator); ok {
		canon_root = rp
		owns_canon = true
	}
	defer if owns_canon {
		delete(canon_root, allocator)
	}

	joined := candidate
	owns_joined := false
	if !filepath.is_abs(candidate) {
		j, jerr := filepath.join({canon_root, candidate}, allocator)
		if jerr != .None {
			return "", false
		}
		joined = j
		owns_joined = true
	}
	defer if owns_joined {
		delete(joined, allocator)
	}

	lex_cand, lc_ok := _corpus_lexical_abs_clean(joined, allocator)
	if !lc_ok {
		return "", false
	}

	if !_corpus_is_strictly_within(lex_cand, canon_root) {
		if _corpus_is_strictly_within(lex_cand, lex_root) {
			suffix := lex_cand[len(lex_root):]
			rewritten, rw_err := strings.concatenate({canon_root, suffix}, allocator)
			delete(lex_cand, allocator)
			if rw_err != .None {
				return "", false
			}
			lex_cand = rewritten
		} else {
			delete(lex_cand, allocator)
			return "", false
		}
	}

	if _corpus_is_symlink_lstat(lex_cand, allocator) {
		rp, ok := _corpus_resolve_realpath(lex_cand, allocator)
		delete(lex_cand, allocator)
		if !ok {
			return "", false
		}
		if !_corpus_is_strictly_within(rp, canon_root) {
			delete(rp, allocator)
			return "", false
		}
		return rp, true
	}

	if rp, ok := _corpus_resolve_realpath(lex_cand, allocator); ok {
		delete(lex_cand, allocator)
		if !_corpus_is_strictly_within(rp, canon_root) {
			delete(rp, allocator)
			return "", false
		}
		return rp, true
	}

	probe := lex_cand
	for len(probe) > len(canon_root) {
		parent := filepath.dir(probe)
		if parent == probe || len(parent) == 0 || !_corpus_is_strictly_within(parent, canon_root) {
			break
		}
		if _corpus_is_symlink_lstat(parent, allocator) {
			rp, ok := _corpus_resolve_realpath(parent, allocator)
			if !ok {
				delete(lex_cand, allocator)
				return "", false
			}
			within := _corpus_is_within_or_eq(rp, canon_root)
			delete(rp, allocator)
			if !within {
				delete(lex_cand, allocator)
				return "", false
			}
			break
		}
		if rp, ok := _corpus_resolve_realpath(parent, allocator); ok {
			if owns_canon && !_corpus_is_within_or_eq(rp, canon_root) {
				delete(rp, allocator)
				delete(lex_cand, allocator)
				return "", false
			}
			delete(rp, allocator)
			break
		}
		probe = parent
	}

	return lex_cand, true
}

// Ensure root `<cache_dir>/.gitignore` exists with exact `"*\n"` whenever `fuzz_cache_dir`
// is strictly inside canonical `project_root` (NEVER writes to `<project_root>/.gitignore`,
// `.mimir/.gitignore`, or any symlink target escaping `project_root`).
ensure_mimir_gitignore :: proc(project_root: string, cache_dir: string, allocator: mem.Allocator) {
	if len(project_root) == 0 || len(cache_dir) == 0 {
		return
	}

	trimmed := strings.trim_right(cache_dir, "/\\")
	if len(trimmed) == 0 {
		return
	}

	root_cache := trimmed
	// When `cache_dir` is `<base_cache>/fuzz`, place `.gitignore` in `<base_cache>` if strictly within `project_root`.
	if sep := strings.last_index_any(trimmed, "/\\"); sep >= 0 {
		parent := trimmed[:sep]
		base := trimmed[sep + 1:]
		if base == "fuzz" && len(parent) > 0 && _path_is_within(project_root, parent) &&
		   strings.trim_right(parent, "/\\") != strings.trim_right(project_root, "/\\") {
			root_cache = parent
		}
	}

	if !_path_is_within(project_root, root_cache) ||
	   strings.trim_right(root_cache, "/\\") == strings.trim_right(project_root, "/\\") {
		return
	}

	confined_root, ok := _corpus_confine_strict_child(project_root, root_cache, allocator)
	if !ok {
		return
	}
	defer delete(confined_root, allocator)

	if !_corpus_mkdir_all_concurrent(confined_root) {
		return
	}

	gi_path, perr := os.join_path({confined_root, ".gitignore"}, allocator)
	if perr != .None {
		return
	}
	defer delete(gi_path, allocator)

	if os.exists(gi_path) {
		return
	}
	_ = atomic_write_file(gi_path, transmute([]u8)string("*\n"), allocator)
}

// Atomically write `data` to `dest_path` using an O_CREAT|O_EXCL|O_NOFOLLOW (0600) random sibling temp file + rename.
@(require_results)
atomic_write_file :: proc(dest_path: string, data: []u8, allocator: mem.Allocator) -> os.Error {
	parent := _path_dirname(dest_path)
	if len(parent) > 0 && parent != "." && !os.is_directory(parent) {
		if !_corpus_mkdir_all_concurrent(parent) {
			return .Permission_Denied
		}
	}

	pid := u64(posix.getpid())
	for _ in 0 ..< 8 {
		rand_hex: [32]u8 = ---
		_random_hex_16(&rand_hex)

		tmp_path := fmt.aprintf("%s.tmp.%d.%s", dest_path, pid, string(rand_hex[:16]), allocator = allocator)
		ctmp, cerr := strings.clone_to_cstring(tmp_path, allocator)
		if cerr != .None {
			delete(tmp_path, allocator)
			return .Out_Of_Memory
		}

		fd := posix.open(
			ctmp,
			{.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
			{.IRUSR, .IWUSR},
		)
		delete(ctmp, allocator)

		if fd < 0 {
			err := posix.errno()
			delete(tmp_path, allocator)
			if err == .EEXIST {
				continue
			}
			return .Permission_Denied
		}

		wrote_ok := _write_all_fd(fd, data)
		_ = posix.close(fd)
		if !wrote_ok {
			_ = os.remove(tmp_path)
			delete(tmp_path, allocator)
			return .Broken_Pipe
		}
		if rerr := os.rename(tmp_path, dest_path); rerr != nil {
			_ = os.remove(tmp_path)
			delete(tmp_path, allocator)
			return rerr
		}
		delete(tmp_path, allocator)
		return nil
	}
	return .Exist
}

// Hard disk & memory caps for persisted fuzz corpus seeds.
MAX_CORPUS_DISK_FILES :: 1024
MAX_CORPUS_LOAD_TOTAL_BYTES :: 64 * 1024 * 1024

// Persist a newly discovered corpus wire payload to `<cache_dir>/corpus/<target-key>/<hash>.bin`.
// Stops writing once the target corpus directory reaches `MAX_CORPUS_DISK_FILES` `.bin` files.
persist_corpus_seed :: proc(cache_dir: string, target_key: string, wire: []u8, allocator: mem.Allocator) {
	if len(cache_dir) == 0 || len(target_key) == 0 || len(wire) == 0 || len(wire) > MAX_WIRE_BYTES {
		return
	}
	h := xxhash.XXH3_64(wire)
	fname := fmt.aprintf("%016x.bin", h, allocator = allocator)
	defer delete(fname, allocator)

	dir, derr := os.join_path({cache_dir, "corpus", target_key}, allocator)
	if derr != .None {
		return
	}
	defer delete(dir, allocator)

	path, err := os.join_path({dir, fname}, allocator)
	if err != .None {
		return
	}
	defer delete(path, allocator)

	if os.exists(path) {
		return
	}
	if os.is_directory(dir) {
		if infos, rerr := os.read_all_directory_by_path(dir, allocator); rerr == nil {
			bin_count := 0
			for fi in infos {
				if fi.type == .Regular && strings.has_suffix(fi.name, ".bin") {
					bin_count += 1
				}
			}
			os.file_info_slice_delete(infos, allocator)
			if bin_count >= MAX_CORPUS_DISK_FILES {
				return
			}
		}
	}
	_ = atomic_write_file(path, wire, allocator)
}

// Load persisted raw wire seeds from `<cache_dir>/corpus/<target-key>/*.bin`.
// Enforces both `MAX_CORPUS_DISK_FILES` and `MAX_CORPUS_LOAD_TOTAL_BYTES` caps to bound RAM usage.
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

	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	loaded_bytes := i64(0)
	for fi in infos {
		if len(out) >= MAX_CORPUS_DISK_FILES {
			break
		}
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".bin") {
			continue
		}
		if fi.size <= 0 || fi.size > MAX_WIRE_BYTES {
			continue
		}
		if loaded_bytes + fi.size > i64(MAX_CORPUS_LOAD_TOTAL_BYTES) {
			break
		}
		raw, ferr := os.read_entire_file(fi.fullpath, allocator)
		if ferr != nil {
			continue
		}
		if len(raw) == 0 || len(raw) > MAX_WIRE_BYTES || loaded_bytes + i64(len(raw)) > i64(MAX_CORPUS_LOAD_TOTAL_BYTES) {
			delete(raw, allocator)
			if loaded_bytes + i64(len(raw)) > i64(MAX_CORPUS_LOAD_TOTAL_BYTES) {
				break
			}
			continue
		}
		if _, aerr := append(&out, raw); aerr != .None {
			delete(raw, allocator)
			break
		}
		loaded_bytes += i64(len(raw))
	}
	return out
}

@(private = "file", require_results)
_crash_dedup_key_hash :: proc(f: ^Fuzz_Finding) -> u32 {
	// Extract first non-empty stack frame line for signature-level crash deduplication.
	top_frame := ""
	rest := f.stack
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line := strings.trim_space(rest if nl < 0 else rest[:nl])
		rest = "" if nl < 0 else rest[nl + 1:]
		if strings.has_prefix(line, "at ") {
			top_frame = line
			break
		}
	}
	h := _hash_str_safe(oracle_name(f.oracle))
	h ~= _hash_str_safe(f.error_name) * 0x9E3779B97F4A7C15
	if len(top_frame) > 0 {
		h ~= _hash_str_safe(top_frame) * 0xBF58476D1CE4E5B9
	} else {
		h ~= _hash_str_safe(f.polluted_target) * 0xBF58476D1CE4E5B9
		h ~= _hash_str_safe(f.polluted_key) * 0x94D049BB133111EB
		h ~= _hash_bytes_safe(f.wire_payload)
	}
	return u32(h ~ (h >> 32))
}

// Persist a crash finding as a JSON artifact in `<cache_dir>/crashes/<target-key>/crash-<oracle>-<sig>.json`,
// deduplicating by `(oracle, error_name, top_frame)` and enforcing a cap of `MAX_CRASHES_PER_TARGET` files.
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

	cdir, derr := os.join_path({cache_dir, "crashes", target_key}, allocator)
	if derr != .None {
		return ""
	}
	defer delete(cdir, allocator)

	sig_hash := _crash_dedup_key_hash(f)
	fname := fmt.aprintf("crash-%s-%08x.json", oracle_name(f.oracle), sig_hash, allocator = allocator)
	defer delete(fname, allocator)

	path, jerr := os.join_path({cdir, fname}, allocator)
	if jerr != .None {
		return ""
	}

	// Cap total distinct crash files per target directory unless overwriting the same signature.
	if !os.exists(path) && os.is_directory(cdir) {
		if infos, rerr := os.read_all_directory_by_path(cdir, allocator); rerr == nil {
			json_cnt := 0
			for fi in infos {
				if fi.type == .Regular && strings.has_suffix(fi.name, ".json") {
					json_cnt += 1
				}
			}
			os.file_info_slice_delete(infos, allocator)
			if json_cnt >= MAX_CRASHES_PER_TARGET {
				delete(path, allocator)
				return ""
			}
		}
	}

	if werr := atomic_write_file(path, encoded, allocator); werr != nil {
		delete(path, allocator)
		return ""
	}
	return path
}

// Categorized failure modes when loading a persisted crash JSON artifact.
Crash_Load_Error :: enum u8 {
	None           = 0,
	Not_Found      = 1,
	IO_Error       = 2,
	Invalid_Format = 3,
}

// Load a persisted JSON crash file with explicit error classification (missing vs I/O vs invalid format).
@(require_results)
load_crash_file_ex :: proc(
	path: string,
	allocator: mem.Allocator,
) -> (
	rec: Crash_Record,
	wire: []u8,
	err: Crash_Load_Error,
) {
	fi, serr := os.stat(path, allocator)
	if serr != nil {
		if serr == .Not_Exist {
			return {}, nil, .Not_Found
		}
		return {}, nil, .IO_Error
	}
	fsize := fi.size
	ftype := fi.type
	os.file_info_delete(fi, allocator)

	if ftype != .Regular {
		return {}, nil, .IO_Error
	}
	if fsize <= 0 || fsize > MAX_CRASH_FILE_BYTES {
		return {}, nil, .Invalid_Format
	}

	raw, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		if rerr == .Not_Exist {
			return {}, nil, .Not_Found
		}
		return {}, nil, .IO_Error
	}
	defer delete(raw, allocator)

	uerr := json.unmarshal(raw, &rec, allocator = allocator)
	if uerr != nil {
		if uf, is_uf := uerr.(json.Unknown_Field_Error); is_uf {
			delete(uf.field, allocator)
		}
		crash_record_destroy(&rec, allocator)
		return {}, nil, .Invalid_Format
	}

	if rec.version != 1 || len(rec.file) == 0 || len(rec.export_name) == 0 {
		crash_record_destroy(&rec, allocator)
		return {}, nil, .Invalid_Format
	}

	decoded, derr := base64.decode(rec.wire_base64, allocator = allocator)
	if derr != nil {
		crash_record_destroy(&rec, allocator)
		return {}, nil, .Invalid_Format
	}

	// Validate wire payload upfront so malformed crash files fail cleanly as X19107.
	checked_args, wire_ok := wire_decode_args(decoded, allocator)
	if !wire_ok {
		delete(decoded, allocator)
		crash_record_destroy(&rec, allocator)
		return {}, nil, .Invalid_Format
	}
	wire_destroy_args(checked_args, allocator)

	return rec, decoded, .None
}

// Load a persisted JSON crash file, enforcing size limit, schema version == 1, and valid wire decoding.
@(require_results)
load_crash_file :: proc(
	path: string,
	allocator: mem.Allocator,
) -> (
	rec: Crash_Record,
	wire: []u8,
	ok: bool,
) {
	r, w, err := load_crash_file_ex(path, allocator)
	return r, w, err == .None
}
