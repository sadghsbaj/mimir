#+vet explicit-allocators
package fuzz

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_rt3_corpus_disk_and_load_caps :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rt3-fuzz-corpus-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	target_key := "cap_target"
	corpus_dir, jerr := os.join_path({tmp_dir, "corpus", target_key}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(corpus_dir, alloc)
	testing.expect_value(t, os.make_directory_all(corpus_dir), nil)

	// Pre-populate MAX_CORPUS_DISK_FILES + 5 small .bin files directly on disk.
	seed_payload := []u8{1, 2, 3, 4}
	for i in 0 ..< MAX_CORPUS_DISK_FILES + 5 {
		fname := fmt.aprintf("%016x.bin", i + 1, allocator = alloc)
		fpath, perr := os.join_path({corpus_dir, fname}, alloc)
		delete(fname, alloc)
		testing.expect_value(t, perr, nil)
		werr := os.write_entire_file(fpath, seed_payload)
		delete(fpath, alloc)
		testing.expect_value(t, werr, nil)
	}

	// persist_corpus_seed MUST refuse to write a new file once disk count >= MAX_CORPUS_DISK_FILES!
	extra_wire := []u8{9, 8, 7, 6, 5, 4, 3, 2}
	persist_corpus_seed(tmp_dir, target_key, extra_wire, alloc)

	infos, rerr := os.read_all_directory_by_path(corpus_dir, alloc)
	testing.expect_value(t, rerr, nil)
	bin_count := 0
	for fi in infos {
		if fi.type == .Regular && strings.has_suffix(fi.name, ".bin") {
			bin_count += 1
		}
	}
	os.file_info_slice_delete(infos, alloc)
	testing.expect_value(t, bin_count, MAX_CORPUS_DISK_FILES + 5)

	// load_persisted_corpus MUST cap loaded files at MAX_CORPUS_DISK_FILES.
	loaded := load_persisted_corpus(tmp_dir, target_key, alloc)
	defer {
		for s in loaded {
			delete(s, alloc)
		}
		delete(loaded)
	}
	testing.expect_value(t, len(loaded), MAX_CORPUS_DISK_FILES)
}
