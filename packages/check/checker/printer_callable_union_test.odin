#+vet explicit-allocators
package checker

import "core:strings"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file", require_results)
_pcu_check :: proc(src: string) -> Check_Memory_Result {
	cfg := program.default_load_config()
	cfg.options.strict = true
	cfg.options.strict_null_checks = true
	cfg.options.present += {.Strict, .Strict_Null_Checks}
	files := [1]program.Memory_File{{path = "/app/printer_callable_union.ts", content = src}}
	roots := [1]string{"/app/printer_callable_union.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(test)
test_printer_dispatch_set_state_action_no_empty_object :: proc(t: ^testing.T) {
	res := _pcu_check(`
		interface User { id: string }
		type SetStateAction<S> = S | ((prevState: S) => S);
		type Dispatch<A> = (value: A) => void;

		declare const setUser: Dispatch<SetStateAction<User | null>>;
		const wrong: number = setUser;
	`)
	defer check_memory_result_destroy(&res)

	found_diag := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			found_diag = true
			testing.expectf(t, !strings.contains(d.found, "{}"), "Dispatch<SetStateAction<User | null>> must not print '{{}}', got %q", d.found)
			testing.expect_value(t, d.found, "(value: User | ((prevState: User | null) => User | null) | null) => void")
		}
	}
	testing.expect(t, found_diag, "expected type assignability diagnostic")
}

@(test)
test_printer_react_element_jsx_element_constructor_no_empty_object :: proc(t: ^testing.T) {
	res := _pcu_check(`
		interface Component<P = {}, S = {}> { props: P; state: S; }
		type JSXElementConstructor<P> =
			| ((props: P) => ReactNode)
			| (new (props: P) => Component<P, any>);
		interface ReactElement<
			P = any,
			T extends string | JSXElementConstructor<any> = string | JSXElementConstructor<any>,
		> {
			type: T;
			props: P;
			key: string | null;
		}
		type ReactNode =
			| ReactElement<unknown, string | JSXElementConstructor<any>>
			| string
			| number
			| boolean
			| null
			| undefined;

		declare const elem: ReactElement<unknown, string | JSXElementConstructor<any>>;
		const badElem: number = elem;

		declare const node: ReactNode;
		const badNode: { uniqueBrand: symbol } = node;
	`)
	defer check_memory_result_destroy(&res)

	elem_checked := false
	node_checked := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			if d.expected == "number" {
				elem_checked = true
				testing.expectf(t, !strings.contains(d.found, "{}"), "ReactElement diagnostic must not contain '{{}}', got %q", d.found)
				testing.expectf(t, strings.contains(d.found, "((props: any) => "), "ReactElement diagnostic must show callable signature, got %q", d.found)
				testing.expectf(t, strings.contains(d.found, "(new (props: any) => Component<any, any>)"), "ReactElement diagnostic must show constructable signature, got %q", d.found)
			} else if strings.contains(d.expected, "uniqueBrand") {
				node_checked = true
				testing.expectf(t, !strings.contains(d.found, "{}"), "ReactNode diagnostic must not contain '{{}}', got %q", d.found)
				testing.expectf(t, strings.contains(d.found, "ReactElement<unknown, string | ((props: any) => ...) | (new (props: any) => Component<any, any>)>"), "ReactNode diagnostic must format ReactElement callable & constructable union cleanly, got %q", d.found)
			}
		}
	}
	testing.expect(t, elem_checked, "expected ReactElement assignability diagnostic")
	testing.expect(t, node_checked, "expected ReactNode assignability diagnostic")
}

@(test)
test_printer_recursive_callable_bounded :: proc(t: ^testing.T) {
	res := _pcu_check(`
		type Rec = (x: Rec) => Rec;
		declare const rec: Rec;
		const badRec: number = rec;

		type RecGeneric<T> = (x: RecGeneric<T>, v: T) => RecGeneric<T>;
		declare const recNum: RecGeneric<number>;
		const badRecNum: string = recNum;
	`)
	defer check_memory_result_destroy(&res)

	rec_checked := false
	rec_generic_checked := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			testing.expectf(t, len(d.found) > 0 && len(d.found) <= 520, "recursive callable display must be bounded, got len=%d (%q)", len(d.found), d.found)
			testing.expectf(t, !strings.contains(d.found, "{}"), "recursive callable must not print '{{}}', got %q", d.found)
			if d.expected == "number" {
				rec_checked = true
				testing.expect_value(t, d.found, "(x: (...) => ...) => (...) => ...")
			} else if d.expected == "string" {
				rec_generic_checked = true
				testing.expect_value(t, d.found, "(x: (...) => ..., v: number) => (...) => ...")
			}
		}
	}
	testing.expect(t, rec_checked, "expected non-generic Rec assignability diagnostic")
	testing.expect(t, rec_generic_checked, "expected generic RecGeneric<number> assignability diagnostic")
}
