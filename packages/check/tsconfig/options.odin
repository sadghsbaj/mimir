#+vet explicit-allocators
package tsconfig

// ECMAScript compilation target (modern strict-first subset).
Target :: enum u8 {
	ES2015 = 0,
	ES2016 = 1,
	ES2017 = 2,
	ES2018 = 3,
	ES2019 = 4,
	ES2020 = 5,
	ES2021 = 6,
	ES2022 = 7,
	ES2023 = 8,
	ES2024 = 9,
	ESNext = 10,
}

// Module emit/semantics kind.
Module_Kind :: enum u8 {
	ESNext   = 0,
	ES2022   = 1,
	ES2020   = 2,
	Node16   = 3,
	NodeNext = 4,
	Preserve = 5,
	CommonJS = 6,
	ES2015   = 7,
	None     = 8,
}

// Module resolution algorithm.
Module_Resolution :: enum u8 {
	Bundler  = 0,
	Node16   = 1,
	NodeNext = 2,
	Node10   = 3,
}

// JSX compilation mode.
Jsx_Mode :: enum u8 {
	None          = 0,
	Preserve      = 1,
	React         = 2,
	React_JSX     = 3,
	React_JSX_Dev = 4,
	React_Native  = 5,
}

// Strategy for determining whether a file is a script or module.
Module_Detection :: enum u8 {
	Auto   = 0,
	Legacy = 1,
	Force  = 2,
}

// Single tsconfig compilerOptions.paths entry mapping a pattern to one or more target templates.
Path_Entry :: struct {
	pattern: string,
	targets: []string,
}

// Presence bit flags for every field in Compiler_Options, enabling clean parent/child inheritance
// and distinguishing omitted fields (e.g. `types` or `lib`) from explicit empty arrays (`[]`).
Option_Flag :: enum u8 {
	Strict                                = 0,
	Strict_Null_Checks                    = 1,
	No_Implicit_Any                       = 2,
	Strict_Function_Types                 = 3,
	Strict_Bind_Call_Apply                = 4,
	Strict_Property_Initialization        = 5,
	No_Implicit_This                      = 6,
	Use_Unknown_In_Catch_Variables        = 7,
	Always_Strict                         = 8,
	Exact_Optional_Property_Types         = 9,
	No_Unchecked_Indexed_Access           = 10,
	No_Implicit_Override                  = 11,
	No_Implicit_Returns                   = 12,
	No_Fallthrough_Cases_In_Switch        = 13,
	No_Property_Access_From_Index_Signature = 14,
	Verbatim_Module_Syntax                = 15,
	Isolated_Modules                      = 16,
	Erasable_Syntax_Only                  = 17,
	Es_Module_Interop                     = 18,
	Allow_Synthetic_Default_Imports       = 19,
	Force_Consistent_Casing_In_File_Names = 20,
	Skip_Lib_Check                        = 21,
	No_Lib                                = 22,
	No_Emit                               = 23,
	Resolve_Json_Module                   = 24,
	Allow_Importing_Ts_Extensions         = 25,
	Module_Detection                      = 26,
	Target                                = 27,
	Module                                = 28,
	Module_Resolution                     = 29,
	Jsx                                   = 30,
	Jsx_Import_Source                     = 31,
	Lib                                   = 32,
	Types                                 = 33,
	Type_Roots                            = 34,
	Base_Url                              = 35,
	Paths                                 = 36,
	Root_Dirs                             = 37,
	Custom_Conditions                     = 38,
	Jsx_Factory                           = 39,
	Jsx_Fragment_Factory                  = 40,
	Allow_Js                              = 41,
	Check_Js                              = 42,
	No_Unused_Locals                      = 43,
	No_Unused_Parameters                  = 44,
	Allow_Unreachable_Code                = 45,
	Allow_Arbitrary_Extensions            = 46,
	Out_Dir                               = 47,
	Declaration_Dir                       = 48,
	Root_Dir                              = 49,
}

Option_Presence :: bit_set[Option_Flag; u64]

#assert(size_of(Option_Presence) == 8 && align_of(Option_Presence) == 8)

// Strict-mode-first modern TypeScript compiler options.
Compiler_Options :: struct {
	// Strict family (strict defaults to true in Mimir strict-first mode; sub-flags inherit strict unless explicitly set,
	// except always_strict which defaults to true per TS 6/7 unless explicitly disabled).
	strict:                                  bool,
	strict_null_checks:                      bool,
	no_implicit_any:                         bool,
	strict_function_types:                   bool,
	strict_bind_call_apply:                  bool,
	strict_property_initialization:          bool,
	no_implicit_this:                        bool,
	use_unknown_in_catch_variables:          bool,
	always_strict:                           bool,

	// Additional type-checking strictness flags.
	exact_optional_property_types:           bool,
	no_unchecked_indexed_access:             bool,
	no_implicit_override:                    bool,
	no_implicit_returns:                     bool,
	no_fallthrough_cases_in_switch:          bool,
	no_property_access_from_index_signature: bool,
	no_unused_locals:                        bool,
	no_unused_parameters:                    bool,
	allow_unreachable_code:                  bool,

	// Module, interop, and emit flags.
	verbatim_module_syntax:                  bool,
	isolated_modules:                        bool,
	erasable_syntax_only:                    bool,
	es_module_interop:                       bool,
	allow_synthetic_default_imports:         bool,
	force_consistent_casing_in_file_names:   bool,
	skip_lib_check:                          bool,
	no_lib:                                  bool,
	no_emit:                                 bool,
	resolve_json_module:                     bool,
	allow_importing_ts_extensions:           bool,
	allow_arbitrary_extensions:              bool,
	allow_js:                                bool,
	check_js:                                bool,

	// Enum options.
	module_detection:                        Module_Detection,
	target:                                  Target,
	module:                                  Module_Kind,
	module_resolution:                       Module_Resolution,
	jsx:                                     Jsx_Mode,

	// String and path-list options (arena-allocated when loaded via parser).
	jsx_import_source:                       string,
	jsx_factory:                             string,
	jsx_fragment_factory:                    string,
	lib:                                     []string,
	types:                                   []string,
	type_roots:                              []string,
	base_url:                                string,
	out_dir:                                 string,
	declaration_dir:                         string,
	root_dir:                                string,
	paths:                                   []Path_Entry,
	root_dirs:                               []string,
	custom_conditions:                       []string,

	// Tracks which options were explicitly specified in this config or its extends chain.
	present:                                 Option_Presence,
}

// Resolved TypeScript project configuration (all slices/strings arena-allocated).
Tsconfig :: struct {
	config_path: string,
	config_dir:  string,
	options:     Compiler_Options,
	files:       []string,
	include:     []string,
	exclude:     []string,
	references:  []string,
	has_files:   bool,
	has_include: bool,
	has_exclude: bool,
}

// Return Mimir's canonical strict-mode-first default Compiler_Options.
@(require_results)
default_compiler_options :: proc "contextless" () -> Compiler_Options {
	opts: Compiler_Options
	finalize_compiler_options(&opts)
	return opts
}

// Return true iff `compilerOptions.types` was explicitly specified (distinguishes `[]` from omitted).
@(require_results)
has_explicit_types :: #force_inline proc "contextless" (opts: ^Compiler_Options) -> bool {
	return opts != nil && .Types in opts.present
}

// Return true iff `compilerOptions.lib` was explicitly specified (distinguishes `[]` from omitted).
@(require_results)
has_explicit_lib :: #force_inline proc "contextless" (opts: ^Compiler_Options) -> bool {
	return opts != nil && .Lib in opts.present
}

// Apply Mimir strict-first defaults and TypeScript derived option defaults to any unset fields.
finalize_compiler_options :: proc "contextless" (opts: ^Compiler_Options) {
	if opts == nil {
		return
	}

	// Mimir strict-first default: strict = true unless explicitly overridden.
	if .Strict not_in opts.present {
		opts.strict = true
	}

	// Strict sub-flags inherit effective `strict` when not explicitly set anywhere in the config chain.
	if .Strict_Null_Checks not_in opts.present {
		opts.strict_null_checks = opts.strict
	}
	if .No_Implicit_Any not_in opts.present {
		opts.no_implicit_any = opts.strict
	}
	if .Strict_Function_Types not_in opts.present {
		opts.strict_function_types = opts.strict
	}
	if .Strict_Bind_Call_Apply not_in opts.present {
		opts.strict_bind_call_apply = opts.strict
	}
	if .Strict_Property_Initialization not_in opts.present {
		opts.strict_property_initialization = opts.strict
	}
	if .No_Implicit_This not_in opts.present {
		opts.no_implicit_this = opts.strict
	}
	if .Use_Unknown_In_Catch_Variables not_in opts.present {
		opts.use_unknown_in_catch_variables = opts.strict
	}
	// TypeScript 6/7 default: alwaysStrict defaults to true unless explicitly set to false.
	if .Always_Strict not_in opts.present {
		opts.always_strict = true
	}

	// Modern target & module defaults.
	if .Target not_in opts.present {
		opts.target = .ES2022
	}
	if .Module not_in opts.present {
		opts.module = .ESNext
	}
	if .Module_Resolution not_in opts.present {
		switch opts.module {
		case .Node16:
			opts.module_resolution = .Node16
		case .NodeNext:
			opts.module_resolution = .NodeNext
		case .Preserve, .ESNext, .ES2022, .ES2020, .ES2015:
			opts.module_resolution = .Bundler
		case .CommonJS, .None:
			opts.module_resolution = .Node10
		}
	}
	if .Module_Detection not_in opts.present {
		opts.module_detection = .Auto
	}
	if .Jsx not_in opts.present {
		opts.jsx = .None
	}

	// Derived interop and isolation defaults (matching TypeScript 5.x).
	if .Es_Module_Interop not_in opts.present {
		if opts.module == .Node16 || opts.module == .NodeNext || opts.module == .Preserve {
			opts.es_module_interop = true
		}
	}
	if .Allow_Synthetic_Default_Imports not_in opts.present {
		if opts.es_module_interop || opts.module == .Preserve || opts.module_resolution == .Bundler {
			opts.allow_synthetic_default_imports = true
		}
	}
	if .Isolated_Modules not_in opts.present && opts.verbatim_module_syntax {
		opts.isolated_modules = true
	}
	if .Allow_Js not_in opts.present && opts.check_js {
		opts.allow_js = true
	}
	if .Allow_Unreachable_Code not_in opts.present {
		opts.allow_unreachable_code = true
	}
}

// Merge `child` onto `base`, overwriting every option present in `child.present`.
merge_compiler_options :: proc "contextless" (dst: ^Compiler_Options, child: ^Compiler_Options) {
	if dst == nil || child == nil {
		return
	}
	p := child.present
	if .Strict in p {
		dst.strict = child.strict
	}
	if .Strict_Null_Checks in p {
		dst.strict_null_checks = child.strict_null_checks
	}
	if .No_Implicit_Any in p {
		dst.no_implicit_any = child.no_implicit_any
	}
	if .Strict_Function_Types in p {
		dst.strict_function_types = child.strict_function_types
	}
	if .Strict_Bind_Call_Apply in p {
		dst.strict_bind_call_apply = child.strict_bind_call_apply
	}
	if .Strict_Property_Initialization in p {
		dst.strict_property_initialization = child.strict_property_initialization
	}
	if .No_Implicit_This in p {
		dst.no_implicit_this = child.no_implicit_this
	}
	if .Use_Unknown_In_Catch_Variables in p {
		dst.use_unknown_in_catch_variables = child.use_unknown_in_catch_variables
	}
	if .Always_Strict in p {
		dst.always_strict = child.always_strict
	}
	if .Exact_Optional_Property_Types in p {
		dst.exact_optional_property_types = child.exact_optional_property_types
	}
	if .No_Unchecked_Indexed_Access in p {
		dst.no_unchecked_indexed_access = child.no_unchecked_indexed_access
	}
	if .No_Implicit_Override in p {
		dst.no_implicit_override = child.no_implicit_override
	}
	if .No_Implicit_Returns in p {
		dst.no_implicit_returns = child.no_implicit_returns
	}
	if .No_Fallthrough_Cases_In_Switch in p {
		dst.no_fallthrough_cases_in_switch = child.no_fallthrough_cases_in_switch
	}
	if .No_Property_Access_From_Index_Signature in p {
		dst.no_property_access_from_index_signature = child.no_property_access_from_index_signature
	}
	if .No_Unused_Locals in p {
		dst.no_unused_locals = child.no_unused_locals
	}
	if .No_Unused_Parameters in p {
		dst.no_unused_parameters = child.no_unused_parameters
	}
	if .Allow_Unreachable_Code in p {
		dst.allow_unreachable_code = child.allow_unreachable_code
	}
	if .Verbatim_Module_Syntax in p {
		dst.verbatim_module_syntax = child.verbatim_module_syntax
	}
	if .Isolated_Modules in p {
		dst.isolated_modules = child.isolated_modules
	}
	if .Erasable_Syntax_Only in p {
		dst.erasable_syntax_only = child.erasable_syntax_only
	}
	if .Es_Module_Interop in p {
		dst.es_module_interop = child.es_module_interop
	}
	if .Allow_Synthetic_Default_Imports in p {
		dst.allow_synthetic_default_imports = child.allow_synthetic_default_imports
	}
	if .Force_Consistent_Casing_In_File_Names in p {
		dst.force_consistent_casing_in_file_names = child.force_consistent_casing_in_file_names
	}
	if .Skip_Lib_Check in p {
		dst.skip_lib_check = child.skip_lib_check
	}
	if .No_Lib in p {
		dst.no_lib = child.no_lib
	}
	if .No_Emit in p {
		dst.no_emit = child.no_emit
	}
	if .Resolve_Json_Module in p {
		dst.resolve_json_module = child.resolve_json_module
	}
	if .Allow_Importing_Ts_Extensions in p {
		dst.allow_importing_ts_extensions = child.allow_importing_ts_extensions
	}
	if .Allow_Arbitrary_Extensions in p {
		dst.allow_arbitrary_extensions = child.allow_arbitrary_extensions
	}
	if .Allow_Js in p {
		dst.allow_js = child.allow_js
	}
	if .Check_Js in p {
		dst.check_js = child.check_js
	}
	if .Module_Detection in p {
		dst.module_detection = child.module_detection
	}
	if .Target in p {
		dst.target = child.target
	}
	if .Module in p {
		dst.module = child.module
	}
	if .Module_Resolution in p {
		dst.module_resolution = child.module_resolution
	}
	if .Jsx in p {
		dst.jsx = child.jsx
	}
	if .Jsx_Import_Source in p {
		dst.jsx_import_source = child.jsx_import_source
	}
	if .Jsx_Factory in p {
		dst.jsx_factory = child.jsx_factory
	}
	if .Jsx_Fragment_Factory in p {
		dst.jsx_fragment_factory = child.jsx_fragment_factory
	}
	if .Lib in p {
		dst.lib = child.lib
	}
	if .Types in p {
		dst.types = child.types
	}
	if .Type_Roots in p {
		dst.type_roots = child.type_roots
	}
	if .Base_Url in p {
		dst.base_url = child.base_url
	}
	if .Out_Dir in p {
		dst.out_dir = child.out_dir
	}
	if .Declaration_Dir in p {
		dst.declaration_dir = child.declaration_dir
	}
	if .Root_Dir in p {
		dst.root_dir = child.root_dir
	}
	if .Paths in p {
		dst.paths = child.paths
	}
	if .Root_Dirs in p {
		dst.root_dirs = child.root_dirs
	}
	if .Custom_Conditions in p {
		dst.custom_conditions = child.custom_conditions
	}
	dst.present += p
}

// Parse a case-insensitive Target enum value ("es2015"/"es6" .. "es2024", "es2025"/"esnext").
@(require_results)
parse_target :: proc "contextless" (s: string) -> (Target, bool) {
	if ascii_eq_fold(s, "es2015") || ascii_eq_fold(s, "es6") {
		return .ES2015, true
	}
	if ascii_eq_fold(s, "es2016") || ascii_eq_fold(s, "es7") {
		return .ES2016, true
	}
	if ascii_eq_fold(s, "es2017") {
		return .ES2017, true
	}
	if ascii_eq_fold(s, "es2018") {
		return .ES2018, true
	}
	if ascii_eq_fold(s, "es2019") {
		return .ES2019, true
	}
	if ascii_eq_fold(s, "es2020") {
		return .ES2020, true
	}
	if ascii_eq_fold(s, "es2021") {
		return .ES2021, true
	}
	if ascii_eq_fold(s, "es2022") {
		return .ES2022, true
	}
	if ascii_eq_fold(s, "es2023") {
		return .ES2023, true
	}
	if ascii_eq_fold(s, "es2024") {
		return .ES2024, true
	}
	if ascii_eq_fold(s, "esnext") || ascii_eq_fold(s, "es2025") {
		return .ESNext, true
	}
	return .ES2022, false
}

// Parse a case-insensitive Module_Kind enum value.
@(require_results)
parse_module_kind :: proc "contextless" (s: string) -> (Module_Kind, bool) {
	if ascii_eq_fold(s, "esnext") {
		return .ESNext, true
	}
	if ascii_eq_fold(s, "es2022") {
		return .ES2022, true
	}
	if ascii_eq_fold(s, "es2020") {
		return .ES2020, true
	}
	if ascii_eq_fold(s, "es2015") || ascii_eq_fold(s, "es6") {
		return .ES2015, true
	}
	if ascii_eq_fold(s, "node16") {
		return .Node16, true
	}
	if ascii_eq_fold(s, "nodenext") || ascii_eq_fold(s, "node18") || ascii_eq_fold(s, "node20") {
		return .NodeNext, true
	}
	if ascii_eq_fold(s, "preserve") {
		return .Preserve, true
	}
	if ascii_eq_fold(s, "commonjs") {
		return .CommonJS, true
	}
	return .ESNext, false
}

// Parse a case-insensitive Module_Resolution enum value ("node" aliases "node10").
@(require_results)
parse_module_resolution :: proc "contextless" (s: string) -> (Module_Resolution, bool) {
	if ascii_eq_fold(s, "bundler") {
		return .Bundler, true
	}
	if ascii_eq_fold(s, "node16") {
		return .Node16, true
	}
	if ascii_eq_fold(s, "nodenext") {
		return .NodeNext, true
	}
	if ascii_eq_fold(s, "node10") || ascii_eq_fold(s, "node") {
		return .Node10, true
	}
	return .Bundler, false
}

// Parse a case-insensitive Jsx_Mode enum value.
@(require_results)
parse_jsx_mode :: proc "contextless" (s: string) -> (Jsx_Mode, bool) {
	if ascii_eq_fold(s, "none") {
		return .None, true
	}
	if ascii_eq_fold(s, "preserve") {
		return .Preserve, true
	}
	if ascii_eq_fold(s, "react") {
		return .React, true
	}
	if ascii_eq_fold(s, "react-jsx") {
		return .React_JSX, true
	}
	if ascii_eq_fold(s, "react-jsxdev") {
		return .React_JSX_Dev, true
	}
	if ascii_eq_fold(s, "react-native") {
		return .React_Native, true
	}
	return .None, false
}

// Parse a case-insensitive Module_Detection enum value.
@(require_results)
parse_module_detection :: proc "contextless" (s: string) -> (Module_Detection, bool) {
	if ascii_eq_fold(s, "auto") {
		return .Auto, true
	}
	if ascii_eq_fold(s, "legacy") {
		return .Legacy, true
	}
	if ascii_eq_fold(s, "force") {
		return .Force, true
	}
	return .Auto, false
}

// --- Shared ASCII helpers (package-internal) ---

@(private, require_results)
ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private, require_results)
ascii_eq_fold :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if ascii_lower(a[i]) != ascii_lower(b[i]) {
			return false
		}
	}
	return true
}
