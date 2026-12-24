#+vet explicit-allocators
package browser_runner

import "core:strings"
import "core:testing"

@(test)
test_rt3_dsl_max_wait_ms_bounds :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Exact boundary ms = MAX_WAIT_MS (300_000) is valid in TOML & JSON.
	ok_toml := "name = \"ok-wait\"\n[[steps]]\naction = \"wait\"\nms = 300000\n"
	sc_ok, msg_ok, err_ok := parse_scenario_toml(ok_toml, alloc)
	defer scenario_destroy(&sc_ok)
	defer delete(msg_ok, alloc)
	testing.expect_value(t, err_ok, Runner_Error.None)
	testing.expect_value(t, sc_ok.steps[0].ms, MAX_WAIT_MS)

	ok_json := `[{"action":"wait","ms":300000}]`
	sc_jok, msg_jok, err_jok := parse_scenario_json(ok_json, alloc)
	defer scenario_destroy(&sc_jok)
	defer delete(msg_jok, alloc)
	testing.expect_value(t, err_jok, Runner_Error.None)
	testing.expect_value(t, sc_jok.steps[0].ms, MAX_WAIT_MS)

	// 2. ms = 300_001 rejected cleanly in TOML & JSON.
	bad_toml := "name = \"too-long\"\n[[steps]]\naction = \"wait\"\nms = 300001\n"
	sc_b1, msg_b1, err_b1 := parse_scenario_toml(bad_toml, alloc)
	defer scenario_destroy(&sc_b1)
	defer delete(msg_b1, alloc)
	testing.expect_value(t, err_b1, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(msg_b1, "MAX_WAIT_MS"))

	bad_json := `[{"action":"wait","ms":300001}]`
	sc_b2, msg_b2, err_b2 := parse_scenario_json(bad_json, alloc)
	defer scenario_destroy(&sc_b2)
	defer delete(msg_b2, alloc)
	testing.expect_value(t, err_b2, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(msg_b2, "MAX_WAIT_MS"))

	// 3. Extreme i64 duration-overflow bomb rejected cleanly in TOML & JSON!
	bomb_toml := "name = \"overflow\"\n[[steps]]\naction = \"wait\"\nms = 9223372036854775807\n"
	sc_b3, msg_b3, err_b3 := parse_scenario_toml(bomb_toml, alloc)
	defer scenario_destroy(&sc_b3)
	defer delete(msg_b3, alloc)
	testing.expect_value(t, err_b3, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(msg_b3, "MAX_WAIT_MS"))

	bomb_json := `[{"action":"wait","ms":9223372036854775807}]`
	sc_b4, msg_b4, err_b4 := parse_scenario_json(bomb_json, alloc)
	defer scenario_destroy(&sc_b4)
	defer delete(msg_b4, alloc)
	testing.expect_value(t, err_b4, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(msg_b4, "MAX_WAIT_MS"))

	// 4. delay_ms > MAX_WAIT_MS rejected cleanly too.
	bad_delay := `[{"action":"mock","url":"*/api","delay_ms":300001}]`
	sc_b5, msg_b5, err_b5 := parse_scenario_json(bad_delay, alloc)
	defer scenario_destroy(&sc_b5)
	defer delete(msg_b5, alloc)
	testing.expect_value(t, err_b5, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(msg_b5, "MAX_WAIT_MS"))
}
