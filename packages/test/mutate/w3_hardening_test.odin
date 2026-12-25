#+vet explicit-allocators
package test_mutate

import "core:os"
import "core:testing"

// =============================================================================
// BUG-3A-3 (P2): `compute_env_hash` hashes `mimir.toml` & explicit mimir_config_path
// =============================================================================

@(test)
test_w3_env_hash_includes_mimir_toml_and_explicit_mimir_config :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-w3-mutate-env-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	h_no_toml := compute_env_hash(tmp_dir, "vitest", alloc)

	toml_path, jerr := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	testing.expect_value(t, jerr, nil)
	defer delete(toml_path, alloc)

	testing.expect_value(t, os.write_entire_file(toml_path, "[test.mutate]\ntimeout_ms = 5000\n"), nil)
	h_toml_v1 := compute_env_hash(tmp_dir, "vitest", alloc)
	testing.expect(t, h_toml_v1 != h_no_toml, "adding mimir.toml must change mutate env_hash")

	testing.expect_value(t, os.write_entire_file(toml_path, "[test.mutate]\ntimeout_ms = 9000\n"), nil)
	h_toml_v2 := compute_env_hash(tmp_dir, "vitest", alloc)
	testing.expect(t, h_toml_v2 != h_toml_v1, "editing mimir.toml must invalidate mutate env_hash")

	// Also verify external `--config` path passed via `mimir_config_path` is hashed!
	ext_cfg, eerr := os.join_path({tmp_dir, "custom.mimir.toml"}, alloc)
	testing.expect_value(t, eerr, nil)
	defer delete(ext_cfg, alloc)

	testing.expect_value(t, os.write_entire_file(ext_cfg, "[test]\nrunner = \"vitest\"\n"), nil)
	h_ext_v1 := compute_env_hash(tmp_dir, "vitest", alloc, mimir_config_path = ext_cfg)
	testing.expect(t, h_ext_v1 != h_toml_v2, "explicit mimir_config_path must contribute to env_hash")

	testing.expect_value(t, os.write_entire_file(ext_cfg, "[test]\nrunner = \"auto\"\n"), nil)
	h_ext_v2 := compute_env_hash(tmp_dir, "vitest", alloc, mimir_config_path = ext_cfg)
	testing.expect(t, h_ext_v2 != h_ext_v1, "editing explicit mimir_config_path must invalidate env_hash")
}
