#+vet explicit-allocators
package syntax

import "core:mem"
import sp "mimir:span"
import "mimir:str"

// ECMAScript/TypeScript string value paired with its source span.
Name_Span :: struct {
	name: str.JS_String,
	span: sp.Span,
}

#assert(size_of(Name_Span) == 24 && align_of(Name_Span) == 8)

// Key-value import attribute pair (e.g. `with { type: "json" }`).
Import_Attribute :: struct {
	key:   Name_Span,
	value: Name_Span,
}

#assert(size_of(Import_Attribute) == 48 && align_of(Import_Attribute) == 8)

// Kind of imported binding name in an Import_Entry.
Import_Name_Kind :: enum u8 {
	Name             = 0, // `import { x } from "mod"`
	Namespace_Object = 1, // `import * as ns from "mod"`
	Default          = 2, // `import x from "mod"`
	Source           = 3, // `import source x from "mod"`
}

#assert(size_of(Import_Name_Kind) == 1)

// Imported binding name descriptor.
Import_Name :: struct {
	kind: Import_Name_Kind,
	name: Name_Span,
}

#assert(size_of(Import_Name) == 32 && align_of(Import_Name) == 8)

// Single ESM import entry (ECMAScript §16.2.1.6 ImportEntry).
Import_Entry :: struct {
	statement_span: sp.Span,
	module_request: Name_Span,
	import_name:    Import_Name,
	local_name:     Name_Span,
	is_type:        bool,
}

#assert(size_of(Import_Entry) == 96 && align_of(Import_Entry) == 8)

// Kind of import-side name in an Export_Entry.
Export_Import_Name_Kind :: enum u8 {
	Null            = 0,
	Name            = 1,
	All             = 2, // `export * as ns from "mod"`
	All_But_Default = 3, // `export * from "mod"`
	Source          = 4, // re-export of `import source x`
}

#assert(size_of(Export_Import_Name_Kind) == 1)

// Kind of exported name in an Export_Entry.
Export_Export_Name_Kind :: enum u8 {
	Null    = 0,
	Name    = 1,
	Default = 2,
}

#assert(size_of(Export_Export_Name_Kind) == 1)

// Kind of local binding name in an Export_Entry.
Export_Local_Name_Kind :: enum u8 {
	Null    = 0,
	Name    = 1,
	Default = 2,
}

#assert(size_of(Export_Local_Name_Kind) == 1)

// Single ESM export entry (ECMAScript §16.2.1.6 ExportEntry).
Export_Entry :: struct {
	statement_span: sp.Span,
	span:           sp.Span,
	module_request: Name_Span,
	import_name:    Name_Span,
	export_name:    Name_Span,
	local_name:     Name_Span,
	import_kind:    Export_Import_Name_Kind,
	export_kind:    Export_Export_Name_Kind,
	local_kind:     Export_Local_Name_Kind,
	has_module_req: bool,
	is_type:        bool,
}

#assert(size_of(Export_Entry) == 120 && align_of(Export_Entry) == 8)

// Occurrence of a static module specifier in an import or export-from statement.
// `attributes` is a non-owning slice backed by the owning parse arena or caller.
Requested_Module :: struct {
	statement_span: sp.Span,
	span:           sp.Span,
	attributes:     []Import_Attribute,
	is_type:        bool,
	is_import:      bool,
}

#assert(size_of(Requested_Module) == 40 && align_of(Requested_Module) == 8)

// Dynamic `import(expr)` call site recorded during parse.
Dynamic_Import_Entry :: struct {
	span:                sp.Span,
	expr_span:           sp.Span,
	specifier:           str.JS_String,
	is_static_specifier: bool,
}

#assert(size_of(Dynamic_Import_Entry) == 40 && align_of(Dynamic_Import_Entry) == 8)

// TypeScript `import X = require("...")` or `import X = NS.Y` entry.
Ts_Import_Equals_Entry :: struct {
	statement_span:      sp.Span,
	module_request_span: sp.Span,
	local_name:          Name_Span,
	module_request:      str.JS_String,
	is_type:             bool,
	is_external_module:  bool,
}

#assert(size_of(Ts_Import_Equals_Entry) == 64 && align_of(Ts_Import_Equals_Entry) == 8)

// Complete ECMAScript + TypeScript Module Record built during parse.
// Strings, JS_Strings, and `Requested_Module.attributes` are non-owning views
// (typically backed by Source_File.text or File_Arena).
Module_Record :: struct {
	has_module_syntax:        bool,
	has_ts_export_assignment: bool,
	requested_modules:        map[string][dynamic]Requested_Module,
	import_entries:           [dynamic]Import_Entry,
	local_export_entries:     [dynamic]Export_Entry,
	indirect_export_entries:  [dynamic]Export_Entry,
	star_export_entries:      [dynamic]Export_Entry,
	exported_bindings:        map[string]sp.Span,
	dynamic_imports:          [dynamic]Dynamic_Import_Entry,
	ts_import_equals:         [dynamic]Ts_Import_Equals_Entry,
	import_metas:             [dynamic]sp.Span,
	allocator:                mem.Allocator,
}

// Initialize all internal containers of mr using allocator (zero eager heap allocations).
module_record_init :: proc(mr: ^Module_Record, allocator: mem.Allocator) {
	mr^ = {}
	mr.allocator = allocator
	mr.requested_modules = make(map[string][dynamic]Requested_Module, 0, allocator)
	mr.import_entries = make([dynamic]Import_Entry, 0, 0, allocator)
	mr.local_export_entries = make([dynamic]Export_Entry, 0, 0, allocator)
	mr.indirect_export_entries = make([dynamic]Export_Entry, 0, 0, allocator)
	mr.star_export_entries = make([dynamic]Export_Entry, 0, 0, allocator)
	mr.exported_bindings = make(map[string]sp.Span, 0, allocator)
	mr.dynamic_imports = make([dynamic]Dynamic_Import_Entry, 0, 0, allocator)
	mr.ts_import_equals = make([dynamic]Ts_Import_Equals_Entry, 0, 0, allocator)
	mr.import_metas = make([dynamic]sp.Span, 0, 0, allocator)
}

// Free all internal dynamic arrays and maps owned by mr (including nested requested_modules lists).
module_record_destroy :: proc(mr: ^Module_Record) {
	for _, list in mr.requested_modules {
		delete(list)
	}
	delete(mr.requested_modules)
	delete(mr.import_entries)
	delete(mr.local_export_entries)
	delete(mr.indirect_export_entries)
	delete(mr.star_export_entries)
	delete(mr.exported_bindings)
	delete(mr.dynamic_imports)
	delete(mr.ts_import_equals)
	delete(mr.import_metas)
	mr^ = {}
}

// Append a Requested_Module occurrence under its module specifier key.
@(require_results)
module_record_add_requested_module :: proc(
	mr: ^Module_Record,
	specifier: str.JS_String,
	req: Requested_Module,
) -> mem.Allocator_Error {
	key := string(specifier)
	_, list_ptr, just_inserted, map_err := map_entry(&mr.requested_modules, key)
	if map_err != nil {
		return map_err
	}
	if just_inserted {
		list, list_err := make([dynamic]Requested_Module, 0, 1, mr.allocator)
		if list_err != nil {
			delete_key(&mr.requested_modules, key)
			return list_err
		}
		list_ptr^ = list
	}
	_, append_err := append(list_ptr, req)
	return append_err
}
