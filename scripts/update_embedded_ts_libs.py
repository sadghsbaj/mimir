#!/usr/bin/env python3
"""Generate the per-file raw-deflate embedded TypeScript standard library bundle.

Packs official Apache-2.0 Microsoft TypeScript `lib*.d.ts` declaration files into
`packages/check/libs/embedded_libs_bundle.bin` so `mimir check` has full ES/DOM/
WebWorker standard library coverage out of the box without requiring an external
`node_modules/typescript/lib` installation.

Binary container format (version 1, all integers little-endian):
  Header (20 bytes):
    [0..8]   magic        : b"MTSLIB\\x00\\x01"
    [8..12]  entry_count  : u32le
    [12..16] deps_offset  : u32le (byte offset of u16le dependency index table)
    [16..20] deps_count   : u32le (total u16le dependency entries)

  Sorted Entry Table (entry_count * 24 bytes, sorted by UTF-8 filename):
    [0..4]   name_offset  : u32le (byte offset of filename in Names Pool)
    [4..8]   name_len     : u32le (byte length of filename)
    [8..12]  data_offset  : u32le (byte offset of raw-deflate payload)
    [12..16] comp_len     : u32le (compressed byte length)
    [16..20] raw_len      : u32le (uncompressed UTF-8 byte length)
    [20..22] deps_start   : u16le (start index into Deps Table)
    [22..24] deps_len     : u16le (number of direct triple-slash lib deps)

  Deps Table (deps_count * 2 bytes):
    u16le indices into Entry Table representing leading `/// <reference lib="..." />`
    directives in source order (deduplicated).

  Names Pool:
    Concatenated UTF-8 filenames.

  Payloads Pool:
    Concatenated per-file raw-deflate (RFC 1951, wbits=-15, level=9) payloads.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import struct
import sys
import zlib
from pathlib import Path

MAGIC = b"MTSLIB\x00\x01"
HEADER_SIZE = 20
ENTRY_SIZE = 24

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = REPO_ROOT / "packages" / "check" / "libs" / "embedded_libs_bundle.bin"

# Canonical lib name -> filename aliases matching packages/check/libs/dag.odin.
LIB_ALIASES: dict[str, str] = {
    "es5.full": "lib.d.ts",
    "es6": "lib.es2015.d.ts",
    "es6.full": "lib.es6.d.ts",
    "es2015.full": "lib.es6.d.ts",
    "es7": "lib.es2016.d.ts",
    "esnext.asynciterable": "lib.es2018.asynciterable.d.ts",
    "esnext.symbol": "lib.es2019.symbol.d.ts",
    "esnext.bigint": "lib.es2020.bigint.d.ts",
    "esnext.weakref": "lib.es2021.weakref.d.ts",
    "esnext.object": "lib.es2024.object.d.ts",
    "esnext.regexp": "lib.es2024.regexp.d.ts",
    "esnext.string": "lib.es2024.string.d.ts",
    "esnext.float16": "lib.es2025.float16.d.ts",
    "esnext.iterator": "lib.es2025.iterator.d.ts",
    "esnext.promise": "lib.es2025.promise.d.ts",
}

TRIPLE_SLASH_LIB_RE = re.compile(
    r"""^\s*///\s*<\s*reference\s+[^>]*\blib\s*=\s*(?:"([^"]+)"|'([^']+)')[^>]*/\s*>\s*$""",
    re.IGNORECASE,
)


def canonical_filename(lib_name: str) -> str:
    low = lib_name.strip().lower()
    if low in LIB_ALIASES:
        return LIB_ALIASES[low]
    if low.startswith("lib.") and low.endswith(".d.ts"):
        return low
    return f"lib.{low}.d.ts"


def extract_leading_reference_libs(text: str) -> list[str]:
    """Extract leading `/// <reference lib="..." />` filenames matching dag.odin."""
    if text.startswith("\ufeff"):
        text = text[1:]

    refs: list[str] = []
    seen: set[str] = set()
    i = 0
    n = len(text)
    while i < n:
        while i < n and text[i] in " \t\r\n":
            i += 1
        if i + 1 >= n or text[i] != "/":
            break
        if text[i + 1] == "*":
            end = text.find("*/", i + 2)
            if end < 0:
                break
            i = end + 2
            continue
        if text[i + 1] == "/":
            nl = text.find("\n", i)
            if nl < 0:
                nl = n
            line = text[i:nl].rstrip("\r")
            m = TRIPLE_SLASH_LIB_RE.match(line)
            if m:
                raw_ref = m.group(1) or m.group(2) or ""
                canon = canonical_filename(raw_ref)
                if canon not in seen:
                    seen.add(canon)
                    refs.append(canon)
            i = nl + 1
            continue
        break
    return refs


def default_source_dir() -> Path | None:
    candidates = [
        REPO_ROOT / "references" / "typescript-go" / "internal" / "bundled" / "libs",
        Path("/home/colin/Main/01_programming/01_projects/01_current_projects/mimir/references/typescript-go/internal/bundled/libs"),
        Path.home() / ".cache" / "mimir-bench" / "node" / "node_modules" / "typescript" / "lib",
    ]
    for c in candidates:
        if c.is_dir() and (c / "lib.es5.d.ts").is_file():
            return c
    return None


def compress_raw_deflate(data: bytes) -> bytes:
    comp = zlib.compressobj(level=9, method=zlib.DEFLATED, wbits=-15)
    out = comp.compress(data) + comp.flush()
    # Verify exact round-trip integrity.
    restored = zlib.decompress(out, wbits=-15)
    if restored != data:
        raise RuntimeError("raw deflate round-trip verification failed")
    return out


def build_bundle(source_dir: Path, output_path: Path) -> None:
    lib_files = sorted(
        p for p in source_dir.iterdir()
        if p.is_file() and (p.name == "lib.d.ts" or (p.name.startswith("lib.") and p.name.endswith(".d.ts")))
    )
    if not lib_files:
        raise SystemExit(f"error: no lib*.d.ts files found in {source_dir}")

    # Deterministic ASCII/UTF-8 byte sort for binary search in Odin.
    lib_files.sort(key=lambda p: p.name.encode("utf-8"))
    name_to_idx = {p.name: idx for idx, p in enumerate(lib_files)}

    entries_meta: list[tuple[bytes, bytes, int, int, int]] = []
    deps_table: list[int] = []
    total_raw = 0
    total_comp = 0

    for p in lib_files:
        raw_bytes = p.read_bytes()
        text = raw_bytes.decode("utf-8")
        ref_names = extract_leading_reference_libs(text)
        deps_start = len(deps_table)
        for rn in ref_names:
            if rn not in name_to_idx:
                raise SystemExit(
                    f"error: {p.name} references '{rn}', which is missing from {source_dir}"
                )
            deps_table.append(name_to_idx[rn])
        deps_len = len(deps_table) - deps_start

        comp_bytes = compress_raw_deflate(raw_bytes)
        total_raw += len(raw_bytes)
        total_comp += len(comp_bytes)
        entries_meta.append((p.name.encode("utf-8"), comp_bytes, len(raw_bytes), deps_start, deps_len))

    entry_count = len(entries_meta)
    deps_count = len(deps_table)
    if entry_count > 0xFFFF or deps_count > 0xFFFF:
        raise SystemExit("error: bundle exceeds u16 index capacity")

    deps_offset = HEADER_SIZE + entry_count * ENTRY_SIZE
    names_offset = deps_offset + deps_count * 2

    names_blob = bytearray()
    name_offsets: list[tuple[int, int]] = []
    for name_bytes, _, _, _, _ in entries_meta:
        name_offsets.append((names_offset + len(names_blob), len(name_bytes)))
        names_blob.extend(name_bytes)

    payloads_offset = names_offset + len(names_blob)
    payloads_blob = bytearray()
    data_offsets: list[tuple[int, int]] = []
    for _, comp_bytes, _, _, _ in entries_meta:
        data_offsets.append((payloads_offset + len(payloads_blob), len(comp_bytes)))
        payloads_blob.extend(comp_bytes)

    out = bytearray()
    out.extend(struct.pack("<8sIII", MAGIC, entry_count, deps_offset, deps_count))
    for idx, (_, _, raw_len, deps_start, deps_len) in enumerate(entries_meta):
        n_off, n_len = name_offsets[idx]
        d_off, c_len = data_offsets[idx]
        out.extend(struct.pack("<IIIIIHH", n_off, n_len, d_off, c_len, raw_len, deps_start, deps_len))
    for dep_idx in deps_table:
        out.extend(struct.pack("<H", dep_idx))
    out.extend(names_blob)
    out.extend(payloads_blob)

    output_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = output_path.with_suffix(output_path.suffix + ".tmp")
    tmp_path.write_bytes(out)
    os.replace(tmp_path, output_path)

    sha = hashlib.sha256(out).hexdigest()
    ratio = (len(out) / total_raw * 100.0) if total_raw > 0 else 0.0
    print(
        f"wrote {output_path} ({len(out):,} B = {len(out)/1024:.1f} KiB, "
        f"{entry_count} files, {deps_count} deps, raw={total_raw:,} B, "
        f"compressed_payloads={total_comp:,} B, ratio={ratio:.1f}%, sha256={sha[:16]}...)"
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate Mimir's embedded TypeScript lib.*.d.ts bundle.")
    parser.add_argument(
        "--source",
        type=Path,
        default=None,
        help="Directory containing official Microsoft lib.*.d.ts files.",
    )
    parser.add_argument(
        "--out",
        type=Path,
        default=DEFAULT_OUTPUT,
        help=f"Output binary bundle path (default: {DEFAULT_OUTPUT}).",
    )
    args = parser.parse_args()

    src = args.source if args.source is not None else default_source_dir()
    if src is None or not src.is_dir():
        print("error: could not locate official TypeScript lib.*.d.ts directory; pass --source <dir>", file=sys.stderr)
        return 2

    build_bundle(src, args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
