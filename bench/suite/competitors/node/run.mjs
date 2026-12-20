#!/usr/bin/env node
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { createRequire } from "node:module";
import { performance } from "node:perf_hooks";

const DEFAULT_CACHE_NODE_MODULES = path.join(
  os.homedir(),
  ".cache",
  "mimir-bench",
  "node",
  "node_modules",
);

const IGNORED_DIRS = new Set([
  "node_modules",
  ".git",
  ".svelte-kit",
  ".astro",
  "dist",
  "build",
  ".cache",
]);

const SOURCE_EXTENSIONS = new Set([
  ".svelte",
  ".astro",
  ".ts",
  ".tsx",
  ".mts",
  ".cts",
  ".js",
  ".jsx",
  ".mjs",
  ".cjs",
]);

function usage() {
  console.error(
    "Usage: node bench/suite/competitors/node/run.mjs <suite> <case> <fixture_path> <rounds> [node_modules_dir]",
  );
  process.exit(2);
}

function resolveNodeModulesDir(rawArg) {
  if (!rawArg) {
    return DEFAULT_CACHE_NODE_MODULES;
  }
  const resolved = path.resolve(rawArg);
  const nested = path.join(resolved, "node_modules");
  if (fs.existsSync(nested) && fs.statSync(nested).isDirectory()) {
    return nested;
  }
  return resolved;
}

function readSelfPeakRssMib() {
  if (process.platform === "linux") {
    try {
      const status = fs.readFileSync("/proc/self/status", "utf8");
      const match = /^VmHWM:\s+(\d+)\s+kB/m.exec(status);
      if (match) {
        return Number(match[1]) / 1024.0;
      }
    } catch {
      // Fall back to process.resourceUsage().
    }
  }
  const maxRss = process.resourceUsage().maxRSS;
  if (process.platform === "darwin") {
    return maxRss / (1024.0 * 1024.0);
  }
  return maxRss / 1024.0;
}

function countWorkspaceBytes(rootDir) {
  let total = 0;
  const stack = [rootDir];
  while (stack.length > 0) {
    const dir = stack.pop();
    const entries = fs.readdirSync(dir, { withFileTypes: true });
    for (const entry of entries) {
      if (entry.isDirectory()) {
        if (!IGNORED_DIRS.has(entry.name)) {
          stack.push(path.join(dir, entry.name));
        }
      } else if (entry.isFile()) {
        const ext = path.extname(entry.name).toLowerCase();
        if (SOURCE_EXTENSIONS.has(ext)) {
          total += fs.statSync(path.join(dir, entry.name)).size;
        }
      }
    }
  }
  return total;
}

function resolveProjectPaths(fixturePath) {
  const stat = fs.statSync(fixturePath);
  if (stat.isDirectory()) {
    const candidate = path.join(fixturePath, "tsconfig.json");
    return {
      workspace: fixturePath,
      tsconfigPath: fs.existsSync(candidate) ? candidate : undefined,
    };
  }
  return {
    workspace: path.dirname(fixturePath),
    tsconfigPath: fixturePath,
  };
}

function computeStats(durationsMs, bytes) {
  const sorted = [...durationsMs].sort((a, b) => a - b);
  const minMs = sorted[0];
  const maxMs = sorted[sorted.length - 1];
  const mid = Math.floor(sorted.length / 2);
  const medianMs =
    sorted.length % 2 === 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0;
  const mbPerSec = medianMs > 0 ? (bytes / 1e6) / (medianMs / 1000.0) : 0.0;
  return {
    median_ms: Number(medianMs.toFixed(4)),
    min_ms: Number(minMs.toFixed(4)),
    max_ms: Number(maxMs.toFixed(4)),
    mb_s: Number(mbPerSec.toFixed(4)),
  };
}

function runSvelteParse(suite, caseName, fixturePath, rounds, req) {
  const svelteCompiler = req("svelte/compiler");
  const src = fs.readFileSync(fixturePath, "utf8");
  const bytes = Buffer.byteLength(src, "utf8");
  const warmup = rounds >= 10 ? 3 : 1;

  let sink = 0;
  for (let i = 0; i < warmup; i++) {
    const ast = svelteCompiler.parse(src, { modern: true });
    sink = ast.fragment ? ast.fragment.nodes.length : 0;
  }

  const durationsMs = new Array(rounds);
  for (let i = 0; i < rounds; i++) {
    const t0 = performance.now();
    const ast = svelteCompiler.parse(src, { modern: true });
    const t1 = performance.now();
    durationsMs[i] = t1 - t0;
    sink = ast.fragment ? ast.fragment.nodes.length : 0;
  }

  const stats = computeStats(durationsMs, bytes);
  return {
    tool: "svelte",
    competitor: "svelte",
    suite,
    case: caseName,
    bytes,
    rounds,
    ...stats,
    peak_rss_mib: Number(readSelfPeakRssMib().toFixed(2)),
    arena_mib: null,
    diags: 0,
    sink,
  };
}

const SVELTE_CHECK_CHILD_BOOTSTRAP = `
const fs = require('node:fs');
process.on('exit', () => {
  let kib = 0;
  if (process.platform === 'linux') {
    try {
      const status = fs.readFileSync('/proc/self/status', 'utf8');
      const m = /^VmHWM:\\s+(\\d+)\\s+kB/m.exec(status);
      if (m) kib = Number(m[1]);
    } catch {}
  }
  if (!kib) {
    const maxRss = process.resourceUsage().maxRSS;
    kib = process.platform === 'darwin' ? maxRss / 1024 : maxRss;
  }
  try {
    fs.writeSync(3, String(kib));
  } catch {}
});
const [entry, ...cliArgs] = process.argv.slice(1);
process.argv = [process.execPath, entry, ...cliArgs];
require(entry);
`;

function runSvelteCheck(suite, caseName, fixturePath, rounds, req, nodeModulesDir) {
  const { workspace, tsconfigPath } = resolveProjectPaths(fixturePath);
  const bytes = countWorkspaceBytes(workspace);
  const svelteCheckEntry = req.resolve("svelte-check");

  const cliArgs = ["--workspace", workspace];
  if (tsconfigPath) {
    cliArgs.push("--tsconfig", tsconfigPath);
  }
  cliArgs.push("--output", "machine");

  const env = {
    ...process.env,
    NODE_PATH: process.env.NODE_PATH
      ? `${nodeModulesDir}${path.delimiter}${process.env.NODE_PATH}`
      : nodeModulesDir,
  };

  const durationsMs = new Array(rounds);
  let peakRssMib = 0.0;
  let diags = 0;
  let sink = 0;

  for (let i = 0; i < rounds; i++) {
    const t0 = performance.now();
    const res = spawnSync(
      process.execPath,
      ["-e", SVELTE_CHECK_CHILD_BOOTSTRAP, svelteCheckEntry, ...cliArgs],
      {
        cwd: workspace,
        env,
        stdio: ["ignore", "pipe", "pipe", "pipe"],
        maxBuffer: 64 * 1024 * 1024,
      },
    );
    const t1 = performance.now();
    durationsMs[i] = t1 - t0;

    if (res.error) {
      throw res.error;
    }

    const stdout = res.stdout ? res.stdout.toString("utf8") : "";
    const stderr = res.stderr ? res.stderr.toString("utf8") : "";
    const match = /COMPLETED\s+(\d+)\s+FILES\s+(\d+)\s+ERRORS\s+(\d+)\s+WARNINGS/.exec(stdout);
    if (!match) {
      throw new Error(
        `svelte-check did not emit a COMPLETED summary (exit=${res.status}):\nstdout:\n${stdout}\nstderr:\n${stderr}`,
      );
    }

    sink = Number(match[1]);
    diags = Number(match[2]);

    const fd3 = res.output && res.output[3] ? res.output[3].toString("utf8").trim() : "";
    const childHwmKib = Number(fd3);
    if (Number.isFinite(childHwmKib) && childHwmKib > 0) {
      const mib = childHwmKib / 1024.0;
      if (mib > peakRssMib) {
        peakRssMib = mib;
      }
    }
  }

  if (peakRssMib <= 0) {
    peakRssMib = readSelfPeakRssMib();
  }

  const stats = computeStats(durationsMs, bytes);
  return {
    tool: "svelte-check",
    competitor: "svelte-check",
    suite,
    case: caseName,
    bytes,
    rounds,
    ...stats,
    peak_rss_mib: Number(peakRssMib.toFixed(2)),
    arena_mib: null,
    diags,
    sink,
  };
}

async function runAstroCheck(suite, caseName, fixturePath, rounds, req) {
  const { workspace, tsconfigPath } = resolveProjectPaths(fixturePath);
  const bytes = countWorkspaceBytes(workspace);

  const { AstroCheck } = req("@astrojs/language-server");
  const tsPath = req.resolve("typescript");

  const origLog = console.log;
  const origInfo = console.info;
  console.log = (...args) => console.error(...args);
  console.info = (...args) => console.error(...args);

  const durationsMs = new Array(rounds);
  let diags = 0;
  let sink = 0;

  try {
    for (let i = 0; i < rounds; i++) {
      const t0 = performance.now();
      const checker = new AstroCheck(workspace, tsPath, tsconfigPath);
      const result = await checker.lint({});
      const t1 = performance.now();
      durationsMs[i] = t1 - t0;
      if (result.status !== "completed") {
        throw new Error(`astro-check did not complete (status=${String(result.status)})`);
      }
      diags = result.errors;
      sink = result.fileChecked;
    }
  } finally {
    console.log = origLog;
    console.info = origInfo;
  }

  const stats = computeStats(durationsMs, bytes);
  return {
    tool: "astro-check",
    competitor: "astro-check",
    suite,
    case: caseName,
    bytes,
    rounds,
    ...stats,
    peak_rss_mib: Number(readSelfPeakRssMib().toFixed(2)),
    arena_mib: null,
    diags,
    sink,
  };
}

async function main() {
  const args = process.argv.slice(2);
  if (args.length < 4 || args.length > 5) {
    usage();
  }

  const [suite, caseName, rawFixturePath, rawRounds, rawNodeModulesDir] = args;
  const fixturePath = path.resolve(rawFixturePath);
  const rounds = Number.parseInt(rawRounds, 10);
  if (!Number.isInteger(rounds) || rounds < 1) {
    console.error(`Invalid rounds: ${rawRounds}`);
    process.exit(2);
  }

  const nodeModulesDir = resolveNodeModulesDir(rawNodeModulesDir);
  if (!fs.existsSync(nodeModulesDir)) {
    console.error(`node_modules directory not found: ${nodeModulesDir}`);
    process.exit(2);
  }

  const req = createRequire(path.join(nodeModulesDir, "_mimir_bench_anchor.cjs"));

  let record;
  if (suite === "svelte") {
    record = runSvelteParse(suite, caseName, fixturePath, rounds, req);
  } else if (suite === "svelte-check" || suite === "svelte_check") {
    record = runSvelteCheck(suite, caseName, fixturePath, rounds, req, nodeModulesDir);
  } else if (suite === "astro-check" || suite === "astro_check") {
    record = await runAstroCheck(suite, caseName, fixturePath, rounds, req);
  } else {
    console.error(`Unsupported suite: ${suite}`);
    process.exit(2);
  }

  process.stdout.write(`${JSON.stringify(record)}\n`);
}

main().catch((err) => {
  console.error(err instanceof Error ? err.stack || err.message : String(err));
  process.exit(1);
});
