#!/usr/bin/env python3
"""Deterministic differential fuzzer comparing `mimir check` against `tsgo --noEmit`.

Generates diverse, realistic TypeScript programs across 14 structured type-system
templates (generics, conditional types + `infer`, mapped types, overloads,
control-flow narrowing, destructuring + `noUncheckedIndexedAccess`, classes &
accessors, `as const` tuples + `satisfies`, weak types & intersections +
`exactOptionalPropertyTypes`, async/Promise/Awaited, template literal types,
enums/symbols/merging, iterables/generators, and recursive structural types).

Zero external dependencies (Python 3 stdlib only). Every child process runs in
its own process group inside `/dev/shm` with a strict per-invocation timeout so
a buggy checker can never hang or exhaust host memory.
"""

from __future__ import annotations

import argparse
import collections
import concurrent.futures
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

REPO_ROOT = Path(__file__).resolve().parents[2]


def _resolve_ref_root() -> Path:
    """Find the repository root containing `references/` (worktree-aware)."""
    if (REPO_ROOT / "references").is_dir():
        return REPO_ROOT
    try:
        r = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "rev-parse", "--git-common-dir"],
            capture_output=True,
            text=True,
            timeout=2.0,
        )
        if r.returncode == 0 and r.stdout.strip():
            common = Path(r.stdout.strip())
            if not common.is_absolute():
                common = (REPO_ROOT / common).resolve()
            main_root = common.parent
            if (main_root / "references").is_dir():
                return main_root
    except Exception:
        pass
    return REPO_ROOT


REF_ROOT = _resolve_ref_root()
DEFAULT_LIB_DIR = REF_ROOT / "references" / "typescript-go" / "internal" / "bundled" / "libs"
DEFAULT_MIMIR_BIN = (
    REPO_ROOT / "bin" / "mimir"
    if (REPO_ROOT / "bin" / "mimir").is_file()
    else REF_ROOT / "bin" / "mimir"
)
DEFAULT_TSGO_BIN = Path.home() / ".cache" / "mimir-bench" / "bin" / "tsgo"

TS_CODE_RE = re.compile(r"\bTS(\d{4,5})\b")
MIMIR_DIAG_RE = re.compile(r"\b[EW]\[([A-Z]\d{4,5})\]\s+([a-zA-Z0-9_./-]+)")

PRIMITIVES = ("string", "number", "boolean", "bigint", "symbol")
SCALAR_VALUES: dict[str, tuple[str, ...]] = {
    "string": ('"alpha"', '"beta"', '""'),
    "number": ("42", "0", "3.14"),
    "boolean": ("true", "false"),
    "bigint": ("1n", "0n"),
    "symbol": ('Symbol("k")',),
}
LITERAL_POOLS: dict[str, tuple[str, ...]] = {
    "string": ('"red"', '"green"', '"blue"', '"idle"'),
    "number": ("1", "2", "3", "200"),
    "boolean": ("true", "false"),
}


@dataclass(frozen=True)
class FuzzCase:
    case_id: int
    template: str
    variant: str
    opts_tag: str
    compiler_options: dict[str, Any]
    code: str


@dataclass
class FuzzResult:
    case: FuzzCase
    status: str  # PASS, FP, FN, CRASH, TIMEOUT
    tsgo_err: bool
    mimir_err: bool
    mimir_rc: int
    tsgo_codes: list[str] = field(default_factory=list)
    mimir_codes: list[str] = field(default_factory=list)
    tsgo_snippet: str = ""
    mimir_snippet: str = ""
    elapsed_ms: float = 0.0


def _pick_distinct(rng: random.Random, items: tuple[str, ...], count: int) -> list[str]:
    return rng.sample(list(items), count)


def _val_for(rng: random.Random, typ: str) -> str:
    return rng.choice(SCALAR_VALUES[typ])


def _wrong_type(rng: random.Random, typ: str) -> str:
    others = [t for t in ("string", "number", "boolean") if t != typ]
    return rng.choice(others)


# ---------------------------------------------------------------------------
# 14 Rich TypeScript Grammar & Type-System Templates
# ---------------------------------------------------------------------------


def gen_generics_inference(rng: random.Random) -> tuple[str, str]:
    t1, t2, t3 = _pick_distinct(rng, ("string", "number", "boolean"), 3)
    v1, v2, v3 = _val_for(rng, t1), _val_for(rng, t2), _val_for(rng, t3)
    mode = rng.choice([
        "callback_infer",
        "constraint_default",
        "contravariant_fail",
        "object_contextual",
        "higher_order",
        "no_infer_guard",
        "instantiation_expr",
    ])

    if mode == "callback_infer":
        bad = rng.random() < 0.45
        ret_check = t2 if bad else t1
        code = (
            f"declare function mapBox<T, U>(items: readonly T[], fn: (x: T, idx: number) => U): U[];\n"
            f"const res = mapBox([{v1}], (v, i) => ({{ val: v, n: i }}));\n"
            f"const check: {ret_check} = res[0]!.val;\n"
            f"export {{ check }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "constraint_default":
        bad = rng.random() < 0.45
        arg_val = f"{{ id: {v2}, extra: {v3} }}" if bad else f"{{ id: {v1}, extra: {v3} }}"
        code = (
            f"interface HasId<K = {t1}> {{ readonly id: K; }}\n"
            f"function wrap<T extends HasId<{t1}>, Tag extends string = 'ok'>(item: T, tag?: Tag): {{ item: T; tag: Tag | undefined }} {{\n"
            f"  return {{ item, tag }};\n"
            f"}}\n"
            f"const out = wrap({arg_val});\n"
            f"const idVal: {t1} = out.item.id;\n"
            f"export {{ idVal }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "contravariant_fail":
        bad = rng.random() < 0.5
        fn_arg = f"(x: {t1}) => void" if bad else f"(x: {t1} | {t2}) => void"
        code = (
            f"type Handler<T> = (value: T) => void;\n"
            f"function register<T>(h: Handler<T>, sample: T): Handler<T> {{\n"
            f"  h(sample);\n"
            f"  return h;\n"
            f"}}\n"
            f"const h: {fn_arg} = (_x) => {{}};\n"
            f"const reg: Handler<{t1} | {t2}> = register<{t1} | {t2}>(h, {v1});\n"
            f"export {{ reg }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "object_contextual":
        bad = rng.random() < 0.45
        ret_lit = v2 if bad else v1
        code = (
            f"interface Spec<T> {{\n"
            f"  seed: T;\n"
            f"  combine(a: T, b: T): T;\n"
            f"}}\n"
            f"function runSpec<T>(s: Spec<T>): T {{ return s.combine(s.seed, s.seed); }}\n"
            f"const out = runSpec({{ seed: {v1}, combine(a, _b) {{ return {ret_lit}; }} }});\n"
            f"const checked: {t1} = out;\n"
            f"export {{ checked }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "no_infer_guard":
        bad = rng.random() < 0.5
        init_lit = '"gamma"' if bad else '"alpha"'
        code = (
            f"function createFsm<S extends string>(states: readonly S[], initial: NoInfer<S>): S {{\n"
            f"  return states.includes(initial) ? initial : states[0]!;\n"
            f"}}\n"
            f"const s = createFsm(['alpha', 'beta'], {init_lit});\n"
            f"export {{ s }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "instantiation_expr":
        bad = rng.random() < 0.5
        arg_val = v2 if bad else v1
        code = (
            f"function identity<T>(x: T): T {{ return x; }}\n"
            f"const typedId = identity<{t1}>;\n"
            f"const res: {t1} = typedId({arg_val});\n"
            f"export {{ res }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # higher_order
    bad = rng.random() < 0.45
    check_t = t3 if bad else t2
    code = (
        f"function pipe<A, B, C>(a: A, f: (x: A) => B, g: (y: B) => C): C {{\n"
        f"  return g(f(a));\n"
        f"}}\n"
        f"const r = pipe({v1}, (x) => [x], (arr) => arr.length > 0 ? {v2} : {v2});\n"
        f"const checked: {check_t} = r;\n"
        f"export {{ checked }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_conditional_infer(rng: random.Random) -> tuple[str, str]:
    t1, t2, t3 = _pick_distinct(rng, ("string", "number", "boolean"), 3)
    v1, v2, v3 = _val_for(rng, t1), _val_for(rng, t2), _val_for(rng, t3)
    mode = rng.choice([
        "distributive_vs_tuple",
        "infer_fn_return",
        "infer_nested_tuple",
        "deferred_generic",
        "infer_union_covariant",
        "infer_extends_constraint",
        "union_to_intersection",
    ])

    if mode == "distributive_vs_tuple":
        bad = rng.random() < 0.5
        wrapped = rng.random() < 0.5
        if wrapped:
            cond = f"type Boxed<T> = [T] extends [{t1}] ? {t2} : {t3};"
            expected = t2 if bad else t3
            assign_val = v2 if bad else v3
        else:
            cond = f"type Boxed<T> = T extends {t1} ? {t2} : {t3};"
            expected = t2 if bad else f"{t2} | {t3}"
            assign_val = v3 if bad else v2
        code = (
            f"{cond}\n"
            f"type R = Boxed<{t1} | {t2}>;\n"
            f"const a: R = {assign_val};\n"
            f"const b: {expected} = a;\n"
            f"export {{ b }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "infer_fn_return":
        bad = rng.random() < 0.45
        target_t = t3 if bad else t2
        code = (
            f"type MyReturn<T> = T extends (...args: any[]) => infer R ? R : never;\n"
            f"type MyFirstArg<T> = T extends (first: infer A, ...rest: any[]) => any ? A : never;\n"
            f"type Fn = (a: {t1}, b: {t3}) => {{ ok: {t2} }};\n"
            f"const r: MyReturn<Fn> = {{ ok: {v2} }};\n"
            f"const a: MyFirstArg<Fn> = {v1};\n"
            f"const check: {target_t} = r.ok;\n"
            f"export {{ a, check }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "infer_nested_tuple":
        bad = rng.random() < 0.45
        target_t = t3 if bad else t2
        code = (
            f"type Tail<T extends readonly unknown[]> = T extends readonly [unknown, ...infer Rest] ? Rest : [];\n"
            f"type Head<T extends readonly unknown[]> = T extends readonly [infer H, ...unknown[]] ? H : never;\n"
            f"type T1 = Tail<[{t1}, {t2}, {t3}]>;\n"
            f"const x: Head<T1> = {v2};\n"
            f"const y: {target_t} = x;\n"
            f"export {{ y }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "deferred_generic":
        bad = rng.random() < 0.5
        ret_expr = f"x as any" if not bad else f"{v1}"
        code = (
            f"type Unwrap<T> = T extends {{ value: infer U }} ? U : T;\n"
            f"function unwrap<T>(x: T): Unwrap<T> {{\n"
            f"  return {ret_expr};\n"
            f"}}\n"
            f"const v: {t2} = unwrap({{ value: {v2} }});\n"
            f"export {{ v }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "infer_extends_constraint":
        bad = rng.random() < 0.5
        first_t = t2 if bad else "string"
        code = (
            f"type FirstString<T> = T extends [infer S extends string, ...unknown[]] ? S : never;\n"
            f"type R = FirstString<[{first_t}, {t3}]>;\n"
            f"const check: R = {'\"ok\"' if not bad else '123'};\n"
            f"export {{ check }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "union_to_intersection":
        bad = rng.random() < 0.5
        init = f"{{ a: {v1} }}" if bad else f"{{ a: {v1}, b: {v2} }}"
        code = (
            f"type U2I<U> = (U extends any ? (k: U) => void : never) extends (k: infer I) => void ? I : never;\n"
            f"type Both = U2I<{{ a: {t1} }} | {{ b: {t2} }}>;\n"
            f"const val: Both = {init};\n"
            f"export {{ val }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # infer_union_covariant
    bad = rng.random() < 0.45
    assign_t = t1 if bad else f"{t1} | {t2}"
    code = (
        f"type Elem<T> = T extends readonly (infer E)[] ? E : T;\n"
        f"type U = Elem<readonly ({t1} | {t2})[]>;\n"
        f"declare const u: U;\n"
        f"const check: {assign_t} = u;\n"
        f"export {{ check }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_mapped_modifiers(rng: random.Random) -> tuple[str, str]:
    t1, t2, t3 = _pick_distinct(rng, ("string", "number", "boolean"), 3)
    v1, v2, v3 = _val_for(rng, t1), _val_for(rng, t2), _val_for(rng, t3)
    mode = rng.choice([
        "readonly_mutation",
        "required_optional",
        "key_remap",
        "tuple_map",
        "record_pick_omit",
        "filter_keys_never",
    ])

    if mode == "readonly_mutation":
        bad = rng.random() < 0.5
        mod = "+readonly" if bad else "-readonly"
        code = (
            f"type Mut<T> = {{ {mod} [K in keyof T]: T[K] }};\n"
            f"interface Base {{ readonly a: {t1}; b: {t2}; }}\n"
            f"const obj: Mut<Base> = {{ a: {v1}, b: {v2} }};\n"
            f"obj.a = {v1};\n"
            f"export {{ obj }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "required_optional":
        bad = rng.random() < 0.5
        init = f"{{ a: {v1} }}" if bad else f"{{ a: {v1}, b: {v2} }}"
        code = (
            f"type AllReq<T> = {{ [K in keyof T]-?: T[K] }};\n"
            f"interface Opt {{ a?: {t1}; b?: {t2}; }}\n"
            f"const obj: AllReq<Opt> = {init};\n"
            f"export {{ obj }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "key_remap":
        bad = rng.random() < 0.45
        prop = "getC" if bad else "getA"
        code = (
            f"type Getters<T> = {{ [K in keyof T as `get${{Capitalize<string & K>}}`]: () => T[K] }};\n"
            f"interface Model {{ a: {t1}; b: {t2}; }}\n"
            f"declare const g: Getters<Model>;\n"
            f"const v: {t1} = g.{prop}();\n"
            f"export {{ v }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "tuple_map":
        bad = rng.random() < 0.45
        second_t = t3 if bad else t2
        code = (
            f"type WrapAll<T extends readonly unknown[]> = {{ [K in keyof T]: {{ box: T[K] }} }};\n"
            f"type W = WrapAll<[{t1}, {t2}]>;\n"
            f"const w: W = [{{ box: {v1} }}, {{ box: {v2} }}];\n"
            f"const second: {second_t} = w[1].box;\n"
            f"export {{ second }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "filter_keys_never":
        bad = rng.random() < 0.5
        prop = "b" if bad else "a"
        code = (
            f"type PickByType<T, V> = {{ [K in keyof T as T[K] extends V ? K : never]: T[K] }};\n"
            f"interface Mixed {{ a: {t1}; b: {t2}; c: {t1}; }}\n"
            f"const picked: PickByType<Mixed, {t1}> = {{ a: {v1}, c: {v1} }};\n"
            f"const out = picked.{prop};\n"
            f"export {{ out }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # record_pick_omit
    bad = rng.random() < 0.45
    access = "c" if bad else "a"
    code = (
        f"interface Full {{ a: {t1}; b: {t2}; c: {t3}; }}\n"
        f"type Slim = Omit<Full, 'c'>;\n"
        f"const s: Slim = {{ a: {v1}, b: {v2} }};\n"
        f"const x = s.{access};\n"
        f"export {{ x }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_overloads_signatures(rng: random.Random) -> tuple[str, str]:
    t1, t2, t3 = _pick_distinct(rng, ("string", "number", "boolean"), 3)
    v1, v2, v3 = _val_for(rng, t1), _val_for(rng, t2), _val_for(rng, t3)
    mode = rng.choice([
        "literal_dispatch",
        "union_arg_mismatch",
        "generic_overload",
        "impl_incompatible",
        "this_param_check",
    ])

    if mode == "literal_dispatch":
        bad = rng.random() < 0.45
        check_t = t2 if bad else t1
        code = (
            f"function parse(kind: 'a'): {t1};\n"
            f"function parse(kind: 'b'): {t2};\n"
            f"function parse(kind: 'a' | 'b'): {t1} | {t2} {{\n"
            f"  return kind === 'a' ? {v1} : {v2};\n"
            f"}}\n"
            f"const x: {check_t} = parse('a');\n"
            f"export {{ x }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "union_arg_mismatch":
        bad = rng.random() < 0.6
        arg = f"u" if bad else f"{v1}"
        code = (
            f"function fmt(x: {t1}): {t1};\n"
            f"function fmt(x: {t2}): {t2};\n"
            f"function fmt(x: {t1} | {t2}): {t1} | {t2} {{ return x; }}\n"
            f"declare const u: {t1} | {t2};\n"
            f"const res = fmt({arg});\n"
            f"export {{ res }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "generic_overload":
        bad = rng.random() < 0.45
        expected = t3 if bad else t1
        code = (
            f"function first<T>(xs: readonly T[]): T | undefined;\n"
            f"function first<T>(xs: readonly T[], fallback: T): T;\n"
            f"function first<T>(xs: readonly T[], fallback?: T): T | undefined {{\n"
            f"  return xs.length > 0 ? xs[0] : fallback;\n"
            f"}}\n"
            f"const v: {expected} = first([{v1}], {v1});\n"
            f"export {{ v }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "this_param_check":
        bad = rng.random() < 0.5
        target_obj = f"{{ x: {v2} }}" if bad else f"{{ x: {v1} }}"
        code = (
            f"function readThis(this: {{ x: {t1} }}): {t1} {{ return this.x; }}\n"
            f"const holder = {target_obj};\n"
            f"const v: {t1} = readThis.call(holder);\n"
            f"export {{ v }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # impl_incompatible
    bad = rng.random() < 0.5
    impl_ret = t3 if bad else f"{t1} | {t2}"
    code = (
        f"function convert(x: {t1}): {t1};\n"
        f"function convert(x: {t2}): {t2};\n"
        f"function convert(_x: {t1} | {t2}): {impl_ret} {{\n"
        f"  return {v3 if bad else v1};\n"
        f"}}\n"
        f"export {{ convert }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_narrowing_cfa(rng: random.Random) -> tuple[str, str]:
    t1, t2, t3 = _pick_distinct(rng, ("string", "number", "boolean"), 3)
    v1, v2, v3 = _val_for(rng, t1), _val_for(rng, t2), _val_for(rng, t3)
    mode = rng.choice([
        "discriminated_switch",
        "in_operator",
        "type_predicate",
        "asserts_fn",
        "closure_reassignment",
        "destructured_discriminated",
        "aliased_condition",
        "const_key_indexed_narrow",
    ])

    if mode == "discriminated_switch":
        bad = rng.random() < 0.45
        miss_case = "" if bad else f"    case 'c': return {v1};\n"
        code = (
            f"type Action =\n"
            f"  | {{ kind: 'a'; val: {t1} }}\n"
            f"  | {{ kind: 'b'; count: {t2} }}\n"
            f"  | {{ kind: 'c'; flag: {t3} }};\n"
            f"function handle(act: Action): {t1} {{\n"
            f"  switch (act.kind) {{\n"
            f"    case 'a': return act.val;\n"
            f"    case 'b': return {v1};\n"
            f"{miss_case}"
            f"  }}\n"
            f"  const _ex: never = act;\n"
            f"  return _ex;\n"
            f"}}\n"
            f"export {{ handle }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "in_operator":
        bad = rng.random() < 0.45
        branch_use = f"x.beta" if bad else f"x.alpha"
        code = (
            f"interface A {{ alpha: {t1}; }}\n"
            f"interface B {{ beta: {t2}; }}\n"
            f"function read(x: A | B): {t1} {{\n"
            f"  if ('alpha' in x) {{\n"
            f"    return {branch_use};\n"
            f"  }}\n"
            f"  const _b: {t2} = x.beta;\n"
            f"  return {v1};\n"
            f"}}\n"
            f"export {{ read }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "type_predicate":
        bad = rng.random() < 0.45
        pred_ret = f"x is {t2}" if bad else f"x is {t1}"
        code = (
            f"function isFirst(x: {t1} | {t2}): {pred_ret} {{\n"
            f"  return typeof x === '{t1}';\n"
            f"}}\n"
            f"function use(x: {t1} | {t2}): {t1} {{\n"
            f"  if (isFirst(x)) return x;\n"
            f"  return {v1};\n"
            f"}}\n"
            f"export {{ use }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "asserts_fn":
        bad = rng.random() < 0.45
        call_assert = "" if bad else "  assertDefined(x);\n"
        code = (
            f"function assertDefined<T>(val: T | null | undefined): asserts val is T {{\n"
            f"  if (val == null) throw new Error('missing');\n"
            f"}}\n"
            f"function getVal(x: {t1} | undefined): {t1} {{\n"
            f"{call_assert}"
            f"  return x;\n"
            f"}}\n"
            f"export {{ getVal }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "destructured_discriminated":
        bad = rng.random() < 0.45
        ret_t = t2 if bad else t1
        code = (
            f"type Ev = {{ kind: 'a'; payload: {t1} }} | {{ kind: 'b'; payload: {t2} }};\n"
            f"function extract(ev: Ev): {ret_t} {{\n"
            f"  const {{ kind, payload }} = ev;\n"
            f"  if (kind === 'a') {{\n"
            f"    return payload;\n"
            f"  }}\n"
            f"  return {v2 if bad else v1};\n"
            f"}}\n"
            f"export {{ extract }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "aliased_condition":
        bad = rng.random() < 0.45
        ret_t = t2 if bad else t1
        code = (
            f"function check(x: {t1} | {t2}): {ret_t} {{\n"
            f"  const isFirst = typeof x === '{t1}';\n"
            f"  if (isFirst) {{\n"
            f"    return x;\n"
            f"  }}\n"
            f"  return {v2 if bad else v1};\n"
            f"}}\n"
            f"export {{ check }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "const_key_indexed_narrow":
        bad = rng.random() < 0.45
        ret_t = t2 if bad else t1
        code = (
            f"function readKey(obj: Record<string, {t1} | {t2}>, k: string): {ret_t} {{\n"
            f"  const key = k;\n"
            f"  if (typeof obj[key] === '{t1}') {{\n"
            f"    return obj[key];\n"
            f"  }}\n"
            f"  return {v2 if bad else v1};\n"
            f"}}\n"
            f"export {{ readKey }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # closure_reassignment
    bad = rng.random() < 0.5
    decl = "let x: string | number = 'hi';" if bad else "const x: string | number = 'hi';"
    reassign = "x = 123;\n" if bad else ""
    code = (
        f"function test() {{\n"
        f"  {decl}\n"
        f"  if (typeof x === 'string') {{\n"
        f"    const fn = () => x.toUpperCase();\n"
        f"    {reassign}"
        f"    return fn();\n"
        f"  }}\n"
        f"  return '';\n"
        f"}}\n"
        f"export {{ test }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_destructuring_indexed(rng: random.Random) -> tuple[str, str]:
    t1, t2 = _pick_distinct(rng, ("string", "number", "boolean"), 2)
    v1, v2 = _val_for(rng, t1), _val_for(rng, t2)
    mode = rng.choice([
        "array_index_access",
        "array_destruct_default",
        "record_index_access",
        "nested_obj_default",
        "rest_tuple_destruct",
        "param_array_destruct",
        "delete_optional_prop",
    ])

    if mode == "array_index_access":
        guarded = rng.random() < 0.5
        if guarded:
            code = (
                f"function head(xs: {t1}[]): {t1} {{\n"
                f"  const first = xs[0];\n"
                f"  return first !== undefined ? first : {v1};\n"
                f"}}\n"
                f"export {{ head }};\n"
            )
        else:
            code = (
                f"function head(xs: {t1}[]): {t1} {{\n"
                f"  const first = xs[0];\n"
                f"  return first;\n"
                f"}}\n"
                f"export {{ head }};\n"
            )
        return mode + ("_guarded" if guarded else "_raw"), code

    if mode == "array_destruct_default":
        has_default = rng.random() < 0.55
        lhs = f"const [a = {v1}, b = {v1}] = xs;" if has_default else "const [a, b] = xs;"
        code = (
            f"function pair(xs: {t1}[]): [{t1}, {t1}] {{\n"
            f"  {lhs}\n"
            f"  return [a, b];\n"
            f"}}\n"
            f"export {{ pair }};\n"
        )
        return mode + ("_def" if has_default else "_nodef"), code

    if mode == "record_index_access":
        has_fallback = rng.random() < 0.5
        expr = f"rec[k] ?? {v1}" if has_fallback else "rec[k]"
        code = (
            f"function lookup(rec: Record<string, {t1}>, k: string): {t1} {{\n"
            f"  return {expr};\n"
            f"}}\n"
            f"export {{ lookup }};\n"
        )
        return mode + ("_nullish" if has_fallback else "_raw"), code

    if mode == "nested_obj_default":
        bad = rng.random() < 0.45
        default_val = v2 if bad else v1
        code = (
            f"interface Cfg {{ inner?: {{ count?: {t1} }}; }}\n"
            f"function readCfg({{ inner: {{ count = {default_val} }} = {{}} }}: Cfg): {t1} {{\n"
            f"  return count;\n"
            f"}}\n"
            f"export {{ readCfg }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "param_array_destruct":
        has_default = rng.random() < 0.5
        param = f"[a = {v1}]: {t1}[]" if has_default else f"[a]: {t1}[]"
        code = (
            f"function firstParam({param}): {t1} {{\n"
            f"  return a;\n"
            f"}}\n"
            f"export {{ firstParam }};\n"
        )
        return mode + ("_def" if has_default else "_nodef"), code

    if mode == "delete_optional_prop":
        req = rng.random() < 0.5
        field_decl = f"a: {t1};" if req else f"a?: {t1};"
        code = (
            f"interface Rec {{ {field_decl} b: {t2}; }}\n"
            f"function clear(r: Rec) {{\n"
            f"  delete r.a;\n"
            f"}}\n"
            f"export {{ clear }};\n"
        )
        return mode + ("_req" if req else "_opt"), code

    # rest_tuple_destruct
    bad = rng.random() < 0.45
    ret_t = t1 if bad else t2
    code = (
        f"function split(t: [{t1}, ...{t2}[]]): {ret_t} | undefined {{\n"
        f"  const [_head, ...tail] = t;\n"
        f"  return tail[0];\n"
        f"}}\n"
        f"export {{ split }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_classes_accessors(rng: random.Random) -> tuple[str, str]:
    t1, t2, t3 = _pick_distinct(rng, ("string", "number", "boolean"), 3)
    v1, v2, v3 = _val_for(rng, t1), _val_for(rng, t2), _val_for(rng, t3)
    mode = rng.choice([
        "divergent_accessor",
        "abstract_subclass",
        "override_method",
        "private_brand",
        "ctor_param_props",
        "strict_prop_init",
        "polymorphic_this_builder",
    ])

    if mode == "divergent_accessor":
        bad = rng.random() < 0.45
        assign_val = v3 if bad else v2
        code = (
            f"class Box {{\n"
            f"  #v: {t1} = {v1};\n"
            f"  get value(): {t1} {{ return this.#v; }}\n"
            f"  set value(x: {t1} | {t2}) {{ this.#v = typeof x === '{t1}' ? x : {v1}; }}\n"
            f"}}\n"
            f"const b = new Box();\n"
            f"b.value = {assign_val};\n"
            f"const out: {t1} = b.value;\n"
            f"export {{ out }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "abstract_subclass":
        bad = rng.random() < 0.5
        impl = "" if bad else f"  compute(): {t1} {{ return {v1}; }}\n"
        code = (
            f"abstract class Base {{\n"
            f"  abstract compute(): {t1};\n"
            f"}}\n"
            f"class Derived extends Base {{\n"
            f"{impl}"
            f"}}\n"
            f"const d = new Derived();\n"
            f"export {{ d }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "override_method":
        use_override = rng.random() < 0.5
        kw = "override " if use_override else ""
        code = (
            f"class Parent {{\n"
            f"  label(): {t1} {{ return {v1}; }}\n"
            f"}}\n"
            f"class Child extends Parent {{\n"
            f"  {kw}label(): {t1} {{ return {v1}; }}\n"
            f"}}\n"
            f"const c = new Child();\n"
            f"export {{ c }};\n"
        )
        return mode + ("_kw" if use_override else "_nokw"), code

    if mode == "private_brand":
        bad = rng.random() < 0.5
        code = (
            f"class A {{ private tag: {t1} = {v1}; public x: {t2} = {v2}; }}\n"
            f"class B {{ private tag: {t1} = {v1}; public x: {t2} = {v2}; }}\n"
            f"const a: A = new {'B' if bad else 'A'}();\n"
            f"export {{ a }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "strict_prop_init":
        bad = rng.random() < 0.5
        field_line = f"  x: {t1};" if bad else f"  x!: {t1};"
        code = (
            f"class Holder {{\n"
            f"{field_line}\n"
            f"  constructor() {{ this.init(); }}\n"
            f"  private init() {{ this.x = {v1}; }}\n"
            f"}}\n"
            f"export {{ Holder }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "polymorphic_this_builder":
        bad = rng.random() < 0.45
        ret_check = t2 if bad else t1
        code = (
            f"class BaseBuilder {{\n"
            f"  step(): this {{ return this; }}\n"
            f"}}\n"
            f"class SubBuilder extends BaseBuilder {{\n"
            f"  value: {t1} = {v1};\n"
            f"}}\n"
            f"const out: {ret_check} = new SubBuilder().step().value;\n"
            f"export {{ out }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # ctor_param_props
    bad = rng.random() < 0.45
    mut = f"p.id = {v1};\n" if bad else ""
    code = (
        f"class Point {{\n"
        f"  constructor(public readonly id: {t1}, protected score: {t2}) {{}}\n"
        f"  read(): {t2} {{ return this.score; }}\n"
        f"}}\n"
        f"const p = new Point({v1}, {v2});\n"
        f"{mut}"
        f"const s: {t2} = p.read();\n"
        f"export {{ s }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_as_const_tuples(rng: random.Random) -> tuple[str, str]:
    t1, t2 = _pick_distinct(rng, ("string", "number", "boolean"), 2)
    v1, v2 = _val_for(rng, t1), _val_for(rng, t2)
    mode = rng.choice([
        "as_const_readonly",
        "satisfies_preserves_literal",
        "variadic_tuple",
        "optional_tuple_len",
        "leading_rest_tuple",
        "readonly_array_assign",
    ])

    if mode == "as_const_readonly":
        bad = rng.random() < 0.5
        check = "cfg.ports.push(80);" if bad else "const p: 80 | 443 = cfg.ports[0];"
        code = (
            f"const cfg = {{ host: 'localhost', ports: [80, 443] }} as const;\n"
            f"{check}\n"
            f"export {{ cfg }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "satisfies_preserves_literal":
        bad = rng.random() < 0.45
        expected = '"blue"' if bad else '"red"'
        code = (
            f"type Palette = Record<string, string | [number, number, number]>;\n"
            f"const palette = {{\n"
            f"  primary: 'red',\n"
            f"  rgb: [255, 0, 0],\n"
            f"}} as const satisfies Palette;\n"
            f"const p: {expected} = palette.primary;\n"
            f"export {{ p }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "variadic_tuple":
        bad = rng.random() < 0.45
        arg_last = v1 if bad else v2
        code = (
            f"function concat<T extends readonly unknown[], U extends readonly unknown[]>(a: [...T], b: [...U]): [...T, ...U] {{\n"
            f"  return [...a, ...b];\n"
            f"}}\n"
            f"const merged = concat([{v1}] as const, [{arg_last}] as const);\n"
            f"const second: {t2} = merged[1];\n"
            f"export {{ second }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "leading_rest_tuple":
        bad = rng.random() < 0.5
        tup = f"[{v1}, {v1}, {v1}]" if bad else f"[{v1}, {v1}, {v2}]"
        code = (
            f"type EndsWithSecond = [...{t1}[], {t2}];\n"
            f"const t: EndsWithSecond = {tup};\n"
            f"export {{ t }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "readonly_array_assign":
        bad = rng.random() < 0.5
        src_t = f"readonly {t1}[]" if bad else f"{t1}[]"
        code = (
            f"declare const src: {src_t};\n"
            f"const dst: {t1}[] = src;\n"
            f"export {{ dst }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # optional_tuple_len
    bad = rng.random() < 0.5
    tup = f"[{v1}, {v2}, {v1}]" if bad else f"[{v1}]"
    code = (
        f"type OptPair = [{t1}, {t2}?];\n"
        f"const p: OptPair = {tup};\n"
        f"export {{ p }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_weak_intersections_unions(rng: random.Random) -> tuple[str, str]:
    t1, t2, t3 = _pick_distinct(rng, ("string", "number", "boolean"), 3)
    v1, v2, v3 = _val_for(rng, t1), _val_for(rng, t2), _val_for(rng, t3)
    mode = rng.choice([
        "weak_type_check",
        "exact_optional_undef",
        "excess_property_fresh",
        "intersection_never",
        "index_sig_access",
        "union_excess_prop",
        "fn_intersection_overload",
        "empty_object_nullish",
    ])

    if mode == "weak_type_check":
        bad = rng.random() < 0.55
        src = f"{{ unrelated: {v3} }}" if bad else f"{{ a: {v1}, unrelated: {v3} }}"
        code = (
            f"interface WeakOpts {{ a?: {t1}; b?: {t2}; }}\n"
            f"const raw = {src};\n"
            f"const opts: WeakOpts = raw;\n"
            f"export {{ opts }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "exact_optional_undef":
        explicit_undef = rng.random() < 0.6
        val = "undefined" if explicit_undef else v1
        code = (
            f"interface Settings {{ name?: {t1}; }}\n"
            f"const s: Settings = {{ name: {val} }};\n"
            f"export {{ s }};\n"
        )
        return mode + ("_undef" if explicit_undef else "_val"), code

    if mode == "excess_property_fresh":
        fresh = rng.random() < 0.5
        if fresh:
            code = (
                f"interface Point {{ x: {t1}; }}\n"
                f"const p: Point = {{ x: {v1}, y: {v2} }};\n"
                f"export {{ p }};\n"
            )
        else:
            code = (
                f"interface Point {{ x: {t1}; }}\n"
                f"const raw = {{ x: {v1}, y: {v2} }};\n"
                f"const p: Point = raw;\n"
                f"export {{ p }};\n"
            )
        return mode + ("_fresh" if fresh else "_aliased"), code

    if mode == "intersection_never":
        bad = rng.random() < 0.5
        assign = v1 if bad else "undefined as never"
        code = (
            f"type Impossible = {{ tag: 'a'; x: {t1} }} & {{ tag: 'b'; y: {t2} }};\n"
            f"function take(v: Impossible): never {{ return v; }}\n"
            f"const r = take({assign});\n"
            f"export {{ r }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "union_excess_prop":
        bad = rng.random() < 0.55
        lit = f"{{ a: {v1}, c: {v3} }}" if bad else f"{{ a: {v1}, b: {v2} }}"
        code = (
            f"type Choice = {{ a: {t1} }} | {{ b: {t2} }};\n"
            f"const c: Choice = {lit};\n"
            f"export {{ c }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "fn_intersection_overload":
        bad = rng.random() < 0.45
        ret_t = t3 if bad else t2
        code = (
            f"type Overloaded = ((x: {t1}) => {t2}) & ((x: {t2}) => {t1});\n"
            f"declare const fn: Overloaded;\n"
            f"const r: {ret_t} = fn({v1});\n"
            f"export {{ r }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "empty_object_nullish":
        bad = rng.random() < 0.55
        val = "null" if bad else v1
        code = (
            f"const nonNull: {{}} = {val};\n"
            f"export {{ nonNull }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # index_sig_access
    bracket = rng.random() < 0.5
    expr = 'dict["foo"]' if bracket else "dict.foo"
    code = (
        f"interface Dict {{ [k: string]: {t1}; fixed: {t2}; }}\n"
        f"function f(dict: Dict) {{\n"
        f"  const a = dict.fixed;\n"
        f"  const b = {expr};\n"
        f"  return [a, b];\n"
        f"}}\n"
        f"export {{ f }};\n"
    )
    return mode + ("_bracket" if bracket else "_dot"), code


def gen_async_promises(rng: random.Random) -> tuple[str, str]:
    t1, t2, t3 = _pick_distinct(rng, ("string", "number", "boolean"), 3)
    v1, v2, v3 = _val_for(rng, t1), _val_for(rng, t2), _val_for(rng, t3)
    mode = rng.choice([
        "await_nested_promise",
        "promise_all_tuple",
        "catch_unknown",
        "async_return_type",
        "promise_all_settled",
    ])

    if mode == "await_nested_promise":
        bad = rng.random() < 0.45
        ret_t = t2 if bad else t1
        code = (
            f"async function fetchNested(p: Promise<Promise<{t1}>>): Promise<{ret_t}> {{\n"
            f"  const val = await p;\n"
            f"  return val;\n"
            f"}}\n"
            f"export {{ fetchNested }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "promise_all_tuple":
        bad = rng.random() < 0.45
        check_t = t3 if bad else t2
        code = (
            f"async function loadAll(a: Promise<{t1}>, b: Promise<{t2}>): Promise<{check_t}> {{\n"
            f"  const [_x, y] = await Promise.all([a, b]);\n"
            f"  return y;\n"
            f"}}\n"
            f"export {{ loadAll }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "catch_unknown":
        bad = rng.random() < 0.55
        body = "return err.message;" if bad else "return err instanceof Error ? err.message : 'err';"
        code = (
            f"function safeRun(fn: () => string): string {{\n"
            f"  try {{\n"
            f"    return fn();\n"
            f"  }} catch (err) {{\n"
            f"    {body}\n"
            f"  }}\n"
            f"}}\n"
            f"export {{ safeRun }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "promise_all_settled":
        bad = rng.random() < 0.45
        ret_t = t2 if bad else t1
        code = (
            f"async function settled(p: Promise<{t1}>): Promise<{ret_t}[]> {{\n"
            f"  const rs = await Promise.allSettled([p]);\n"
            f"  const out: {ret_t}[] = [];\n"
            f"  for (const r of rs) {{\n"
            f"    if (r.status === 'fulfilled') out.push(r.value);\n"
            f"  }}\n"
            f"  return out;\n"
            f"}}\n"
            f"export {{ settled }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # async_return_type
    bad = rng.random() < 0.5
    ret_ann = t1 if bad else f"Promise<{t1}>"
    code = (
        f"async function compute(): {ret_ann} {{\n"
        f"  return {v1};\n"
        f"}}\n"
        f"export {{ compute }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_template_literals_keys(rng: random.Random) -> tuple[str, str]:
    mode = rng.choice(["cartesian_template", "infer_prefix", "intrinsic_case", "indexed_template"])

    if mode == "cartesian_template":
        bad = rng.random() < 0.5
        val = '"top-center"' if bad else '"top-left"'
        code = (
            f"type V = 'top' | 'bottom';\n"
            f"type H = 'left' | 'right';\n"
            f"type Pos = `${{V}}-${{H}}`;\n"
            f"const p: Pos = {val};\n"
            f"export {{ p }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "infer_prefix":
        bad = rng.random() < 0.45
        val = '"bar"' if bad else '"foo"'
        code = (
            f"type StripPrefix<S extends string> = S extends `on_${{infer Rest}}` ? Rest : never;\n"
            f"type Ev = StripPrefix<'on_foo'>;\n"
            f"const ev: Ev = {val};\n"
            f"export {{ ev }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "intrinsic_case":
        bad = rng.random() < 0.45
        val = '"hello"' if bad else '"HELLO"'
        code = (
            f"type Loud = Uppercase<'hello'>;\n"
            f"const s: Loud = {val};\n"
            f"export {{ s }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # indexed_template
    bad = rng.random() < 0.45
    val = '"not_num"' if bad else "42"
    code = (
        f"type Metrics = {{ [K in `m_${{'a' | 'b'}}`]: number }};\n"
        f"const m: Metrics = {{ m_a: 1, m_b: {val} }};\n"
        f"export {{ m }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_enum_namespace_symbols(rng: random.Random) -> tuple[str, str]:
    t1, t2 = _pick_distinct(rng, ("string", "number"), 2)
    v1, v2 = _val_for(rng, t1), _val_for(rng, t2)
    mode = rng.choice(["string_enum_nominal", "numeric_enum_union", "unique_symbol_key", "interface_merge"])

    if mode == "string_enum_nominal":
        bad = rng.random() < 0.55
        rhs = '"A"' if bad else "Color.A"
        code = (
            f"enum Color {{ A = 'A', B = 'B' }}\n"
            f"const c: Color = {rhs};\n"
            f"export {{ c }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "numeric_enum_union":
        bad = rng.random() < 0.45
        rhs = '"bad"' if bad else "Status.Ok"
        code = (
            f"enum Status {{ Ok = 0, Fail = 1 }}\n"
            f"function check(s: Status): number {{ return s; }}\n"
            f"const n = check({rhs});\n"
            f"export {{ n }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "unique_symbol_key":
        bad = rng.random() < 0.5
        key_ref = "k2" if bad else "k1"
        code = (
            f"const k1: unique symbol = Symbol('k1');\n"
            f"const k2: unique symbol = Symbol('k2');\n"
            f"interface Tagged {{ [k1]: {t1}; }}\n"
            f"const obj: Tagged = {{ [{key_ref}]: {v1} }};\n"
            f"export {{ obj }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # interface_merge
    bad = rng.random() < 0.45
    init = f"{{ a: {v1} }}" if bad else f"{{ a: {v1}, b: {v2} }}"
    code = (
        f"interface Merged {{ a: {t1}; }}\n"
        f"interface Merged {{ b: {t2}; }}\n"
        f"const m: Merged = {init};\n"
        f"export {{ m }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_iterable_generators(rng: random.Random) -> tuple[str, str]:
    t1, t2 = _pick_distinct(rng, ("string", "number", "boolean"), 2)
    v1, v2 = _val_for(rng, t1), _val_for(rng, t2)
    mode = rng.choice(["filter_type_guard", "generator_yield", "map_entries_for_of", "custom_iterable"])

    if mode == "filter_type_guard":
        bad = rng.random() < 0.45
        guard = f"(x): x is {t1} => typeof x === '{t1}'" if not bad else f"(x) => typeof x === '{t1}'"
        code = (
            f"const mixed: ({t1} | {t2})[] = [{v1}, {v2}];\n"
            f"const onlyFirst: {t1}[] = mixed.filter({guard});\n"
            f"export {{ onlyFirst }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "generator_yield":
        bad = rng.random() < 0.45
        yield_val = v2 if bad else v1
        code = (
            f"function* gen(): Generator<{t1}, void, unknown> {{\n"
            f"  yield {yield_val};\n"
            f"}}\n"
            f"const out: {t1}[] = [...gen()];\n"
            f"export {{ out }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "map_entries_for_of":
        bad = rng.random() < 0.45
        target_t = t1 if bad else t2
        code = (
            f"function sumKeys(m: Map<{t1}, {t2}>): {target_t}[] {{\n"
            f"  const acc: {target_t}[] = [];\n"
            f"  for (const [_k, v] of m) {{\n"
            f"    acc.push(v);\n"
            f"  }}\n"
            f"  return acc;\n"
            f"}}\n"
            f"export {{ sumKeys }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    # custom_iterable
    bad = rng.random() < 0.45
    ret_t = t2 if bad else t1
    code = (
        f"const seq: Iterable<{t1}> = {{\n"
        f"  *[Symbol.iterator]() {{ yield {v1}; }},\n"
        f"}};\n"
        f"const arr: {ret_t}[] = Array.from(seq);\n"
        f"export {{ arr }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


def gen_recursive_structural(rng: random.Random) -> tuple[str, str]:
    t1, t2 = _pick_distinct(rng, ("string", "number", "boolean"), 2)
    v1, v2 = _val_for(rng, t1), _val_for(rng, t2)
    mode = rng.choice(["deep_readonly", "json_tree", "method_vs_prop_variance", "mutual_recursive"])

    if mode == "deep_readonly":
        bad = rng.random() < 0.5
        mut = f"cfg.nested.val = {v1};\n" if bad else ""
        code = (
            f"type DeepReadonly<T> = T extends object ? {{ readonly [K in keyof T]: DeepReadonly<T[K]> }} : T;\n"
            f"type Cfg = DeepReadonly<{{ nested: {{ val: {t1} }} }}>;\n"
            f"const cfg: Cfg = {{ nested: {{ val: {v1} }} }};\n"
            f"{mut}"
            f"const v: {t1} = cfg.nested.val;\n"
            f"export {{ v }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "json_tree":
        bad = rng.random() < 0.45
        leaf = "Symbol('x')" if bad else v1
        code = (
            f"type Json = string | number | boolean | null | Json[] | {{ [k: string]: Json }};\n"
            f"const doc: Json = {{ ok: true, items: [1, 'a', {{ leaf: {leaf} }}] }};\n"
            f"export {{ doc }};\n"
        )
        return mode + ("_err" if bad else "_ok"), code

    if mode == "method_vs_prop_variance":
        use_method = rng.random() < 0.5
        if use_method:
            iface = f"interface Box<T> {{ handle(x: T): void; }}"
        else:
            iface = f"interface Box<T> {{ handle: (x: T) => void; }}"
        code = (
            f"{iface}\n"
            f"declare const narrowBox: Box<{t1}>;\n"
            f"const wideBox: Box<{t1} | {t2}> = narrowBox;\n"
            f"export {{ wideBox }};\n"
        )
        return mode + ("_method" if use_method else "_prop"), code

    # mutual_recursive
    bad = rng.random() < 0.45
    child = f"{{ val: {v2} }}" if bad else f"{{ val: {v1} }}"
    code = (
        f"interface NodeA {{ val: {t1}; next?: NodeB; }}\n"
        f"interface NodeB {{ val: {t1}; prev?: NodeA; }}\n"
        f"const root: NodeA = {{ val: {v1}, next: {child} }};\n"
        f"export {{ root }};\n"
    )
    return mode + ("_err" if bad else "_ok"), code


TEMPLATES: list[tuple[str, Callable[[random.Random], tuple[str, str]]]] = [
    ("generics_inference", gen_generics_inference),
    ("conditional_infer", gen_conditional_infer),
    ("mapped_modifiers", gen_mapped_modifiers),
    ("overloads_signatures", gen_overloads_signatures),
    ("narrowing_cfa", gen_narrowing_cfa),
    ("destructuring_indexed", gen_destructuring_indexed),
    ("classes_accessors", gen_classes_accessors),
    ("as_const_tuples", gen_as_const_tuples),
    ("weak_intersections_unions", gen_weak_intersections_unions),
    ("async_promises", gen_async_promises),
    ("template_literals_keys", gen_template_literals_keys),
    ("enum_namespace_symbols", gen_enum_namespace_symbols),
    ("iterable_generators", gen_iterable_generators),
    ("recursive_structural", gen_recursive_structural),
]


def _pick_compiler_options(rng: random.Random, force_strict_options: bool) -> tuple[str, dict[str, Any]]:
    base: dict[str, Any] = {
        "target": "es2022",
        "module": "esnext",
        "noEmit": True,
        "skipLibCheck": True,
        "strict": True,
    }
    if force_strict_options:
        base["noUncheckedIndexedAccess"] = True
        base["exactOptionalPropertyTypes"] = True
        base["noImplicitOverride"] = True
        base["noPropertyAccessFromIndexSignature"] = True
        return "strict+all", base

    roll = rng.random()
    if roll < 0.35:
        return "strict", base
    if roll < 0.60:
        base["noUncheckedIndexedAccess"] = True
        return "strict+indexed", base
    if roll < 0.80:
        base["exactOptionalPropertyTypes"] = True
        return "strict+exactOpt", base
    base["noUncheckedIndexedAccess"] = True
    base["exactOptionalPropertyTypes"] = True
    base["noImplicitOverride"] = True
    base["noPropertyAccessFromIndexSignature"] = True
    return "strict+all", base


def generate_cases(
    num_cases: int,
    seed: int,
    strict_options: bool,
    template_filter: set[str],
) -> list[FuzzCase]:
    rng = random.Random(seed)
    active = [t for t in TEMPLATES if not template_filter or t[0] in template_filter]
    if not active:
        raise SystemExit(f"error: no templates match filter: {sorted(template_filter)}")

    cases: list[FuzzCase] = []
    for idx in range(num_cases):
        t_name, t_fn = active[idx % len(active)]
        variant, code = t_fn(rng)
        opts_tag, opts = _pick_compiler_options(rng, strict_options)
        cases.append(
            FuzzCase(
                case_id=idx,
                template=t_name,
                variant=variant,
                opts_tag=opts_tag,
                compiler_options=opts,
                code=code,
            )
        )
    return cases


def _first_line(text: str, max_len: int = 160) -> str:
    for ln in text.splitlines():
        s = ln.strip()
        if s:
            return s[:max_len]
    return ""


def _run_bounded(
    cmd: list[str],
    cwd: Path,
    timeout_s: float,
    env: dict[str, str] | None = None,
) -> tuple[int, str, bool]:
    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
        start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(timeout=timeout_s)
        return proc.returncode, (stdout or "") + "\n" + (stderr or ""), False
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except OSError:
            proc.kill()
        try:
            proc.communicate(timeout=1.0)
        except Exception:
            pass
        return -999, "", True


def _eval_case(
    case: FuzzCase,
    mimir_bin: Path,
    tsgo_bin: Path,
    lib_dir: Path | None,
    timeout_s: float,
    mmap_torture: bool,
    tmp_root: str,
) -> FuzzResult:
    t0 = time.perf_counter()
    with tempfile.TemporaryDirectory(prefix="tsfuzz_", dir=tmp_root) as td:
        base = Path(td)
        (base / "case.ts").write_text(case.code, encoding="utf-8")
        tsconfig_path = base / "tsconfig.json"
        tsconfig_path.write_text(
            json.dumps({"compilerOptions": case.compiler_options, "files": ["case.ts"]}),
            encoding="utf-8",
        )
        lib_line = f'lib_dir = "{lib_dir.as_posix()}"\n' if lib_dir is not None else ""
        mimir_toml = base / "mimir.toml"
        mimir_toml.write_text(
            "[workspace]\n"
            'include = ["**/*"]\n'
            'ignore = [".git/**", "node_modules/**"]\n'
            "respect_gitignore = false\n"
            "threads = 1\n\n"
            "[check]\n"
            'tsconfig = "tsconfig.json"\n'
            "svelte = false\n"
            "astro = false\n"
            "jsx = true\n"
            "skip_lib_check = true\n"
            "warnings_as_errors = false\n"
            + lib_line,
            encoding="utf-8",
        )

        t_rc, t_out, t_to = _run_bounded(
            [str(tsgo_bin), "--noEmit", "-p", str(tsconfig_path)],
            cwd=base,
            timeout_s=timeout_s,
        )
        if t_to:
            return FuzzResult(
                case=case,
                status="TIMEOUT",
                tsgo_err=False,
                mimir_err=False,
                mimir_rc=-998,
                tsgo_codes=["TSGO_TIMEOUT"],
                tsgo_snippet="tsgo timeout",
                elapsed_ms=(time.perf_counter() - t0) * 1000.0,
            )

        t_codes = sorted(set(f"TS{m}" for m in TS_CODE_RE.findall(t_out)))
        t_err = t_rc != 0

        env = os.environ.copy()
        if mmap_torture:
            env["GLIBC_TUNABLES"] = "glibc.malloc.mmap_threshold=64"

        m_rc, m_out, m_to = _run_bounded(
            [str(mimir_bin), "check", "--config", str(mimir_toml), "--threads", "1"],
            cwd=base,
            timeout_s=timeout_s,
            env=env,
        )
        elapsed_ms = (time.perf_counter() - t0) * 1000.0

        if m_to:
            return FuzzResult(
                case=case,
                status="TIMEOUT",
                tsgo_err=t_err,
                mimir_err=False,
                mimir_rc=-999,
                tsgo_codes=t_codes,
                tsgo_snippet=_first_line(t_out),
                mimir_snippet="mimir timeout",
                elapsed_ms=elapsed_ms,
            )

        if m_rc < 0 or m_rc >= 128:
            return FuzzResult(
                case=case,
                status="CRASH",
                tsgo_err=t_err,
                mimir_err=True,
                mimir_rc=m_rc,
                tsgo_codes=t_codes,
                tsgo_snippet=_first_line(t_out),
                mimir_snippet=f"rc={m_rc} {_first_line(m_out)}",
                elapsed_ms=elapsed_ms,
            )

        m_codes = sorted(set(f"{c}:{name}" for c, name in MIMIR_DIAG_RE.findall(m_out)))
        m_err = m_rc != 0

        if m_err == t_err:
            status = "PASS"
        elif m_err and not t_err:
            status = "FP"
        else:
            status = "FN"

        return FuzzResult(
            case=case,
            status=status,
            tsgo_err=t_err,
            mimir_err=m_err,
            mimir_rc=m_rc,
            tsgo_codes=t_codes,
            mimir_codes=m_codes,
            tsgo_snippet=_first_line(t_out),
            mimir_snippet=_first_line(m_out),
            elapsed_ms=elapsed_ms,
        )


# ---------------------------------------------------------------------------
# Lint, Type-Aware, Modern Globals, Svelte 5 & Astro 5 Audit Mode (--lint-audit)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class LintAuditCase:
    case_id: str
    category: str
    description: str
    files: dict[str, str]
    compiler_options: dict[str, Any] = field(
        default_factory=lambda: {
            "target": "es2022",
            "module": "esnext",
            "strict": True,
            "skipLibCheck": True,
            "noEmit": True,
        }
    )
    svelte: bool = False
    astro: bool = False
    lint_rules_override: dict[str, str] = field(default_factory=dict)
    expect_check_clean: bool = True
    compare_tsgo: bool = True
    forbid_rules: tuple[str, ...] = ()
    require_rules: tuple[str, ...] = ()


@dataclass
class LintAuditResult:
    case: LintAuditCase
    status: str  # PASS, LINT_FP, LINT_FN, CHECK_ERR, TSGO_MISMATCH, CRASH, TIMEOUT
    found_rules: list[str] = field(default_factory=list)
    detail: str = ""
    elapsed_ms: float = 0.0


def build_lint_audit_cases() -> list[LintAuditCase]:
    strict_base = {
        "target": "es2022",
        "module": "esnext",
        "strict": True,
        "skipLibCheck": True,
        "noEmit": True,
    }
    strict_unchecked = {**strict_base, "noUncheckedIndexedAccess": True}

    cases: list[LintAuditCase] = [
        # 1. X15004: Closure-mutated, loop-mutated, infinite loops, annotated nullable (FP guards + TPs)
        LintAuditCase(
            case_id="x15004_closure_mutated_plain_ts",
            category="x15004_closure",
            description="Plain TS closure-mutated booleans, property roots, and nullable objects",
            files={
                "case.ts": (
                    "interface Item { name: string }\n"
                    "declare function onClick(cb: () => void): void;\n"
                    "export function runFlags(other: boolean, ready: boolean): string {\n"
                    "  let flag = true;\n"
                    "  onClick(() => { flag = false; });\n"
                    "  const state = { open: true };\n"
                    "  onClick(() => { state.open = false; });\n"
                    "  if (flag && other) return 'a';\n"
                    "  if (!flag && other) return 'b';\n"
                    "  if (flag || other) return 'c';\n"
                    "  if (state.open && ready) return 'd';\n"
                    "  return 'e';\n"
                    "}\n"
                    "export function runNullable(init: Item, mode: number): string {\n"
                    "  let item: Item | null = init;\n"
                    "  onClick(() => { item = null; });\n"
                    "  if (mode === 1 && item) return item.name;\n"
                    "  if (mode === 2 && item !== null) return item.name;\n"
                    "  return item?.name ?? 'fallback';\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            forbid_rules=("X15004", "X15008"),
        ),
        LintAuditCase(
            case_id="x15004_loops_and_infinite",
            category="x15004_closure",
            description="Loop-mutated flags, awaited loop condition, and intentional infinite loops",
            files={
                "case.ts": (
                    "declare function done(): boolean;\n"
                    "declare function step(): Promise<boolean>;\n"
                    "export async function run(xs: number[], target: number): Promise<number> {\n"
                    "  let running = true;\n"
                    "  while (running) {\n"
                    "    if (done()) running = false;\n"
                    "  }\n"
                    "  let active = true;\n"
                    "  while (active) {\n"
                    "    active = await step();\n"
                    "  }\n"
                    "  let found = false;\n"
                    "  for (const x of xs) {\n"
                    "    if (x === target) { found = true; break; }\n"
                    "  }\n"
                    "  while (true) { if (done()) break; }\n"
                    "  for (;;) { if (done()) break; }\n"
                    "  return found ? 1 : 0;\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            forbid_rules=("X15004", "X10003"),
        ),
        LintAuditCase(
            case_id="x15004_annotated_nullable",
            category="x15004_closure",
            description="Explicitly annotated nullable variable initialized with non-nullish value",
            files={
                "case.ts": (
                    "interface Req { id: number }\n"
                    "declare function makeReq(): Req;\n"
                    "export function run(mode: number): number {\n"
                    "  const req: Req | undefined = makeReq();\n"
                    "  if (mode === 1 && req) return req.id;\n"
                    "  if (mode === 2 && req !== undefined) return req.id;\n"
                    "  return (req?.id ?? 0) + (req ?? { id: 1 }).id;\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            forbid_rules=("X15004", "X15008"),
        ),
        LintAuditCase(
            case_id="x15004_tp_always_truthy_and_coalesce",
            category="x15004_closure",
            description="TP: non-nullable object condition and never-nullish ?? must emit X15004",
            files={
                "case.ts": (
                    "export function bad(obj: { a: number }, s: string): string {\n"
                    "  if (obj) { return s ?? 'fallback'; }\n"
                    "  return '';\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            require_rules=("X15004",),
        ),
        # 2. X15004: Optional properties, Record<string, T> / T[] indexing & destructuring (both flag modes)
        LintAuditCase(
            case_id="x15004_indexed_destruct_default",
            category="x15004_indexed",
            description="Optional props, array/record indexing & destructuring (noUncheckedIndexedAccess=false)",
            files={
                "case.ts": (
                    "interface Node { name: string; opt?: { x: number } }\n"
                    "export function run(obj: Node, arr: Node[], rec: Record<string, Node>, k: string): string {\n"
                    "  const optVal = obj.opt?.x ?? 0;\n"
                    "  const direct = arr[0];\n"
                    "  const [first] = arr;\n"
                    "  const fromRec = rec[k];\n"
                    "  const { foo } = rec;\n"
                    "  if (direct && first && fromRec && foo) {\n"
                    "    return `${optVal}:${direct.name}:${first.name}:${fromRec.name}:${foo.name}`;\n"
                    "  }\n"
                    "  return arr[0]?.name ?? rec[k]?.name ?? first?.name ?? foo?.name ?? 'none';\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            forbid_rules=("X15004", "X15008"),
        ),
        LintAuditCase(
            case_id="x15004_indexed_destruct_checked",
            category="x15004_indexed",
            description="Optional props, array/record indexing & destructuring (noUncheckedIndexedAccess=true)",
            files={
                "case.ts": (
                    "interface Node { name: string; opt?: { x: number } }\n"
                    "export function run(obj: Node, arr: Node[], rec: Record<string, Node>, k: string): string {\n"
                    "  const optVal = obj.opt?.x ?? 0;\n"
                    "  const direct = arr[0];\n"
                    "  const [first] = arr;\n"
                    "  const fromRec = rec[k];\n"
                    "  const { foo } = rec;\n"
                    "  if (direct && first && fromRec && foo) {\n"
                    "    return `${optVal}:${direct.name}:${first.name}:${fromRec.name}:${foo.name}`;\n"
                    "  }\n"
                    "  return arr[0]?.name ?? rec[k]?.name ?? first?.name ?? foo?.name ?? 'none';\n"
                    "}\n"
                ),
            },
            compiler_options=strict_unchecked,
            forbid_rules=("X15004", "X15008"),
        ),
        LintAuditCase(
            case_id="x15004_tp_fixed_tuple_destruct",
            category="x15004_indexed",
            description="TP: fixed required tuple slot destructuring must still emit X15004",
            files={
                "case.ts": (
                    "interface Node { name: string }\n"
                    "export function bad(pair: [Node, Node]): string {\n"
                    "  const [first] = pair;\n"
                    "  if (first) return first.name;\n"
                    "  return '';\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            require_rules=("X15004",),
        ),
        # 3. X15004: Stdlib/DOM nullable returns, narrowing, generics, type predicates, Boolean/!!/as const
        LintAuditCase(
            case_id="x15004_stdlib_dom_and_narrowing",
            category="x15004_stdlib",
            description="Map.get, Array.find/at, RegExp.exec, DOM querySelector/getElementById, narrowing & generics",
            files={
                "case.ts": (
                    "type Msg = { kind: 'ok'; data: string } | { kind: 'err'; code: number };\n"
                    "function isStr(v: unknown): v is string { return typeof v === 'string'; }\n"
                    "const CONFIG = { enabled: true } as const;\n"
                    "export function run<T, B extends boolean, U extends { id: number } | undefined>(\n"
                    "  m: Map<string, number>,\n"
                    "  arr: { id: number }[],\n"
                    "  re: RegExp,\n"
                    "  raw: string | number,\n"
                    "  msg: Msg,\n"
                    "  genT: T,\n"
                    "  genB: B,\n"
                    "  genU: U,\n"
                    "  mode: number,\n"
                    "): number {\n"
                    "  const a = m.get('k');\n"
                    "  const b = arr.find((x) => x.id === 1);\n"
                    "  const c = arr.at(0);\n"
                    "  const d = re.exec('abc');\n"
                    "  const e = document.querySelector('.item');\n"
                    "  const g = document.getElementById('root');\n"
                    "  if (typeof raw === 'string' && isStr(raw)) return raw.length;\n"
                    "  if (msg.kind === 'ok') return msg.data.length;\n"
                    "  if (mode === 1 && Boolean(genT) && !!genB && CONFIG.enabled) return genU ? 1 : 2;\n"
                    "  if (mode === 2 && genU) return 3;\n"
                    "  if (a !== undefined && b && c && d && e && g) return a + b.id + c.id + d[0].length;\n"
                    "  return genU !== undefined ? 4 : 0;\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            forbid_rules=("X15004", "X15008"),
        ),
        # 4. X15008: Definite assignment `!`, closure-mutated `!`/`as`, contextual `as`, destructuring `!`
        LintAuditCase(
            case_id="x15008_fp_guards_real_world",
            category="x15008_assertions",
            description="Definite-assignment !, closure-mutated !/as, contextual as, array destructuring !",
            files={
                "case.ts": (
                    "interface Item { name: string }\n"
                    "declare function runCb(cb: (xs: number[]) => void): void;\n"
                    "declare function onReset(cb: () => void): void;\n"
                    "export function safe(xs: Item[], init: Item, cond: boolean) {\n"
                    "  let patches: number[];\n"
                    "  runCb((p) => { patches = p; });\n"
                    "  let condVal: string;\n"
                    "  if (cond) { condVal = 'ok'; }\n"
                    "  let el: Item | null = init;\n"
                    "  onReset(() => { el = null; });\n"
                    "  let x: number | string = 1;\n"
                    "  onReset(() => { x = 'a'; });\n"
                    "  const [first] = xs;\n"
                    "  const arr = [] as string[];\n"
                    "  arr.push('a');\n"
                    "  const tup = ['a', 1] as [string, number];\n"
                    "  const fn = ((s) => s.toUpperCase()) as (s: string) => string;\n"
                    "  const obj = { kind: 'a' } as { kind: 'a' | 'b' };\n"
                    "  const opts = {} as { readonly minLength?: number };\n"
                    "  const frozen = { a: 1 } as const;\n"
                    "  return [patches!, condVal!, el!.name, x as number, first!.name, arr, tup, fn, obj, opts.minLength, frozen];\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            forbid_rules=("X15008", "X15004"),
        ),
        LintAuditCase(
            case_id="x15008_only_with_x15004_disabled",
            category="x15008_assertions",
            description="X15008 FP guards remain active even when ts/no-unnecessary-condition is off",
            files={
                "case.ts": (
                    "interface Item { name: string }\n"
                    "declare function runCb(cb: (s: string) => void): void;\n"
                    "export function safe(xs: Item[]): [string, string, string] {\n"
                    "  const a = xs[0];\n"
                    "  const [b] = xs;\n"
                    "  let out: string;\n"
                    "  runCb((v) => { out = v; });\n"
                    "  return [a!.name, b!.name, out!];\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            lint_rules_override={"ts/no-unnecessary-condition": "off"},
            forbid_rules=("X15008",),
        ),
        LintAuditCase(
            case_id="x15008_tp_redundant_assertions",
            category="x15008_assertions",
            description="TP: genuinely redundant !, as, and straight-line assigned let! must emit X15008",
            files={
                "case.ts": (
                    "export function bad(s: string): [string, string] {\n"
                    "  let v: string;\n"
                    "  v = 'ok';\n"
                    "  return [s as string, v!];\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            require_rules=("X15008",),
        ),
        # 5. X15001 / X15002 / X15003: Promises & Thenables
        LintAuditCase(
            case_id="promises_fp_guards",
            category="promises",
            description="Valid awaited/void/catch/then/finally promises, custom thenables, optional promise cond, async map",
            files={
                "case.ts": (
                    "interface CustomThenable { then(onFulfilled: (v: number) => void): void }\n"
                    "async function fetchVal(): Promise<number> { return 1; }\n"
                    "export async function good<T>(\n"
                    "  ct: CustomThenable,\n"
                    "  maybeP: Promise<number> | undefined,\n"
                    "  unionP: Promise<number> | number,\n"
                    "  gen: T,\n"
                    "  nums: number[],\n"
                    "): Promise<number[]> {\n"
                    "  void fetchVal();\n"
                    "  fetchVal().catch(() => 0);\n"
                    "  fetchVal().then((v) => v, () => 0);\n"
                    "  fetchVal().catch(() => 0).finally(() => {});\n"
                    "  await fetchVal();\n"
                    "  await ct;\n"
                    "  await unionP;\n"
                    "  await gen;\n"
                    "  if (maybeP) { await maybeP; }\n"
                    "  return Promise.all(nums.map(async (n) => n + 1));\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            forbid_rules=("X15001", "X15002", "X15003", "X15004"),
        ),
        LintAuditCase(
            case_id="promises_tp_floating_misused_await",
            category="promises",
            description="TP: floating promise (X15001), misused promise (X15002), await non-thenable (X15003)",
            files={
                "case.ts": (
                    "async function fetchVal(): Promise<number> { return 1; }\n"
                    "declare function runVoid(cb: () => void): void;\n"
                    "export async function bad(): Promise<number> {\n"
                    "  fetchVal();\n"
                    "  const p = fetchVal();\n"
                    "  if (p) { runVoid(async () => { await fetchVal(); }); }\n"
                    "  return await 42;\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            expect_check_clean=False,  # TS2801 flags `if (p)` on Promise
            compare_tsgo=False,
            require_rules=("X15001", "X15002", "X15003"),
        ),
        # 6. X10001 (no-undef): Modern Browser / Web / Node / ES2025 Globals
        LintAuditCase(
            case_id="no_undef_modern_web_es2025_globals",
            category="globals",
            description="Modern Browser/Web/ES2025/Worker globals must never trigger X10001 no-undef",
            files={
                "case.ts": (
                    "export function checkGlobals(x: unknown) {\n"
                    "  return [\n"
                    "    typeof AudioContext,\n"
                    "    x instanceof AudioContext,\n"
                    "    x instanceof OffscreenCanvas,\n"
                    "    x instanceof WebGL2RenderingContext,\n"
                    "    x instanceof GPUDevice,\n"
                    "    x instanceof ResizeObserver,\n"
                    "    x instanceof IntersectionObserver,\n"
                    "    x instanceof MutationObserver,\n"
                    "    x instanceof AbortSignal,\n"
                    "    structuredClone({ a: 1 }),\n"
                    "    x instanceof BroadcastChannel,\n"
                    "    x instanceof CompressionStream,\n"
                    "    x instanceof DecompressionStream,\n"
                    "    x instanceof URLPattern,\n"
                    "    x instanceof Navigation,\n"
                    "    x instanceof Scheduler,\n"
                    "    x instanceof FileSystemHandle,\n"
                    "    x instanceof Worker,\n"
                    "    x instanceof SharedWorker,\n"
                    "    x instanceof ServiceWorker,\n"
                    "    x instanceof Highlight,\n"
                    "    x instanceof ViewTransition,\n"
                    "    CSS,\n"
                    "    Iterator,\n"
                    "    DisposableStack,\n"
                    "    AsyncDisposableStack,\n"
                    "    Temporal,\n"
                    "    CloseWatcher,\n"
                    "    TrustedHTML,\n"
                    "    trustedTypes,\n"
                    "    originAgentCluster,\n"
                    "  ];\n"
                    "}\n"
                ),
            },
            compiler_options=strict_base,
            compare_tsgo=False,
            expect_check_clean=False,  # Temporal / CloseWatcher / TrustedHTML may vary by TS lib target
            forbid_rules=("X10001",),
        ),
        LintAuditCase(
            case_id="no_undef_tp_undeclared_ident",
            category="globals",
            description="TP: genuinely undeclared identifier must emit X10001 no-undef",
            files={
                "case.ts": "export const x = definitelyUndeclaredGlobal999();\n",
            },
            compiler_options=strict_base,
            expect_check_clean=False,
            compare_tsgo=False,
            require_rules=("X10001",),
        ),
        # 7. Svelte 5 Stress Templates
        LintAuditCase(
            case_id="svelte5_runes_snippets_svg_mathml_head",
            category="svelte5",
            description="Svelte 5 $state/$state.raw/$derived/$derived.by/$effect/$props/$bindable/snippets/SVG/MathML/head",
            files={
                "Comp.svelte": (
                    '<script lang="ts">\n'
                    'import type { Snippet } from "svelte";\n'
                    "interface Props {\n"
                    "  title: string;\n"
                    "  value?: string;\n"
                    "  children?: Snippet;\n"
                    "  row?: Snippet<[string, number]>;\n"
                    "}\n"
                    'let { title, value = $bindable(""), children, row }: Props = $props();\n'
                    "let open = $state(true);\n"
                    'let rawItems = $state.raw<{ id: string; label: string }[]>([{ id: "1", label: "One" }]);\n'
                    "const count = $derived(rawItems.length);\n"
                    "const summary = $derived.by(() => `${title}: ${count}`);\n"
                    "const activeAndReady = $derived(open && count > 0);\n"
                    "let inputEl = $state<HTMLInputElement | null>(null);\n"
                    "$effect(() => {\n"
                    "  if (inputEl && open) { inputEl.focus(); }\n"
                    "});\n"
                    "function toggle(): void { open = !open; }\n"
                    "</script>\n"
                    "<svelte:head>\n"
                    "  <title>{summary}</title>\n"
                    '  <meta name="description" content="Svelte 5 audit" />\n'
                    '  <link rel="icon" href="/favicon.svg" />\n'
                    "</svelte:head>\n"
                    "<search>\n"
                    "  <input bind:this={inputEl} bind:value />\n"
                    '  <button type="button" onclick={toggle}>Toggle</button>\n'
                    "</search>\n"
                    "{#if activeAndReady}<p>{summary}</p>{/if}\n"
                    "{#each rawItems as item, idx (item.id)}\n"
                    "  {#if row}{@render row(item.label, idx)}{:else}<span>{item.label}</span>{/if}\n"
                    "{/each}\n"
                    "{@render children?.()}\n"
                    '<svg viewBox="0 0 24 24" width="24" height="24">\n'
                    '  <defs><filter id="b"><feGaussianBlur stdDeviation="2" /></filter></defs>\n'
                    '  <path d="M0 0 L24 24" stroke="currentColor" stroke-width="2" stroke-linecap="round" />\n'
                    "</svg>\n"
                    '<math display="block"><mfrac><mi>a</mi><mi>b</mi></mfrac></math>\n'
                ),
            },
            compiler_options=strict_base,
            svelte=True,
            compare_tsgo=False,
            expect_check_clean=True,
            forbid_rules=("X15004", "X15008", "X10001", "X14401", "X14402"),
        ),
        LintAuditCase(
            case_id="svelte5_generics_await_bind_getset",
            category="svelte5",
            description="Svelte 5 generics=\"T\", {#await}, getter/setter bind:value, bind:checked",
            files={
                "List.svelte": (
                    '<script lang="ts" generics="T extends { id: string; name: string }">\n'
                    'import type { Snippet } from "svelte";\n'
                    "interface Props { items: readonly T[]; loader: Promise<T[]>; renderItem: Snippet<[T]> }\n"
                    "let { items, loader, renderItem }: Props = $props();\n"
                    'let text = $state("hello");\n'
                    "let checked = $state(false);\n"
                    "</script>\n"
                    '<input type="text" bind:value={() => text, (v) => { text = v; }} />\n'
                    '<input type="checkbox" bind:checked />\n'
                    "{#if checked}<p>{text}</p>{/if}\n"
                    "{#each items as item (item.id)}{@render renderItem(item)}{/each}\n"
                    "{#await loader}\n"
                    "  <p>Loading</p>\n"
                    "{:then loaded}\n"
                    "  {#each loaded as entry (entry.id)}<span>{entry.name}</span>{/each}\n"
                    "{:catch err}\n"
                    "  <p>{String(err)}</p>\n"
                    "{/await}\n"
                ),
            },
            compiler_options=strict_base,
            svelte=True,
            compare_tsgo=False,
            expect_check_clean=True,
            forbid_rules=("X15004", "X15008", "X10001"),
        ),
        LintAuditCase(
            case_id="svelte5_tp_lint_rules",
            category="svelte5",
            description="TP: Svelte {#each} without key (X14401) and {@debug} (X14403) must fire",
            files={
                "Bad.svelte": (
                    '<script lang="ts">\n'
                    "const items = [1, 2, 3];\n"
                    "</script>\n"
                    "{@debug items}\n"
                    "{#each items as item}<span>{item}</span>{/each}\n"
                ),
            },
            compiler_options=strict_base,
            svelte=True,
            compare_tsgo=False,
            expect_check_clean=True,
            require_rules=("X14401", "X14403"),
        ),
        # 8. Astro 5 Stress Templates
        LintAuditCase(
            case_id="astro5_props_slots_svg_mathml_inline_script",
            category="astro5",
            description="Astro 5 frontmatter Props, slots, SVG filters/textPath, MathML, is:inline, define:vars",
            files={
                "Page.astro": (
                    "---\n"
                    'import { ClientRouter } from "astro:transitions";\n'
                    'import { getCollection, render } from "astro:content";\n'
                    'import { z } from "astro/zod";\n'
                    "interface Props { title: string; theme?: string }\n"
                    'const { title, theme = "dark" } = Astro.props;\n'
                    'const posts = await getCollection("blog");\n'
                    "const schema = z.object({ title: z.string() });\n"
                    "void schema;\n"
                    "const first = posts[0];\n"
                    "const rendered = first ? await render(first) : null;\n"
                    "const Content = rendered?.Content;\n"
                    "---\n"
                    '<html lang="en">\n'
                    "  <head><title>{title}</title><ClientRouter /></head>\n"
                    "  <body>\n"
                    '    <slot name="header" />\n'
                    "    <main>\n"
                    "      <h1>{title}</h1>\n"
                    "      {Content && <Content />}\n"
                    "      <slot />\n"
                    '      <button type="button" command="show-modal" commandfor="dlg">Open</button>\n'
                    '      <svg viewBox="0 0 100 100">\n'
                    '        <defs><filter id="g"><feGaussianBlur stdDeviation="4" /><feDropShadow dx="0" dy="2" /></filter></defs>\n'
                    '        <text><textPath href="#c">Astro</textPath></text>\n'
                    "      </svg>\n"
                    '      <math display="block"><mfrac><mi>x</mi><mn>2</mn></mfrac></math>\n'
                    "    </main>\n"
                    '    <script is:inline>window.__ready = true;</script>\n'
                    '    <script define:vars={{ theme }}>document.documentElement.dataset.theme = theme;</script>\n'
                    '    <style define:vars={{ theme }}>h1 { content: var(--theme); }</style>\n'
                    "  </body>\n"
                    "</html>\n"
                ),
            },
            compiler_options=strict_base,
            astro=True,
            compare_tsgo=False,
            expect_check_clean=True,
            forbid_rules=("X15004", "X15008", "X10001", "X14601", "X14604", "X14605", "X14606"),
        ),
        LintAuditCase(
            case_id="astro5_client_islands_and_tp",
            category="astro5",
            description="Astro 5 client:* directives with serializable props (0 FP) and function prop TP (X14602)",
            files={
                "Counter.svelte": (
                    '<script lang="ts">\n'
                    "interface Props { count: number; label: string; onDone?: () => void }\n"
                    "let { count, label, onDone }: Props = $props();\n"
                    "</script>\n"
                    '<button type="button" onclick={() => onDone?.()}>{label}: {count}</button>\n'
                ),
                "Ok.astro": (
                    "---\n"
                    'import Counter from "./Counter.svelte";\n'
                    "const initial = 5;\n"
                    'const label = "Clicks";\n'
                    "---\n"
                    "<Counter client:load count={initial} label={label} />\n"
                    "<Counter client:visible count={initial} label={label} />\n"
                    "<Counter client:idle count={initial} label={label} />\n"
                    '<Counter client:media="(max-width: 600px)" count={initial} label={label} />\n'
                ),
            },
            compiler_options=strict_base,
            svelte=True,
            astro=True,
            compare_tsgo=False,
            expect_check_clean=True,
            forbid_rules=("X14602", "X15004", "X15008", "X10001"),
        ),
        LintAuditCase(
            case_id="astro5_tp_non_serializable_client_prop",
            category="astro5",
            description="TP: function prop passed to client:load island must emit X14602",
            files={
                "Counter.svelte": (
                    '<script lang="ts">\n'
                    "let { onDone }: { onDone: () => void } = $props();\n"
                    "</script>\n"
                    '<button type="button" onclick={onDone}>Go</button>\n'
                ),
                "Bad.astro": (
                    "---\n"
                    'import Counter from "./Counter.svelte";\n'
                    "const handler = (): void => {};\n"
                    "---\n"
                    "<Counter client:load onDone={handler} />\n"
                ),
            },
            compiler_options=strict_base,
            svelte=True,
            astro=True,
            compare_tsgo=False,
            expect_check_clean=True,
            require_rules=("X14602",),
        ),
    ]
    return cases


def _eval_lint_audit_case(
    case: LintAuditCase,
    mimir_bin: Path,
    tsgo_bin: Path | None,
    lib_dir: Path | None,
    timeout_s: float,
    tmp_root: str,
) -> LintAuditResult:
    t0 = time.perf_counter()
    with tempfile.TemporaryDirectory(prefix="lintaudit_", dir=tmp_root) as td:
        base = Path(td)
        for rel_name, content in case.files.items():
            fp = base / rel_name
            fp.parent.mkdir(parents=True, exist_ok=True)
            fp.write_text(content, encoding="utf-8")

        tsconfig_path = base / "tsconfig.json"
        ts_payload: dict[str, Any] = {"compilerOptions": case.compiler_options}
        if case.svelte or case.astro:
            ts_payload["include"] = ["**/*"]
        else:
            ts_payload["files"] = sorted(case.files.keys())
        tsconfig_path.write_text(json.dumps(ts_payload), encoding="utf-8")

        lib_line = f'lib_dir = "{lib_dir.as_posix()}"\n' if lib_dir is not None else ""
        rules_section = ""
        if case.lint_rules_override:
            lines = ["\n[lint.rules]"]
            for k, v in case.lint_rules_override.items():
                lines.append(f'"{k}" = "{v}"')
            rules_section = "\n".join(lines) + "\n"

        mimir_toml = base / "mimir.toml"
        mimir_toml.write_text(
            "[workspace]\n"
            'include = ["**/*"]\n'
            'ignore = [".git/**", "node_modules/**", "tsconfig.json", "mimir.toml"]\n'
            "respect_gitignore = false\n"
            "threads = 1\n\n"
            "[check]\n"
            'tsconfig = "tsconfig.json"\n'
            f"svelte = {'true' if case.svelte else 'false'}\n"
            f"astro = {'true' if case.astro else 'false'}\n"
            "jsx = true\n"
            "skip_lib_check = true\n"
            "warnings_as_errors = false\n"
            + lib_line
            + "\n[lint]\n"
            "type_aware = true\n"
            "typos = false\n"
            "unused = false\n"
            "entry_points = []\n"
            "ignore_words = []\n"
            "plugins = []\n"
            "warnings_as_errors = false\n"
            + rules_section,
            encoding="utf-8",
        )

        # 1. Optional tsgo parity check on plain TS cases
        if case.compare_tsgo and tsgo_bin is not None and case.expect_check_clean:
            t_rc, t_out, t_to = _run_bounded(
                [str(tsgo_bin), "--noEmit", "-p", str(tsconfig_path)],
                cwd=base,
                timeout_s=timeout_s,
            )
            if t_to:
                return LintAuditResult(case=case, status="TIMEOUT", detail="tsgo timeout", elapsed_ms=(time.perf_counter() - t0) * 1000.0)
            if t_rc != 0:
                return LintAuditResult(case=case, status="TSGO_MISMATCH", detail=f"tsgo failed: {_first_line(t_out)}", elapsed_ms=(time.perf_counter() - t0) * 1000.0)

        # 2. mimir check
        if case.expect_check_clean:
            c_rc, c_out, c_to = _run_bounded(
                [str(mimir_bin), "check", "--config", str(mimir_toml), "--threads", "1"],
                cwd=base,
                timeout_s=timeout_s,
            )
            if c_to:
                return LintAuditResult(case=case, status="TIMEOUT", detail="mimir check timeout", elapsed_ms=(time.perf_counter() - t0) * 1000.0)
            if c_rc < 0 or c_rc >= 128:
                return LintAuditResult(case=case, status="CRASH", detail=f"mimir check crash rc={c_rc}: {_first_line(c_out)}", elapsed_ms=(time.perf_counter() - t0) * 1000.0)
            if c_rc != 0:
                return LintAuditResult(case=case, status="CHECK_ERR", detail=_first_line(c_out, 240), elapsed_ms=(time.perf_counter() - t0) * 1000.0)

        # 3. mimir lint
        l_rc, l_out, l_to = _run_bounded(
            [str(mimir_bin), "lint", "--config", str(mimir_toml), "--threads", "1"],
            cwd=base,
            timeout_s=timeout_s,
        )
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        if l_to:
            return LintAuditResult(case=case, status="TIMEOUT", detail="mimir lint timeout", elapsed_ms=elapsed_ms)
        if l_rc < 0 or l_rc >= 128:
            return LintAuditResult(case=case, status="CRASH", detail=f"mimir lint crash rc={l_rc}: {_first_line(l_out)}", elapsed_ms=elapsed_ms)

        found_codes = sorted(set(code for code, _name in MIMIR_DIAG_RE.findall(l_out)))
        found_set = set(found_codes)

        bad_fps = [code for code in case.forbid_rules if code in found_set]
        if bad_fps:
            matching_lines = [ln.strip() for ln in l_out.splitlines() if any(f"[{c}]" in ln for c in bad_fps)]
            return LintAuditResult(
                case=case,
                status="LINT_FP",
                found_rules=found_codes,
                detail=f"forbidden rules fired {bad_fps}: " + " | ".join(matching_lines[:3]),
                elapsed_ms=elapsed_ms,
            )

        missing_tps = [code for code in case.require_rules if code not in found_set]
        if missing_tps:
            return LintAuditResult(
                case=case,
                status="LINT_FN",
                found_rules=found_codes,
                detail=f"required rules missing {missing_tps} (found={found_codes})",
                elapsed_ms=elapsed_ms,
            )

        return LintAuditResult(case=case, status="PASS", found_rules=found_codes, elapsed_ms=elapsed_ms)


def run_lint_audit(
    mimir_bin: Path,
    tsgo_bin: Path | None,
    lib_dir: Path | None,
    workers: int,
    timeout_s: float,
    category_filter: set[str],
    report_path: Path | None,
) -> int:
    all_cases = build_lint_audit_cases()
    cases = [c for c in all_cases if not category_filter or c.category in category_filter]
    if not cases:
        print(f"error: no lint-audit cases match categories: {sorted(category_filter)}", file=sys.stderr)
        return 2

    tmp_root = "/dev/shm" if Path("/dev/shm").is_dir() else tempfile.gettempdir()
    t0 = time.perf_counter()

    results: list[LintAuditResult] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futs = [
            pool.submit(_eval_lint_audit_case, c, mimir_bin, tsgo_bin, lib_dir, timeout_s, tmp_root)
            for c in cases
        ]
        for fut in futs:
            results.append(fut.result())

    elapsed = time.perf_counter() - t0
    passed = [r for r in results if r.status == "PASS"]
    failed = [r for r in results if r.status != "PASS"]
    pct = (100.0 * len(passed) / len(results)) if results else 0.0

    print(f"diff_fuzz --lint-audit | cases={len(results)} | workers={workers} | elapsed={elapsed:.2f}s")
    print(f"TOTAL: {len(passed)}/{len(results)} ({pct:.2f}%) | FAILURES={len(failed)}")

    cat_stats: dict[str, dict[str, int]] = collections.defaultdict(lambda: {"total": 0, "pass": 0, "fail": 0})
    for r in results:
        st = cat_stats[r.case.category]
        st["total"] += 1
        if r.status == "PASS":
            st["pass"] += 1
        else:
            st["fail"] += 1

    print("\nCategory Breakdown:")
    print(f"{'Category':<24} {'Pass/Total':>10} {'Rate':>7}")
    print("-" * 44)
    for cat, st in sorted(cat_stats.items()):
        rate = 100.0 * st["pass"] / st["total"] if st["total"] else 0.0
        print(f"{cat:<24} {st['pass']:>4}/{st['total']:<5} {rate:>6.1f}%")

    if failed:
        print(f"\nFailures ({len(failed)}):")
        for r in failed:
            print(f"  [{r.status}] {r.case.case_id} ({r.case.category}): {r.detail}")
    else:
        print("\nZero lint FPs / Zero Svelte & Astro regressions!")

    if report_path:
        report_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "mode": "lint-audit",
            "cases": len(results),
            "pass": len(passed),
            "fail": len(failed),
            "categories": dict(cat_stats),
            "failures": [
                {
                    "case_id": r.case.case_id,
                    "category": r.case.category,
                    "status": r.status,
                    "found_rules": r.found_rules,
                    "detail": r.detail,
                }
                for r in failed
            ],
        }
        report_path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        print(f"\nWrote JSON report: {report_path}")

    return 0 if not failed else 1


def _resolve_binary(path_arg: Path | None, default_path: Path, exe_name: str) -> Path:
    if path_arg is not None:
        return path_arg.expanduser().resolve()
    if default_path.is_file():
        return default_path.resolve()
    found = shutil.which(exe_name)
    if found:
        return Path(found).resolve()
    return default_path


def main() -> int:
    ap = argparse.ArgumentParser(description="Deterministic TS differential fuzzer (mimir check vs tsgo)")
    ap.add_argument("--seed", type=int, default=1, help="Deterministic RNG seed")
    ap.add_argument("--cases", type=int, default=200, help="Number of fuzz cases to generate (default: 200)")
    ap.add_argument("--workers", type=int, default=min(8, os.cpu_count() or 4), help="Parallel worker threads")
    ap.add_argument("--timeout", type=float, default=5.0, help="Strict per-invocation timeout in seconds")
    ap.add_argument("--mimir", type=Path, default=None, help="Path to mimir binary")
    ap.add_argument("--tsgo", type=Path, default=None, help="Path to tsgo binary")
    ap.add_argument("--lib-dir", type=Path, default=DEFAULT_LIB_DIR, help="Path to bundled TS lib .d.ts dir")
    ap.add_argument("--no-lib-dir", action="store_true", help="Use built-in prelude instead of bundled TS libs")
    ap.add_argument(
        "--strict-options",
        action="store_true",
        help="Force all strict flags (noUncheckedIndexedAccess + exactOptionalPropertyTypes + noImplicitOverride + noPropertyAccessFromIndexSignature) on every case",
    )
    ap.add_argument("--templates", default="", help="Comma-separated template names to run (default: all 14)")
    ap.add_argument("--lint-audit", action="store_true", help="Run type-aware lint, globals, Svelte 5, and Astro 5 audit suite")
    ap.add_argument("--lint-categories", default="", help="Comma-separated --lint-audit categories to run")
    ap.add_argument("--mmap-torture", action="store_true", help="Run mimir with GLIBC_TUNABLES=glibc.malloc.mmap_threshold=64")
    ap.add_argument("--top", type=int, default=15, help="Maximum deduplicated divergence clusters to print")
    ap.add_argument("--report", type=Path, default=None, help="Write full JSON report to path")
    args = ap.parse_args()

    mimir_bin = _resolve_binary(args.mimir, DEFAULT_MIMIR_BIN, "mimir")
    tsgo_bin = _resolve_binary(args.tsgo, DEFAULT_TSGO_BIN, "tsgo")
    if not mimir_bin.is_file():
        print(f"error: mimir binary not found: {mimir_bin}", file=sys.stderr)
        return 2

    lib_dir = None if args.no_lib_dir else (args.lib_dir if args.lib_dir.is_dir() else None)
    max_workers = max(1, min(12, os.cpu_count() or 4))
    workers = max(1, min(args.workers, max_workers))
    timeout_s = max(0.5, args.timeout)

    if args.lint_audit:
        cat_filter = {c.strip() for c in args.lint_categories.split(",") if c.strip()}
        return run_lint_audit(
            mimir_bin=mimir_bin,
            tsgo_bin=tsgo_bin if tsgo_bin.is_file() else None,
            lib_dir=lib_dir,
            workers=workers,
            timeout_s=timeout_s,
            category_filter=cat_filter,
            report_path=args.report,
        )

    if not tsgo_bin.is_file():
        print(f"error: tsgo binary not found: {tsgo_bin}", file=sys.stderr)
        return 2

    template_filter = {t.strip() for t in args.templates.split(",") if t.strip()}
    cases = generate_cases(args.cases, args.seed, args.strict_options, template_filter)

    tmp_root = "/dev/shm" if Path("/dev/shm").is_dir() else tempfile.gettempdir()
    t0 = time.perf_counter()

    results: list[FuzzResult] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futs = [
            pool.submit(_eval_case, c, mimir_bin, tsgo_bin, lib_dir, timeout_s, args.mmap_torture, tmp_root)
            for c in cases
        ]
        for fut in futs:
            results.append(fut.result())

    elapsed = time.perf_counter() - t0
    passed = [r for r in results if r.status == "PASS"]
    fps = [r for r in results if r.status == "FP"]
    fns = [r for r in results if r.status == "FN"]
    crashes = [r for r in results if r.status == "CRASH"]
    timeouts = [r for r in results if r.status == "TIMEOUT"]

    total = len(results)
    pct = (100.0 * len(passed) / total) if total else 0.0

    print(
        f"diff_fuzz | seed={args.seed} | cases={total} | strict_options={args.strict_options} | "
        f"workers={workers} | elapsed={elapsed:.2f}s | mmap_torture={args.mmap_torture}"
    )
    print(
        f"TOTAL: {len(passed)}/{total} ({pct:.2f}%) | "
        f"FP={len(fps)} FN={len(fns)} CRASH={len(crashes)} TIMEOUT={len(timeouts)}"
    )

    # Per-template summary
    tpl_stats: dict[str, dict[str, int]] = collections.defaultdict(
        lambda: {"total": 0, "pass": 0, "fp": 0, "fn": 0, "crash": 0, "timeout": 0}
    )
    for r in results:
        st = tpl_stats[r.case.template]
        st["total"] += 1
        st[r.status.lower()] += 1

    print("\nTemplate Breakdown:")
    print(f"{'Template':<28} {'Pass/Total':>10} {'Rate':>7} {'FP':>4} {'FN':>4} {'CR':>4} {'TO':>4}")
    print("-" * 66)
    for tpl, st in sorted(
        tpl_stats.items(),
        key=lambda kv: (kv[1]["total"] - kv[1]["pass"], kv[0]),
        reverse=True,
    ):
        rate = 100.0 * st["pass"] / st["total"] if st["total"] else 0.0
        print(
            f"{tpl:<28} {st['pass']:>4}/{st['total']:<5} {rate:>6.1f}% "
            f"{st['fp']:>4} {st['fn']:>4} {st['crash']:>4} {st['timeout']:>4}"
        )

    # Deduplicate divergences into clusters
    clusters: dict[tuple[Any, ...], list[FuzzResult]] = collections.defaultdict(list)
    for r in results:
        if r.status == "PASS":
            continue
        sig = (
            r.status,
            r.case.template,
            r.case.variant,
            r.case.opts_tag,
            tuple(r.tsgo_codes),
            tuple(r.mimir_codes),
        )
        clusters[sig].append(r)

    ranked = sorted(clusters.items(), key=lambda kv: (-len(kv[1]), kv[0]))
    if ranked:
        print(f"\nDeduplicated Divergences ({len(ranked)} unique clusters, showing top {min(args.top, len(ranked))}):")
        for idx, (sig, group) in enumerate(ranked[: args.top], start=1):
            status, tpl, variant, opts_tag, t_codes, m_codes = sig
            rep = min(group, key=lambda x: len(x.case.code))
            print(
                f"\n[{idx}] {status} ({len(group)}x) | template={tpl}/{variant} | opts={opts_tag} | "
                f"tsgo={list(t_codes)} | mimir={list(m_codes)}"
            )
            if rep.tsgo_snippet:
                print(f"  tsgo : {rep.tsgo_snippet}")
            if rep.mimir_snippet:
                print(f"  mimir: {rep.mimir_snippet}")
            print("  --- repro (case.ts) ---")
            for line in rep.case.code.rstrip().splitlines():
                print(f"  | {line}")
    else:
        print("\nZero divergences found!")

    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "seed": args.seed,
            "cases": total,
            "strict_options": args.strict_options,
            "pass": len(passed),
            "pass_rate_pct": round(pct, 3),
            "fp": len(fps),
            "fn": len(fns),
            "crash": len(crashes),
            "timeout": len(timeouts),
            "templates": dict(tpl_stats),
            "clusters": [
                {
                    "status": sig[0],
                    "count": len(group),
                    "template": sig[1],
                    "variant": sig[2],
                    "opts_tag": sig[3],
                    "compiler_options": group[0].case.compiler_options,
                    "tsgo_codes": list(sig[4]),
                    "mimir_codes": list(sig[5]),
                    "tsgo_snippet": group[0].tsgo_snippet,
                    "mimir_snippet": group[0].mimir_snippet,
                    "repro": min(group, key=lambda x: len(x.case.code)).case.code,
                }
                for sig, group in ranked
            ],
        }
        args.report.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        print(f"\nWrote JSON report: {args.report}")

    return 0 if (not crashes and not timeouts) else 1


if __name__ == "__main__":
    raise SystemExit(main())
