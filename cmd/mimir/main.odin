#+vet explicit-allocators
package main

import "core:os"
import cli "../../packages/cli"

main :: proc() {
	args: []string
	if len(os.args) > 1 {
		args = os.args[1:]
	}
	code := cli.run_process(args, context.allocator)
	os.exit(int(code))
}
