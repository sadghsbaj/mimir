package tsconfig

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"

@(private = "file")
Vfs_Entry :: struct {
	path: string,
	body: string,
}

@(private = "file")
Vfs :: struct {
	entries: []Vfs_Entry,
}

@(private = "file")
vfs_reader :: proc(path: string, alloc: mem.Allocator, user_data: rawptr) -> (string, bool) {
	_ = alloc
	vfs := (^Vfs)(user_data)
	if vfs == nil {
		return "", false
	}
	for e in vfs.entries {
		if e.path == path {
			return e.body, true
		}
	}
	return "", false
}

@(private = "file")
has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code, tag := "") -> bool {
	if bag == nil {
		return false
	}
	for d in bag.items {
		if d.code == code && (len(tag) == 0 || d.tag == tag) {
			return true
		}
	}
	return false
}

@(test)
test_defaults_and_empty_tsconfig :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	res := parse_tsconfig_source(&a, "/proj/tsconfig.json", "{}", &bag)
	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, res.config.config_path, "/proj/tsconfig.json")
	testing.expect_value(t, res.config.config_dir, "/proj")

	o := &res.config.options
	// Mimir strict-first defaults.
	testing.expect(t, o.strict)
	testing.expect(t, o.strict_null_checks)
	testing.expect(t, o.no_implicit_any)
	testing.expect(t, o.strict_function_types)
	testing.expect(t, o.strict_bind_call_apply)
	testing.expect(t, o.strict_property_initialization)
	testing.expect(t, o.no_implicit_this)
	testing.expect(t, o.use_unknown_in_catch_variables)
	testing.expect(t, o.always_strict)

	// Modern defaults.
	testing.expect_value(t, o.target, Target.ES2022)
	testing.expect_value(t, o.module, Module_Kind.ESNext)
	testing.expect_value(t, o.module_resolution, Module_Resolution.Bundler)
	testing.expect_value(t, o.jsx, Jsx_Mode.None)
	testing.expect_value(t, o.module_detection, Module_Detection.Auto)
	testing.expect(t, o.allow_synthetic_default_imports)
	testing.expect(t, !has_explicit_types(o))
	testing.expect(t, !has_explicit_lib(o))
}

@(test)
test_jsonc_comments_trailing_commas_and_all_options :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	src := `{
		// Line comment
		/* Block comment */
		"compilerOptions": {
			"target": "ES2024",
			"module": "NodeNext",
			"moduleResolution": "NodeNext",
			"jsx": "react-jsx",
			"jsxImportSource": "preact",
			"jsxFactory": "h",
			"jsxFragmentFactory": "Fragment",
			"allowJs": true,
			"moduleDetection": "force",
			"strict": true,
			"exactOptionalPropertyTypes": true,
			"noUncheckedIndexedAccess": true,
			"noImplicitOverride": true,
			"noImplicitReturns": true,
			"noFallthroughCasesInSwitch": true,
			"noPropertyAccessFromIndexSignature": true,
			"verbatimModuleSyntax": true,
			"erasableSyntaxOnly": true,
			"forceConsistentCasingInFileNames": true,
			"skipLibCheck": true,
			"noLib": false,
			"noEmit": true,
			"resolveJsonModule": true,
			"allowImportingTsExtensions": true,
			"lib": ["ES2024", "DOM",],
			"types": ["node",],
			"typeRoots": ["./typings",],
			"baseUrl": ".",
			"paths": {
				"@/*": ["./src/*",],
				"@shared/*": ["./packages/shared/src/*", "./fallback/*",],
			},
			"rootDirs": ["./src", "./generated",],
			"customConditions": ["my-cond", "development",],
			"unknownFutureFlag": 12345, // ignored cleanly
		},
		"files": ["./src/entry.ts",],
		"include": ["src/**/*",],
		"exclude": ["dist", "**/*.spec.ts",],
		"references": [
			{ "path": "./packages/core", },
		],
	}`

	res := parse_tsconfig_source(&a, "/workspace/tsconfig.json", src, &bag)
	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(bag.items), 0)

	o := &res.config.options
	testing.expect_value(t, o.target, Target.ES2024)
	testing.expect_value(t, o.module, Module_Kind.NodeNext)
	testing.expect_value(t, o.module_resolution, Module_Resolution.NodeNext)
	testing.expect_value(t, o.jsx, Jsx_Mode.React_JSX)
	testing.expect_value(t, o.jsx_import_source, "preact")
	testing.expect_value(t, o.jsx_factory, "h")
	testing.expect_value(t, o.jsx_fragment_factory, "Fragment")
	testing.expect(t, o.allow_js)
	testing.expect(t, tsconfig_matches_file(&res.config, "src/App.jsx"))
	testing.expect(t, tsconfig_matches_file(&res.config, "src/App.tsx"))
	testing.expect_value(t, o.module_detection, Module_Detection.Force)
	testing.expect(t, o.exact_optional_property_types)
	testing.expect(t, o.no_unchecked_indexed_access)
	testing.expect(t, o.no_implicit_override)
	testing.expect(t, o.no_implicit_returns)
	testing.expect(t, o.no_fallthrough_cases_in_switch)
	testing.expect(t, o.no_property_access_from_index_signature)
	testing.expect(t, o.verbatim_module_syntax)
	// Derived from verbatimModuleSyntax when not explicitly set:
	testing.expect(t, o.isolated_modules)
	testing.expect(t, o.erasable_syntax_only)
	// Derived from module=NodeNext:
	testing.expect(t, o.es_module_interop)
	testing.expect(t, o.allow_synthetic_default_imports)
	testing.expect(t, o.force_consistent_casing_in_file_names)
	testing.expect(t, o.skip_lib_check)
	testing.expect(t, !o.no_lib)
	testing.expect(t, o.no_emit)
	testing.expect(t, o.resolve_json_module)
	testing.expect(t, o.allow_importing_ts_extensions)

	testing.expect(t, has_explicit_lib(o))
	testing.expect_value(t, len(o.lib), 2)
	testing.expect_value(t, o.lib[0], "ES2024")
	testing.expect_value(t, o.lib[1], "DOM")

	testing.expect(t, has_explicit_types(o))
	testing.expect_value(t, len(o.types), 1)
	testing.expect_value(t, o.types[0], "node")

	testing.expect_value(t, len(o.type_roots), 1)
	testing.expect_value(t, o.type_roots[0], "typings")
	testing.expect_value(t, o.base_url, ".")

	testing.expect_value(t, len(o.paths), 2)
	testing.expect_value(t, o.paths[0].pattern, "@/*")
	testing.expect_value(t, len(o.paths[0].targets), 1)
	testing.expect_value(t, o.paths[0].targets[0], "src/*")
	testing.expect_value(t, o.paths[1].pattern, "@shared/*")
	testing.expect_value(t, len(o.paths[1].targets), 2)
	testing.expect_value(t, o.paths[1].targets[0], "packages/shared/src/*")
	testing.expect_value(t, o.paths[1].targets[1], "fallback/*")

	testing.expect_value(t, len(o.root_dirs), 2)
	testing.expect_value(t, o.root_dirs[0], "src")
	testing.expect_value(t, o.root_dirs[1], "generated")

	testing.expect_value(t, len(o.custom_conditions), 2)
	testing.expect_value(t, o.custom_conditions[0], "my-cond")
	testing.expect_value(t, o.custom_conditions[1], "development")

	testing.expect(t, res.config.has_files)
	testing.expect_value(t, len(res.config.files), 1)
	testing.expect_value(t, res.config.files[0], "src/entry.ts")
	testing.expect(t, res.config.has_include)
	testing.expect_value(t, res.config.include[0], "src/**/*")
	testing.expect(t, res.config.has_exclude)
	testing.expect_value(t, len(res.config.exclude), 2)
	testing.expect_value(t, len(res.config.references), 1)
	testing.expect_value(t, res.config.references[0], "packages/core")
}

@(test)
test_strict_inheritance_and_child_overrides :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Single config: strict=false with explicit strictNullChecks=true.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": {
				"strict": false,
				"strictNullChecks": true
			}
		}`)
		testing.expect(t, !res.has_errors)
		o := &res.config.options
		testing.expect(t, !o.strict)
		testing.expect(t, o.strict_null_checks)
		testing.expect(t, !o.no_implicit_any)
		testing.expect(t, !o.strict_function_types)
		testing.expect(t, !o.strict_bind_call_apply)
		testing.expect(t, !o.strict_property_initialization)
		testing.expect(t, !o.no_implicit_this)
		testing.expect(t, !o.use_unknown_in_catch_variables)
		// TS 6/7 default: alwaysStrict defaults to true even when strict is false unless explicitly disabled.
		testing.expect(t, o.always_strict)
	}

	// 2. Parent sets strict=true + noImplicitAny=false; child overrides strictNullChecks=false.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/repo/tsconfig.base.json",
					body = `{
						"compilerOptions": {
							"strict": true,
							"noImplicitAny": false,
							"target": "ES2020"
						}
					}`,
				},
				{
					path = "/repo/app/tsconfig.json",
					body = `{
						"extends": "../tsconfig.base",
						"compilerOptions": {
							"strictNullChecks": false,
							"noUncheckedIndexedAccess": true
						}
					}`,
				},
			},
		}

		res := load_tsconfig(&a, "/repo/app/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		o := &res.config.options
		testing.expect(t, o.strict)
		testing.expect(t, !o.no_implicit_any)
		testing.expect(t, !o.strict_null_checks)
		testing.expect(t, o.strict_function_types)
		testing.expect(t, o.strict_bind_call_apply)
		testing.expect(t, o.strict_property_initialization)
		testing.expect(t, o.no_implicit_this)
		testing.expect(t, o.use_unknown_in_catch_variables)
		testing.expect(t, o.always_strict)
		testing.expect(t, o.no_unchecked_indexed_access)
		testing.expect_value(t, o.target, Target.ES2020)
	}

	// 3. Parent sets strict=true; child overrides strict=false (all non-explicit sub-flags flip false).
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/repo/base.json",
					body = `{ "compilerOptions": { "strict": true } }`,
				},
				{
					path = "/repo/child.json",
					body = `{ "extends": "./base.json", "compilerOptions": { "strict": false } }`,
				},
			},
		}
		res := load_tsconfig(&a, "/repo/child.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		o := &res.config.options
		testing.expect(t, !o.strict)
		testing.expect(t, !o.strict_null_checks)
		testing.expect(t, !o.no_implicit_any)
	}
}

@(test)
test_array_extends_precedence_and_node_modules :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	vfs := Vfs{
		entries = []Vfs_Entry{
			{
				path = "/mono/node_modules/@tsconfig/base/tsconfig.json",
				body = `{
					"compilerOptions": {
						"target": "ES2019",
						"module": "CommonJS",
						"noImplicitReturns": true,
						"skipLibCheck": true
					}
				}`,
			},
			{
				path = "/mono/configs/strict.json",
				body = `{
					"compilerOptions": {
						"target": "ES2022",
						"noImplicitReturns": false,
						"exactOptionalPropertyTypes": true
					}
				}`,
			},
			{
				path = "/mono/packages/web/tsconfig.json",
				body = `{
					"extends": ["@tsconfig/base", "../../configs/strict"],
					"compilerOptions": {
						"module": "ESNext"
					}
				}`,
			},
		},
	}

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	res := load_tsconfig(&a, "/mono/packages/web/tsconfig.json", &bag, Load_Options{
		reader    = vfs_reader,
		user_data = &vfs,
	})
	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(bag.items), 0)

	o := &res.config.options
	// From strict.json overriding @tsconfig/base:
	testing.expect_value(t, o.target, Target.ES2022)
	testing.expect(t, !o.no_implicit_returns)
	testing.expect(t, o.exact_optional_property_types)
	// From @tsconfig/base (not overridden):
	testing.expect(t, o.skip_lib_check)
	// From child overriding @tsconfig/base:
	testing.expect_value(t, o.module, Module_Kind.ESNext)
}

@(test)
test_config_dir_substitution_and_parent_rebasing :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	vfs := Vfs{
		entries = []Vfs_Entry{
			{
				path = "/repo/configs/base.json",
				body = `{
					"compilerOptions": {
						"paths": {
							"@app/*": ["${configDir}/src/*"],
							"@shared/*": ["./shared-types/*"]
						},
						"rootDirs": ["${configDir}/src", "./gen"]
					},
					"include": ["${configDir}/src/**/*"],
					"exclude": ["${configDir}/dist"]
				}`,
			},
			{
				path = "/repo/apps/web/tsconfig.json",
				body = `{
					"extends": "../../configs/base.json"
				}`,
			},
		},
	}

	res := load_tsconfig(&a, "/repo/apps/web/tsconfig.json", nil, Load_Options{
		reader    = vfs_reader,
		user_data = &vfs,
	})
	testing.expect(t, !res.has_errors)

	// ${configDir} resolves to the extending child's directory (/repo/apps/web).
	testing.expect_value(t, len(res.config.include), 1)
	testing.expect_value(t, res.config.include[0], "/repo/apps/web/src/**/*")
	testing.expect_value(t, len(res.config.exclude), 1)
	testing.expect_value(t, res.config.exclude[0], "/repo/apps/web/dist")

	// paths: ${configDir} resolves to child; plain relative rebases to parent dir (/repo/configs).
	testing.expect_value(t, len(res.config.options.paths), 2)
	testing.expect_value(t, res.config.options.paths[0].targets[0], "/repo/apps/web/src/*")
	testing.expect_value(t, res.config.options.paths[1].targets[0], "/repo/configs/shared-types/*")

	// rootDirs: mixed ${configDir} and parent-relative.
	testing.expect_value(t, len(res.config.options.root_dirs), 2)
	testing.expect_value(t, res.config.options.root_dirs[0], "/repo/apps/web/src")
	testing.expect_value(t, res.config.options.root_dirs[1], "/repo/configs/gen")
}

@(test)
test_types_empty_vs_omitted :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	r_omitted := parse_tsconfig_source(&a, "/p/tsconfig.json", `{ "compilerOptions": {} }`)
	testing.expect(t, !r_omitted.has_errors)
	testing.expect(t, !has_explicit_types(&r_omitted.config.options))
	testing.expect_value(t, len(r_omitted.config.options.types), 0)
	testing.expect(t, !has_explicit_lib(&r_omitted.config.options))

	r_empty := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
		"compilerOptions": {
			"types": [],
			"lib": []
		}
	}`)
	testing.expect(t, !r_empty.has_errors)
	testing.expect(t, has_explicit_types(&r_empty.config.options))
	testing.expect_value(t, len(r_empty.config.options.types), 0)
	testing.expect(t, has_explicit_lib(&r_empty.config.options))
	testing.expect_value(t, len(r_empty.config.options.lib), 0)
}

@(test)
test_extends_cycle_detection :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	vfs := Vfs{
		entries = []Vfs_Entry{
			{path = "/p/a.json", body = `{ "extends": "./b.json" }`},
			{path = "/p/b.json", body = `{ "extends": "./c.json" }`},
			{path = "/p/c.json", body = `{ "extends": "./a.json" }`},
		},
	}

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	res := load_tsconfig(&a, "/p/a.json", &bag, Load_Options{
		reader    = vfs_reader,
		user_data = &vfs,
	})
	testing.expect(t, res.has_errors)
	testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.extends_cycle"))
}

@(test)
test_error_diagnostics_malformed_and_invalid_enums :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Malformed JSON.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{ "compilerOptions": { "strict": `, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_json"))
	}

	// 2. Root not an object.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `[1, 2, 3]`, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.root_not_object"))
	}

	// 3. Invalid enum values and wrong option types.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": {
				"target": "ES1999",
				"module": "AMD",
				"moduleResolution": "classic",
				"jsx": "svelte",
				"moduleDetection": "magic",
				"strict": "yes",
				"lib": "ES2022"
			}
		}`, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_target"))
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_module"))
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_module_resolution"))
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_jsx"))
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_module_detection"))
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_option_type"))
	}

	// 4. Missing file via load_tsconfig.
	{
		vfs := Vfs{}
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := load_tsconfig(&a, "/missing/tsconfig.json", &bag, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.file_not_found"))
	}
}

@(test)
test_glob_matching_and_ts_extensions :: proc(t: ^testing.T) {
	// TS file extensions.
	testing.expect(t, is_ts_file("src/index.ts"))
	testing.expect(t, is_ts_file("src/App.tsx"))
	testing.expect(t, is_ts_file("src/mod.mts"))
	testing.expect(t, is_ts_file("src/mod.cts"))
	testing.expect(t, is_ts_file("types/global.d.ts"))
	testing.expect(t, is_ts_file("types/mod.d.mts"))
	testing.expect(t, is_ts_file("types/cjs.d.cts"))
	testing.expect(t, !is_ts_file("src/index.js"))
	testing.expect(t, !is_ts_file("src/data.json"))
	testing.expect(t, !is_ts_file(".ts"))
	testing.expect(t, is_dts_file("foo.d.ts"))
	testing.expect(t, is_dts_file("foo.d.mts"))
	testing.expect(t, is_dts_file("foo.d.cts"))
	testing.expect(t, !is_dts_file("foo.ts"))

	// Default excludes.
	testing.expect(t, is_default_excluded("node_modules/pkg/index.d.ts"))
	testing.expect(t, is_default_excluded("packages/a/node_modules/x.ts"))
	testing.expect(t, is_default_excluded("bower_components/x.ts"))
	testing.expect(t, is_default_excluded("jspm_packages/x.ts"))
	testing.expect(t, !is_default_excluded("src/my_node_modules/x.ts"))

	// Glob patterns.
	testing.expect(t, glob_match("src", "src/index.ts"))
	testing.expect(t, glob_match("src", "src/a/b/c.ts"))
	testing.expect(t, !glob_match("src", "src2/index.ts"))
	testing.expect(t, glob_match("src/", "src/nested/foo.ts"))
	testing.expect(t, glob_match("src/*", "src/a.ts"))
	testing.expect(t, !glob_match("src/*", "src/sub/a.ts"))
	testing.expect(t, glob_match("src/**/*", "src/a.ts"))
	testing.expect(t, glob_match("src/**/*", "src/sub/deep/a.ts"))
	testing.expect(t, glob_match("**/*.test.ts", "foo.test.ts"))
	testing.expect(t, glob_match("**/*.test.ts", "src/a/b/foo.test.ts"))
	testing.expect(t, !glob_match("**/*.test.ts", "src/foo.ts"))
	testing.expect(t, glob_match("src/**/index.ts", "src/index.ts"))
	testing.expect(t, glob_match("src/**/index.ts", "src/a/b/index.ts"))
	testing.expect(t, glob_match("src/a?.ts", "src/a1.ts"))
	testing.expect(t, !glob_match("src/a?.ts", "src/a12.ts"))
	testing.expect(t, glob_match("src/index.ts", "src/index.ts"))
	testing.expect(t, !glob_match("src/index.ts", "src/index.ts/other.ts"))
	testing.expect(t, glob_match("./src/**/*.ts", "src\\sub\\file.ts"))

	// Full tsconfig_matches_file semantics.
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
		"files": ["vendor/kept.ts"],
		"include": ["src"],
		"exclude": ["**/*.test.ts", "vendor"]
	}`)
	testing.expect(t, !res.has_errors)
	// Explicit `files` bypasses `exclude`.
	testing.expect(t, tsconfig_matches_file(&res.config, "vendor/kept.ts"))
	testing.expect(t, !tsconfig_matches_file(&res.config, "vendor/other.ts"))
	// `include` matches TS files under src, excluding tests and non-TS.
	testing.expect(t, tsconfig_matches_file(&res.config, "src/app.ts"))
	testing.expect(t, tsconfig_matches_file(&res.config, "src/nested/Button.tsx"))
	testing.expect(t, !tsconfig_matches_file(&res.config, "src/app.test.ts"))
	testing.expect(t, !tsconfig_matches_file(&res.config, "src/readme.md"))
	testing.expect(t, !tsconfig_matches_file(&res.config, "other/file.ts"))

	// Default include + default exclude when neither is specified.
	res_def := parse_tsconfig_source(&a, "/p/tsconfig.json", `{}`)
	testing.expect(t, tsconfig_matches_file(&res_def.config, "src/main.ts"))
	testing.expect(t, !tsconfig_matches_file(&res_def.config, "node_modules/pkg/index.d.ts"))
}

@(test)
test_tsconfig_matches_file_with_extensions :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	extra_exts := [?]string{".svelte"}

	// Explicit include & exclude.
	res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
		"include": ["src/**/*"],
		"exclude": ["src/excluded/**", "**/*.spec.svelte"]
	}`)
	testing.expect(t, !res.has_errors)

	// Default tsconfig_matches_file must NOT match .svelte.
	testing.expect(t, !tsconfig_matches_file(&res.config, "src/App.svelte"))

	// With extra_extensions = {".svelte"}: matches .svelte (case-insensitive) and .ts.
	testing.expect(t, tsconfig_matches_file_with_extensions(&res.config, "src/App.svelte", extra_exts[:]))
	testing.expect(t, tsconfig_matches_file_with_extensions(&res.config, "src/nested/Button.SVELTE", extra_exts[:]))
	testing.expect(t, tsconfig_matches_file_with_extensions(&res.config, "src/main.ts", extra_exts[:]))

	// Rejects non-matching extensions and bare dotfiles without a stem.
	testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "src/style.css", extra_exts[:]))
	testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "src/README.md", extra_exts[:]))
	testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "src/.svelte", extra_exts[:]))

	// Respects `include` and `exclude`.
	testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "other/App.svelte", extra_exts[:]))
	testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "src/excluded/App.svelte", extra_exts[:]))
	testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "src/Button.spec.svelte", extra_exts[:]))

	// Default exclude (`node_modules`) still applies when `exclude` is omitted.
	res_def := parse_tsconfig_source(&a, "/p/tsconfig.json", `{}`)
	testing.expect(t, !res_def.has_errors)
	testing.expect(t, tsconfig_matches_file_with_extensions(&res_def.config, "src/App.svelte", extra_exts[:]))
	testing.expect(t, !tsconfig_matches_file_with_extensions(&res_def.config, "node_modules/ui/Button.svelte", extra_exts[:]))

	// Invalid extension entries (empty, ".", missing leading dot) are safely ignored.
	bad_exts := [?]string{"", ".", "svelte"}
	testing.expect(t, !tsconfig_matches_file_with_extensions(&res_def.config, "src/App.svelte", bad_exts[:]))
}

@(test)
test_zero_implicit_allocator_usage :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	// Prove parse_tsconfig_source and glob_match never touch context.allocator.
	saved_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = saved_alloc

	res := parse_tsconfig_source(&a, "/app/tsconfig.json", `{
		"compilerOptions": {
			"target": "ES2023",
			"paths": { "@/*": ["${configDir}/src/*"] }
		},
		"include": ["src/**/*"]
	}`, &bag)

	testing.expect(t, !res.has_errors)
	testing.expect_value(t, res.config.options.target, Target.ES2023)
	testing.expect_value(t, res.config.options.paths[0].targets[0], "/app/src/*")
	testing.expect(t, tsconfig_matches_file(&res.config, "src/index.ts"))
}

@(private = "file")
_make_reader_pattern :: proc(n: int, alloc := context.allocator) -> []u8 {
	buf := make([]u8, n, alloc)
	for i in 0 ..< n {
		buf[i] = u8(32 + ((i * 41 + i / 193) % 95))
	}
	return buf
}

@(test)
test_default_os_file_reader_boundaries :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 2 * 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-tsconfig-io-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove(tmp_dir)

	p_empty := strings.concatenate({tmp_dir, "/empty.json"}, context.allocator)
	p_small := strings.concatenate({tmp_dir, "/small.json"}, context.allocator)
	p_exact := strings.concatenate({tmp_dir, "/exact_8192.txt"}, context.allocator)
	p_plus1 := strings.concatenate({tmp_dir, "/plus1_8193.txt"}, context.allocator)
	p_large := strings.concatenate({tmp_dir, "/large_24000.txt"}, context.allocator)
	p_missing := strings.concatenate({tmp_dir, "/missing.json"}, context.allocator)
	defer {
		delete(p_empty, context.allocator)
		delete(p_small, context.allocator)
		delete(p_exact, context.allocator)
		delete(p_plus1, context.allocator)
		delete(p_large, context.allocator)
		delete(p_missing, context.allocator)
	}

	b_small := _make_reader_pattern(500)
	b_exact := _make_reader_pattern(8192)
	b_plus1 := _make_reader_pattern(8193)
	b_large := _make_reader_pattern(24000)
	defer {
		delete(b_small, context.allocator)
		delete(b_exact, context.allocator)
		delete(b_plus1, context.allocator)
		delete(b_large, context.allocator)
	}

	testing.expect_value(t, os.write_entire_file(p_empty, []u8{}), nil)
	defer _ = os.remove(p_empty)
	testing.expect_value(t, os.write_entire_file(p_small, b_small), nil)
	defer _ = os.remove(p_small)
	testing.expect_value(t, os.write_entire_file(p_exact, b_exact), nil)
	defer _ = os.remove(p_exact)
	testing.expect_value(t, os.write_entire_file(p_plus1, b_plus1), nil)
	defer _ = os.remove(p_plus1)
	testing.expect_value(t, os.write_entire_file(p_large, b_large), nil)
	defer _ = os.remove(p_large)

	// 1. Arena-backed reads (and zero implicit context/temp allocator usage on Linux).
	{
		when ODIN_OS == .Linux {
			saved_alloc := context.allocator
			saved_temp := context.temp_allocator
			context.allocator = runtime.panic_allocator()
			context.temp_allocator = runtime.panic_allocator()
			defer {
				context.allocator = saved_alloc
				context.temp_allocator = saved_temp
			}
		}

		arena_alloc := arena.allocator(&a)

		s_empty, ok_empty := default_os_file_reader(p_empty, arena_alloc, nil)
		testing.expect(t, ok_empty)
		testing.expect_value(t, len(s_empty), 0)

		s_small, ok_small := default_os_file_reader(p_small, arena_alloc, nil)
		testing.expect(t, ok_small)
		testing.expect_value(t, s_small, string(b_small))

		s_exact, ok_exact := default_os_file_reader(p_exact, arena_alloc, nil)
		testing.expect(t, ok_exact)
		testing.expect_value(t, len(s_exact), 8192)
		testing.expect_value(t, s_exact, string(b_exact))

		s_plus1, ok_plus1 := default_os_file_reader(p_plus1, arena_alloc, nil)
		testing.expect(t, ok_plus1)
		testing.expect_value(t, len(s_plus1), 8193)
		testing.expect_value(t, s_plus1, string(b_plus1))

		s_large, ok_large := default_os_file_reader(p_large, arena_alloc, nil)
		testing.expect(t, ok_large)
		testing.expect_value(t, len(s_large), 24000)
		testing.expect_value(t, s_large, string(b_large))

		// Directory, missing file, empty path, and embedded NUL must return false.
		_, ok_dir := default_os_file_reader(tmp_dir, arena_alloc, nil)
		testing.expect(t, !ok_dir)
		_, ok_miss := default_os_file_reader(p_missing, arena_alloc, nil)
		testing.expect(t, !ok_miss)
		_, ok_blank := default_os_file_reader("", arena_alloc, nil)
		testing.expect(t, !ok_blank)
		_, ok_nul := default_os_file_reader("bad\x00path", arena_alloc, nil)
		testing.expect(t, !ok_nul)
	}

	// 2. Heap-backed reads (must free cleanly with zero leaks under Tracking_Allocator).
	{
		s_small, ok_small := default_os_file_reader(p_small, context.allocator, nil)
		testing.expect(t, ok_small)
		testing.expect_value(t, s_small, string(b_small))
		delete(s_small, context.allocator)

		s_exact, ok_exact := default_os_file_reader(p_exact, context.allocator, nil)
		testing.expect(t, ok_exact)
		testing.expect_value(t, s_exact, string(b_exact))
		delete(s_exact, context.allocator)

		s_large, ok_large := default_os_file_reader(p_large, context.allocator, nil)
		testing.expect(t, ok_large)
		testing.expect_value(t, s_large, string(b_large))
		delete(s_large, context.allocator)

		_, ok_dir := default_os_file_reader(tmp_dir, context.allocator, nil)
		testing.expect(t, !ok_dir)
	}
}

@(test)
test_solution_tsconfig_references_discovery_cycles_and_dirs :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Standard create-vite solution-style tsconfig (`"files": []` + `"references"`).
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/vite/tsconfig.json",
					body = `{
						"files": [],
						"references": [
							{ "path": "./tsconfig.app.json" },
							{ "path": "./tsconfig.node.json" }
						]
					}`,
				},
				{
					path = "/vite/tsconfig.app.json",
					body = `{ "include": ["src/**/*"] }`,
				},
				{
					path = "/vite/tsconfig.node.json",
					body = `{ "include": ["vite.config.ts"] }`,
				},
			},
		}
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		configs, has_err := collect_project_tsconfigs(&a, "/vite/tsconfig.json", &bag, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		}, context.allocator)
		testing.expect(t, !has_err)
		testing.expect_value(t, len(bag.items), 0)
		testing.expect_value(t, len(configs), 2)
		testing.expect_value(t, configs[0], "/vite/tsconfig.app.json")
		testing.expect_value(t, configs[1], "/vite/tsconfig.node.json")
	}

	// 2. Directory reference + root with own files + diamond/cycle guard!
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/mono/tsconfig.json",
					body = `{
						"include": ["src/**/*"],
						"references": [
							{ "path": "./packages/a" },
							{ "path": "./packages/b" }
						]
					}`,
				},
				{
					path = "/mono/packages/a/tsconfig.json",
					body = `{
						"include": ["src/**/*"],
						"references": [
							{ "path": "../shared" },
							{ "path": "../.." }
						]
					}`,
				},
				{
					path = "/mono/packages/b/tsconfig.json",
					body = `{
						"include": ["src/**/*"],
						"references": [
							{ "path": "../shared" }
						]
					}`,
				},
				{
					path = "/mono/packages/shared/tsconfig.json",
					body = `{
						"include": ["index.ts"],
						"references": [
							{ "path": "../a" }
						]
					}`,
				},
			},
		}
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		configs, has_err := collect_project_tsconfigs(&a, "/mono/tsconfig.json", &bag, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		}, context.allocator)
		testing.expect(t, !has_err)
		testing.expect_value(t, len(bag.items), 0)
		testing.expect_value(t, len(configs), 4)
		testing.expect_value(t, configs[0], "/mono/tsconfig.json")
		testing.expect_value(t, configs[1], "/mono/packages/a/tsconfig.json")
		testing.expect_value(t, configs[2], "/mono/packages/shared/tsconfig.json")
		testing.expect_value(t, configs[3], "/mono/packages/b/tsconfig.json")
	}

	// 3. Missing reference target reports `tsconfig.reference_not_found`.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/bad/tsconfig.json",
					body = `{
						"files": [],
						"references": [{ "path": "./tsconfig.missing.json" }]
					}`,
				},
			},
		}
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		configs, has_err := collect_project_tsconfigs(&a, "/bad/tsconfig.json", &bag, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		}, context.allocator)
		testing.expect(t, has_err)
		testing.expect_value(t, len(configs), 0)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.reference_not_found"))
	}
}

@(test)
test_config_dir_inherited_extends_matching_and_pkg_extends :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. SvelteKit pattern: root extends `.svelte-kit/tsconfig.json` with parent-relative include/exclude.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/app/tsconfig.json",
					body = `{ "extends": "./.svelte-kit/tsconfig.json" }`,
				},
				{
					path = "/app/.svelte-kit/tsconfig.json",
					body = `{
						"compilerOptions": { "strict": true },
						"include": [
							"ambient.d.ts",
							"../src/**/*.ts",
							"../src/**/*.svelte"
						],
						"exclude": [
							"../node_modules/**",
							"../src/service-worker.ts"
						]
					}`,
				},
			},
		}
		res := load_tsconfig(&a, "/app/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		extra := [1]string{".svelte"}
		testing.expect(t, tsconfig_matches_file_with_extensions(&res.config, "src/App.svelte", extra[:]))
		testing.expect(t, tsconfig_matches_file_with_extensions(&res.config, "src/routes/+page.ts", extra[:]))
		testing.expect(t, tsconfig_matches_file_with_extensions(&res.config, ".svelte-kit/ambient.d.ts", extra[:]))
		testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "node_modules/pkg/index.ts", extra[:]))
		testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "src/service-worker.ts", extra[:]))
		testing.expect(t, !tsconfig_matches_file_with_extensions(&res.config, "other/foo.ts", extra[:]))
		// Directory pruning under explicit inherited excludes:
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "node_modules"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "src"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, ".svelte-kit"))
	}

	// 2. Monorepo `${configDir}` + parent-relative `..` include/exclude/files.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/repo/tsconfig.base.json",
					body = `{
						"files": ["${configDir}/env.d.ts"],
						"include": ["${configDir}/src/**/*", "shared/**/*.ts"],
						"exclude": ["${configDir}/dist", "${configDir}/**/*.spec.ts", "node_modules/**"]
					}`,
				},
				{
					path = "/repo/packages/web/tsconfig.json",
					body = `{ "extends": "../../tsconfig.base.json" }`,
				},
			},
		}
		res := load_tsconfig(&a, "/repo/packages/web/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		testing.expect(t, tsconfig_matches_file(&res.config, "env.d.ts"))
		testing.expect(t, tsconfig_matches_file(&res.config, "src/index.ts"))
		testing.expect(t, tsconfig_matches_file(&res.config, "../../shared/util.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "src/index.spec.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "dist/bundle.ts"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "dist"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "src"))
	}

	// 3. `probe_extends_target` resolving `package.json` `"exports"` (exact, conditional, wildcard) and `"main"`.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/pkg-proj/node_modules/@acme/tsconfig/package.json",
					body = `{
						"name": "@acme/tsconfig",
						"exports": {
							".": { "default": "./configs/base.json" },
							"./strict": "./configs/strict.json",
							"./presets/*": "./configs/preset-*.json"
						}
					}`,
				},
				{
					path = "/pkg-proj/node_modules/@acme/tsconfig/configs/base.json",
					body = `{ "compilerOptions": { "noImplicitOverride": true } }`,
				},
				{
					path = "/pkg-proj/node_modules/@acme/tsconfig/configs/strict.json",
					body = `{ "compilerOptions": { "noUncheckedIndexedAccess": true } }`,
				},
				{
					path = "/pkg-proj/node_modules/@acme/tsconfig/configs/preset-web.json",
					body = `{ "compilerOptions": { "exactOptionalPropertyTypes": true } }`,
				},
				{
					path = "/pkg-proj/node_modules/legacy-cfg/package.json",
					body = `{
						"name": "legacy-cfg",
						"main": "./lib/tsconfig.main.json"
					}`,
				},
				{
					path = "/pkg-proj/node_modules/legacy-cfg/lib/tsconfig.main.json",
					body = `{ "compilerOptions": { "allowJs": true } }`,
				},
				{
					path = "/pkg-proj/tsconfig.json",
					body = `{
						"extends": [
							"@acme/tsconfig",
							"@acme/tsconfig/strict",
							"@acme/tsconfig/presets/web",
							"legacy-cfg"
						]
					}`,
				},
			},
		}
		res := load_tsconfig(&a, "/pkg-proj/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.no_implicit_override)
		testing.expect(t, res.config.options.no_unchecked_indexed_access)
		testing.expect(t, res.config.options.exact_optional_property_types)
		testing.expect(t, res.config.options.allow_js)
	}

	// 4. Granular `tsconfig_is_dir_excluded` edge cases: `"dist/sub/**"`, `"**/gen/*.ts"`, `"**/gen/*"`.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/edge/tsconfig.json",
					body = `{
						"exclude": ["dist/sub/**", "**/gen/*.ts", "**/gen/*"]
					}`,
				},
			},
		}
		res := load_tsconfig(&a, "/edge/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "dist"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "dist/sub"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "gen"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "src/gen"))
	}

	// 5. `"exports"` takes precedence over root `tsconfig.json`, and blocks `"main"` / root fallback when unmatched.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/prec/node_modules/@acme/both/package.json",
					body = `{
						"name": "@acme/both",
						"exports": { ".": "./configs/from-exports.json" }
					}`,
				},
				{
					path = "/prec/node_modules/@acme/both/tsconfig.json",
					body = `{ "compilerOptions": { "allowJs": true } }`,
				},
				{
					path = "/prec/node_modules/@acme/both/configs/from-exports.json",
					body = `{ "compilerOptions": { "noImplicitOverride": true } }`,
				},
				{
					path = "/prec/tsconfig.json",
					body = `{ "extends": "@acme/both" }`,
				},
			},
		}
		res := load_tsconfig(&a, "/prec/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.no_implicit_override)
		testing.expect(t, !res.config.options.allow_js)
	}
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/blocked/node_modules/strict-pkg/package.json",
					body = `{
						"name": "strict-pkg",
						"exports": { "./only-sub": "./sub.json" },
						"main": "./main.json"
					}`,
				},
				{
					path = "/blocked/node_modules/strict-pkg/main.json",
					body = `{ "compilerOptions": { "allowJs": true } }`,
				},
				{
					path = "/blocked/node_modules/strict-pkg/tsconfig.json",
					body = `{ "compilerOptions": { "allowJs": true } }`,
				},
				{
					path = "/blocked/tsconfig.json",
					body = `{ "extends": "strict-pkg" }`,
				},
			},
		}
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := load_tsconfig(&a, "/blocked/tsconfig.json", &bag, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, res.has_errors)
		testing.expect(t, !res.config.options.allow_js)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.extends_not_found"))
	}

	// 6. Cyclic `extends` through `package.json` `"exports"` terminates with `tsconfig.extends_cycle`.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/cyc/node_modules/pkg-a/package.json",
					body = `{ "name": "pkg-a", "exports": { ".": "./a.json" } }`,
				},
				{
					path = "/cyc/node_modules/pkg-a/a.json",
					body = `{ "extends": "pkg-b" }`,
				},
				{
					path = "/cyc/node_modules/pkg-b/package.json",
					body = `{ "name": "pkg-b", "exports": { ".": "./b.json" } }`,
				},
				{
					path = "/cyc/node_modules/pkg-b/b.json",
					body = `{ "extends": "pkg-a" }`,
				},
				{
					path = "/cyc/tsconfig.json",
					body = `{ "extends": "pkg-a" }`,
				},
			},
		}
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := load_tsconfig(&a, "/cyc/tsconfig.json", &bag, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.extends_cycle"))
	}
}

@(test)
test_check_js_option_parsing_and_inheritance :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Default: checkJs is false and not present.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, !res.config.options.check_js)
		testing.expect(t, .Check_Js not_in res.config.options.present)
		testing.expect(t, !res.config.options.allow_js)
	}

	// 2. checkJs: true sets Check_Js and implies allowJs: true when allowJs is omitted.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": { "checkJs": true }
		}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.check_js)
		testing.expect(t, .Check_Js in res.config.options.present)
		testing.expect(t, res.config.options.allow_js)
	}

	// 3. Explicit allowJs: true, checkJs: false keeps allowJs on and checkJs off.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": { "allowJs": true, "checkJs": false }
		}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.allow_js)
		testing.expect(t, !res.config.options.check_js)
		testing.expect(t, .Check_Js in res.config.options.present)
	}

	// 4. Child extends parent: child overrides checkJs: true -> false.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/inh/base.json",
					body = `{ "compilerOptions": { "checkJs": true } }`,
				},
				{
					path = "/inh/tsconfig.json",
					body = `{ "extends": "./base.json", "compilerOptions": { "checkJs": false } }`,
				},
			},
		}
		res := load_tsconfig(&a, "/inh/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		testing.expect(t, !res.config.options.check_js)
		testing.expect(t, .Check_Js in res.config.options.present)
	}

	// 5. Invalid checkJs type emits tsconfig.invalid_option_type.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": { "checkJs": "yes" }
		}`, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_option_type"))
	}
}

@(test)
test_unused_and_unreachable_strict_flags :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Defaults: noUnusedLocals=false, noUnusedParameters=false, allowUnreachableCode=true.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, !res.config.options.no_unused_locals)
		testing.expect(t, !res.config.options.no_unused_parameters)
		testing.expect(t, res.config.options.allow_unreachable_code)
		testing.expect(t, .No_Unused_Locals not_in res.config.options.present)
		testing.expect(t, .No_Unused_Parameters not_in res.config.options.present)
		testing.expect(t, .Allow_Unreachable_Code not_in res.config.options.present)
	}

	// 2. Explicit overrides.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": {
				"noUnusedLocals": true,
				"noUnusedParameters": true,
				"allowUnreachableCode": false
			}
		}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.no_unused_locals)
		testing.expect(t, res.config.options.no_unused_parameters)
		testing.expect(t, !res.config.options.allow_unreachable_code)
		testing.expect(t, .No_Unused_Locals in res.config.options.present)
		testing.expect(t, .No_Unused_Parameters in res.config.options.present)
		testing.expect(t, .Allow_Unreachable_Code in res.config.options.present)
	}

	// 3. Inheritance across `extends`.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/inh/base.json",
					body = `{ "compilerOptions": { "noUnusedLocals": true, "noUnusedParameters": true, "allowUnreachableCode": false } }`,
				},
				{
					path = "/inh/tsconfig.json",
					body = `{ "extends": "./base.json", "compilerOptions": { "noUnusedParameters": false, "allowUnreachableCode": true } }`,
				},
			},
		}
		res := load_tsconfig(&a, "/inh/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.no_unused_locals)
		testing.expect(t, !res.config.options.no_unused_parameters)
		testing.expect(t, res.config.options.allow_unreachable_code)
	}

	// 4. Invalid option types emit tsconfig.invalid_option_type.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": {
				"noUnusedLocals": "true",
				"noUnusedParameters": 1,
				"allowUnreachableCode": "false"
			}
		}`, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_option_type"))
	}
}

@(test)
test_module_kind_es2015_es6_and_none :: proc(t: ^testing.T) {
	// Direct case-insensitive parsing of ES2015, ES6 alias, and None.
	{
		m1, ok1 := parse_module_kind("es2015")
		testing.expect(t, ok1)
		testing.expect_value(t, m1, Module_Kind.ES2015)

		m2, ok2 := parse_module_kind("ES6")
		testing.expect(t, ok2)
		testing.expect_value(t, m2, Module_Kind.ES2015)

		m3, ok3 := parse_module_kind("None")
		testing.expect(t, ok3)
		testing.expect_value(t, m3, Module_Kind.None)
	}

	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// Full tsconfig parsing + derived moduleResolution defaults.
	for mod_str in ([2]string{"ES2015", "es6"}) {
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		src := `{ "compilerOptions": { "module": "ES2015" } }` if mod_str == "ES2015" else `{ "compilerOptions": { "module": "es6" } }`
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", src, &bag)
		testing.expect(t, !res.has_errors)
		testing.expect_value(t, len(bag.items), 0)
		testing.expect_value(t, res.config.options.module, Module_Kind.ES2015)
		testing.expect_value(t, res.config.options.module_resolution, Module_Resolution.Bundler)
	}

	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{ "compilerOptions": { "module": "none" } }`, &bag)
		testing.expect(t, !res.has_errors)
		testing.expect_value(t, len(bag.items), 0)
		testing.expect_value(t, res.config.options.module, Module_Kind.None)
		testing.expect_value(t, res.config.options.module_resolution, Module_Resolution.Node10)
	}
}

@(test)
test_allow_arbitrary_extensions_parsing_and_inheritance :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Default is false and not present.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, !res.config.options.allow_arbitrary_extensions)
		testing.expect(t, .Allow_Arbitrary_Extensions not_in res.config.options.present)
	}

	// 2. Explicit true sets option and presence flag.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": { "allowArbitraryExtensions": true }
		}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.allow_arbitrary_extensions)
		testing.expect(t, .Allow_Arbitrary_Extensions in res.config.options.present)
	}

	// 3. Child extends parent: true -> false override.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/arb/base.json",
					body = `{ "compilerOptions": { "allowArbitraryExtensions": true } }`,
				},
				{
					path = "/arb/tsconfig.json",
					body = `{ "extends": "./base.json", "compilerOptions": { "allowArbitraryExtensions": false } }`,
				},
			},
		}
		res := load_tsconfig(&a, "/arb/tsconfig.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !res.has_errors)
		testing.expect(t, !res.config.options.allow_arbitrary_extensions)
		testing.expect(t, .Allow_Arbitrary_Extensions in res.config.options.present)
	}

	// 4. Non-boolean value emits tsconfig.invalid_option_type.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": { "allowArbitraryExtensions": "yes" }
		}`, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, diag.DIAG_T_TSCONFIG_ERROR, "tsconfig.invalid_option_type"))
	}
}

@(test)
test_always_strict_ts6_default_and_explicit_override :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Default empty tsconfig: alwaysStrict defaults to true.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.always_strict)
		testing.expect(t, .Always_Strict not_in res.config.options.present)
	}

	// 2. strict=false without explicit alwaysStrict: TS 6/7 default keeps alwaysStrict=true.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": { "strict": false }
		}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, !res.config.options.strict)
		testing.expect(t, res.config.options.always_strict)
		testing.expect(t, .Always_Strict not_in res.config.options.present)
	}

	// 3. Explicit alwaysStrict=false disables alwaysStrict regardless of strict=false or strict=true.
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": { "strict": false, "alwaysStrict": false }
		}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, !res.config.options.always_strict)
		testing.expect(t, .Always_Strict in res.config.options.present)
	}
	{
		res := parse_tsconfig_source(&a, "/p/tsconfig.json", `{
			"compilerOptions": { "strict": true, "alwaysStrict": false }
		}`)
		testing.expect(t, !res.has_errors)
		testing.expect(t, res.config.options.strict)
		testing.expect(t, !res.config.options.always_strict)
		testing.expect(t, .Always_Strict in res.config.options.present)
	}

	// 4. Extends chain inheritance and child override for alwaysStrict.
	{
		vfs := Vfs{
			entries = []Vfs_Entry{
				{
					path = "/as/base_off.json",
					body = `{ "compilerOptions": { "strict": false, "alwaysStrict": false } }`,
				},
				{
					path = "/as/child_inherit.json",
					body = `{ "extends": "./base_off.json" }`,
				},
				{
					path = "/as/child_on.json",
					body = `{ "extends": "./base_off.json", "compilerOptions": { "alwaysStrict": true } }`,
				},
			},
		}
		r_inh := load_tsconfig(&a, "/as/child_inherit.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !r_inh.has_errors)
		testing.expect(t, !r_inh.config.options.always_strict)

		r_on := load_tsconfig(&a, "/as/child_on.json", nil, Load_Options{
			reader    = vfs_reader,
			user_data = &vfs,
		})
		testing.expect(t, !r_on.has_errors)
		testing.expect(t, r_on.config.options.always_strict)
	}
}

// Regression test for Astro-style `"include": [".astro/types.d.ts", "**/*"], "exclude": ["dist"]`:
// wildcard `include` patterns MUST ALWAYS exclude `node_modules`, `bower_components`,
// `jspm_packages`, and `.git` even when `exclude` is explicitly set without `"node_modules"`,
// unless explicitly named as a literal segment in `include` (matching TypeScript `vfsmatch`).
@(test)
test_wildcard_include_always_excludes_package_and_git_dirs_even_with_explicit_exclude :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	// 1. Astro-style config: explicit `"exclude": ["dist"]` + `"include": [".astro/types.d.ts", "**/*"]`.
	{
		res := parse_tsconfig_source(&a, "/astro/tsconfig.json", `{
			"include": [".astro/types.d.ts", "**/*"],
			"exclude": ["dist"]
		}`)
		testing.expect(t, !res.has_errors)

		extra := [1]string{".astro"}
		testing.expect(t, tsconfig_matches_file(&res.config, ".astro/types.d.ts"))
		testing.expect(t, tsconfig_matches_file(&res.config, "src/index.ts"))
		testing.expect(t, tsconfig_matches_file_with_extensions(&res.config, "src/pages/index.astro", extra[:]))
		testing.expect(t, !tsconfig_matches_file(&res.config, "dist/entry.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "node_modules/pkg/index.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "node_modules/pkg/index.d.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "NODE_MODULES/pkg/index.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "packages/a/node_modules/x.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "bower_components/lib/a.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "jspm_packages/lib/a.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, ".git/hooks/check.ts"))

		// Directory pruning MUST skip package/VCS dirs and dist, while keeping .astro and src.
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "node_modules"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "NODE_MODULES"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "packages/a/node_modules"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "bower_components"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "jspm_packages"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, ".git"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "dist"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, ".astro"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "src"))
	}

	// 2. Explicit literal `include: ["node_modules/foo/**"]` with `"exclude": ["dist"]`:
	//    allows `node_modules/foo/**`, still prunes sibling `node_modules/bar` and nested `node_modules`.
	{
		res := parse_tsconfig_source(&a, "/explicit-nm/tsconfig.json", `{
			"include": ["node_modules/foo/**"],
			"exclude": ["dist"]
		}`)
		testing.expect(t, !res.has_errors)

		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "node_modules"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "node_modules/foo"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "node_modules/bar"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "node_modules/foo/node_modules"))
		testing.expect(t, tsconfig_matches_file(&res.config, "node_modules/foo/index.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "node_modules/bar/index.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "node_modules/foo/node_modules/dep/index.ts"))
	}

	// 3. Omitted `include` (implicit `**/*`) with explicit `"exclude": ["dist"]`:
	//    MUST still exclude `node_modules`, `bower_components`, `jspm_packages`, `.git`.
	{
		res := parse_tsconfig_source(&a, "/implicit-inc/tsconfig.json", `{
			"exclude": ["dist"]
		}`)
		testing.expect(t, !res.has_errors)

		testing.expect(t, tsconfig_matches_file(&res.config, "src/app.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "dist/app.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "node_modules/pkg/index.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "bower_components/pkg/index.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, "jspm_packages/pkg/index.ts"))
		testing.expect(t, !tsconfig_matches_file(&res.config, ".git/a.ts"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "node_modules"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "bower_components"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "jspm_packages"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, ".git"))
		testing.expect(t, tsconfig_is_dir_excluded(&res.config, "dist"))
		testing.expect(t, !tsconfig_is_dir_excluded(&res.config, "src"))
	}
}
