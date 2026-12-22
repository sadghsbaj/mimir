#+vet explicit-allocators
#+build darwin, freebsd, openbsd, netbsd
package fuzz

// POSIX non-Linux parity stub: Darwin/BSD workers rely on FD 3 EOF detection + explicit
// PGID SIGKILL reaping from the parent process.
@(private = "package")
_proc_set_pdeathsig_child :: proc "contextless" () {
}
