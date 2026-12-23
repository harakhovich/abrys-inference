#!/usr/bin/env bun
/** Verify a packaged Abrys Inference release archive offline.
 *
 * The check extracts the archive into a temporary directory and never downloads
 * model weights. It checks the root layout, the Mach-O dependencies, the Metal
 * resource bundle, and the worker, model, and download contracts. It also forces
 * the bundled Swift runtime libraries to load through DYLD_LIBRARY_PATH.
 */

import {
  accessSync,
  closeSync,
  constants,
  createReadStream,
  createWriteStream,
  mkdirSync,
  mkdtempSync,
  openSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  unlinkSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, resolve } from "node:path";
import { pipeline } from "node:stream/promises";
import { fileURLToPath } from "node:url";
import { createGunzip } from "node:zlib";
import { extract } from "tar-stream";

const EXECUTABLES = ["abrys-worker", "abrys-models"];
const REQUIRED_BUNDLES = {
  "mlx-swift_Cmlx.bundle": "Contents/Resources/default.metallib",
  "swift-transformers_Hub.bundle": "Contents/Resources/gpt2_tokenizer_config.json",
};
const MINIMUM_MACOS = [14, 0];
const ARCHIVE_NAME =
  /^abrys-inference-v[0-9]+\.[0-9]+\.[0-9]+(?:-nightly\.[0-9]{8})?-macos-arm64\.tar\.gz$/;
const MAX_MEMBERS = 10_000;
const MAX_EXTRACTED_BYTES = 1 << 30;
// The decompressed stream carries the tar headers, the padding between the
// entries, and any PAX or GNU metadata on top of the file data. Allow 8 KiB
// per entry for that structure so this backstop never rejects a valid
// archive, plus the two 1 KiB end blocks.
const MAX_DECOMPRESSED_BYTES = MAX_EXTRACTED_BYTES + MAX_MEMBERS * 8 * 1024 + 2 * 1024;

class CheckFailure extends Error {}

function fail(message) {
  throw new CheckFailure(`package check failed: ${message}`);
}

function decode(bytes) {
  return new TextDecoder().decode(bytes);
}

async function readAll(reader) {
  const chunks = [];
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    if (value && value.length > 0) chunks.push(value);
  }
  let total = 0;
  for (const chunk of chunks) total += chunk.length;
  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.length;
  }
  return out;
}

function isFileAt(path) {
  try {
    const stats = statSync(path);
    return stats.isFile();
  } catch {
    return false;
  }
}

function isDirectoryAt(path) {
  try {
    const stats = statSync(path);
    return stats.isDirectory();
  } catch {
    return false;
  }
}

async function waitWithTimeout(proc, timeout) {
  let timer;
  const timeoutPromise = new Promise((resolveTimer) => {
    timer = setTimeout(() => resolveTimer("timeout"), timeout * 1000);
  });
  const result = await Promise.race([proc.exited, timeoutPromise]);
  clearTimeout(timer);
  return result;
}

async function readReadyLine(reader, timeout) {
  const decoder = new TextDecoder();
  const deadline = performance.now() + timeout * 1000;
  let data = "";
  while (!data.includes("\n")) {
    const remaining = deadline - performance.now();
    if (remaining <= 0) fail("timed out waiting for the worker ready frame");
    let timer;
    const timeoutPromise = new Promise((resolveTimer) => {
      timer = setTimeout(() => resolveTimer("timeout"), remaining);
    });
    const result = await Promise.race([reader.read(), timeoutPromise]);
    clearTimeout(timer);
    if (result === "timeout") fail("timed out waiting for the worker ready frame");
    const { value, done } = result;
    if (done) fail("the worker exited before the ready frame");
    data += decoder.decode(value, { stream: true });
  }
  return JSON.parse(data.slice(0, data.indexOf("\n")));
}

/** Walk a gzip tar once. The handler receives each entry header, its data
 * stream, and the callback that unlocks the parser for the next entry. The
 * handler may return a promise; the walk waits for it and rejects when it
 * rejects. Every decompressed byte is counted, so an archive cannot stream
 * past the size backstop before the entry limits are checked. */
function walkArchive(archive, onEntry) {
  return new Promise((resolvePromise, rejectPromise) => {
    let settled = false;
    const source = createReadStream(archive);
    const gunzip = createGunzip();
    const parser = extract();
    let decompressed = 0;
    const settle = (error) => {
      if (settled) return;
      settled = true;
      // Stop the input as soon as the walk settles.
      for (const stream of [source, gunzip, parser]) {
        try {
          stream.destroy();
        } catch {}
      }
      if (error) rejectPromise(error);
      else resolvePromise();
    };
    parser.on("entry", (header, stream, next) => {
      stream.on("error", (error) => {
        parser.destroy(error);
        settle(error);
      });
      let result;
      try {
        result = onEntry(header, stream, next);
      } catch (error) {
        parser.destroy(error);
        settle(error);
        return;
      }
      if (result !== undefined && typeof result.then === "function") {
        result.catch((error) => {
          parser.destroy(error);
          settle(error);
        });
      }
    });
    parser.on("error", (error) => settle(error));
    parser.on("finish", () => settle());
    parser.on("close", () => settle());
    source.on("error", settle);
    source.pipe(gunzip);
    gunzip.on("error", (error) => {
      parser.destroy(error);
      settle(error);
    });
    (async () => {
      try {
        for await (const chunk of gunzip) {
          decompressed += chunk.length;
          if (decompressed > MAX_DECOMPRESSED_BYTES) {
            throw new CheckFailure("the archive is too large when extracted");
          }
          if (!parser.write(chunk)) {
            await new Promise((resolveDrain) => parser.once("drain", resolveDrain));
          }
        }
        if (!settled) parser.end();
      } catch (error) {
        settle(error);
      }
    })();
  });
}

async function collectHeaders(archive) {
  const headers = [];
  const seen = new Set();
  let total = 0;
  await walkArchive(archive, (header, stream, next) => {
    headers.push({ name: header.name, type: header.type, size: header.size, mode: header.mode });
    // Enforce every limit as each header arrives, so a rejected archive
    // stops early instead of being read to the end.
    if (headers.length > MAX_MEMBERS) {
      fail(`the archive has too many entries: ${headers.length}`);
    }
    const name = header.name;
    if (!name || name.startsWith("/") || name.split("/").includes("..")) {
      fail(`the archive has an unsafe path: ${JSON.stringify(name)}`);
    }
    if (seen.has(name)) {
      fail(`the archive has a duplicate entry: ${name}`);
    }
    seen.add(name);
    if (header.type === "symlink" || header.type === "link") {
      fail(`the archive has a link: ${name}`);
    }
    if (
      header.type !== "file" &&
      header.type !== "contiguous-file" &&
      header.type !== "directory"
    ) {
      fail(`the archive has a special file: ${name}`);
    }
    if (header.type === "file" || header.type === "contiguous-file") {
      total += header.size;
      if (total > MAX_EXTRACTED_BYTES) {
        fail("the archive is too large when extracted");
      }
    }
    stream.on("end", next);
    stream.resume();
  });
  return headers;
}

async function writeEntries(archive, root, headers) {
  let position = 0;
  await walkArchive(archive, async (header, stream, next) => {
    const index = position;
    position += 1;
    // The second pass must repeat the first pass exactly. Compare every
    // field before writing, so a changed archive cannot slip an entry past
    // the validated headers.
    const expected = headers[index];
    if (
      expected === undefined ||
      expected.name !== header.name ||
      expected.type !== header.type ||
      expected.size !== header.size ||
      expected.mode !== header.mode
    ) {
      fail(`the archive changed between the two reads: ${JSON.stringify(header.name)}`);
    }
    const target = resolve(root, header.name);
    if (header.type === "directory") {
      mkdirSync(target, { recursive: true });
      next();
      return;
    }
    mkdirSync(dirname(target), { recursive: true });
    // Match the Python data filter: no high bits, no group/other write, and
    // the owner read and write bits always set.
    let mode = header.mode & 0o755;
    if (!(mode & 0o100)) mode &= ~0o111;
    mode |= 0o600;
    // Open the file exclusively, so two entries that map to the same file,
    // for example on a case-insensitive file system, cannot overwrite each
    // other.
    try {
      await pipeline(stream, createWriteStream(target, { flags: "wx", mode }));
    } catch (error) {
      fail(`the archive entry could not be written: ${error}`);
    }
    next();
  });
  if (position !== headers.length) {
    fail(
      `the archive changed between the two reads: ${position} entries, expected ${headers.length}`,
    );
  }
}

async function extractArchive(archive, root) {
  let headers;
  try {
    headers = await collectHeaders(archive);
  } catch (error) {
    if (error instanceof CheckFailure) throw error;
    fail(`the archive is not a valid gzip tar: ${error}`);
  }
  try {
    await writeEntries(archive, root, headers);
  } catch (error) {
    if (error instanceof CheckFailure) throw error;
    fail(`the archive is not a valid gzip tar: ${error}`);
  }
}

async function run(command, cwd, env = undefined) {
  const proc = Bun.spawn(command.map(String), {
    cwd,
    ...(env === undefined ? {} : { env }),
    stdout: "pipe",
    stderr: "pipe",
  });
  const stdoutPromise = readAll(proc.stdout.getReader());
  const stderrPromise = readAll(proc.stderr.getReader());
  const code = await proc.exited;
  const stdout = decode(await stdoutPromise);
  const stderr = decode(await stderrPromise);
  if (code !== 0) {
    fail(`${command.join(" ")} returned ${code}:\n${stdout}${stderr}`);
  }
  return stdout;
}

function versionExceedsMinimum(version) {
  for (let index = 0; index < Math.min(version.length, MINIMUM_MACOS.length); index += 1) {
    if (version[index] !== MINIMUM_MACOS[index]) {
      return version[index] > MINIMUM_MACOS[index];
    }
  }
  return version.length > MINIMUM_MACOS.length;
}

async function buildTarget(executable) {
  const output = await run(["xcrun", "vtool", "-show-build", executable], dirname(executable));
  let platform = null;
  let minos = null;
  for (const rawLine of output.split("\n")) {
    const parts = rawLine.split(/\s+/).filter((part) => part !== "");
    if (parts[0] === "platform") {
      platform = parts[1];
    } else if (parts[0] === "minos") {
      minos = parts[1];
    } else if (parts[0] === "version" && minos === null) {
      minos = parts[1];
    }
  }
  if (platform === null || minos === null) {
    fail(`${basename(executable)} has no macOS build version`);
  }
  const version = [];
  for (const part of minos.split(".").slice(0, 2)) {
    if (!/^[0-9]+$/.test(part)) {
      fail(`${basename(executable)} has an invalid minimum macOS version: ${minos}`);
    }
    version.push(Number(part));
  }
  return { platform, version, minos };
}

async function rpaths(executable) {
  const output = await run(["dyld_info", "-dependents", executable], dirname(executable));
  const result = [];
  let inRpaths = false;
  for (const rawLine of output.split("\n")) {
    const line = rawLine.trim();
    if (line.startsWith("-rpaths:")) {
      inRpaths = true;
      continue;
    }
    if (inRpaths && line) result.push(line);
  }
  return result;
}

async function dependencies(executable) {
  const output = await run(["dyld_info", "-dependents", executable], dirname(executable));
  const result = [];
  let inDylibs = false;
  for (const rawLine of output.split("\n")) {
    let line = rawLine.trim();
    if (line.startsWith("-linked_dylibs:")) {
      inDylibs = true;
      continue;
    }
    if (line.startsWith("-rpaths:")) break;
    if (!inDylibs || !line) continue;
    if (line.startsWith("weak-link ")) {
      line = line.slice("weak-link ".length).trim();
    }
    if (line.startsWith("@rpath/") || line.startsWith("@loader_path/")) {
      result.push(line);
    } else if (line.startsWith("/") && !line.startsWith("/usr/lib/") && !line.startsWith("/System/")) {
      fail(`${basename(executable)} depends on a build path: ${line}`);
    }
  }
  return result;
}

async function checkLayout(root) {
  const entries = readdirSync(root).sort();
  if (!entries.includes("abrys-worker") || !entries.includes("abrys-models")) {
    fail(`the archive has no root-level executables: ${JSON.stringify(entries)}`);
  }

  for (const name of EXECUTABLES) {
    const path = resolve(root, name);
    if (!isFileAt(path)) fail(`${name} is not a file`);
    try {
      accessSync(path, constants.X_OK);
    } catch {
      fail(`${name} is not executable`);
    }
    const archs = (await run(["lipo", "-archs", path], root)).trim();
    if (archs !== "arm64") fail(`${name} has the wrong architecture: ${archs}`);
    const { platform, version, minos } = await buildTarget(path);
    if (platform !== "MACOS") fail(`${name} targets ${platform}, not macOS`);
    if (versionExceedsMinimum(version)) {
      fail(`${name} requires macOS ${minos}; the release supports macOS 14.0`);
    }
  }

  for (const [bundle, resource] of Object.entries(REQUIRED_BUNDLES)) {
    const path = resolve(root, bundle);
    if (!isDirectoryAt(path)) fail(`the ${bundle} resource bundle is missing`);
    if (!isFileAt(resolve(path, resource))) fail(`${bundle} has no ${resource}`);
  }

  for (const entry of entries) {
    const path = resolve(root, entry);
    if (isDirectoryAt(path) && !entry.endsWith(".bundle")) {
      fail(`the archive has a wrapper directory: ${entry}`);
    }
  }

  return entries;
}

async function reportedLibraries(root) {
  const output = await run(
    [
      "xcrun",
      "swift-stdlib-tool",
      "--print",
      "--platform",
      "macosx",
      "--scan-executable",
      resolve(root, "abrys-worker"),
      "--scan-executable",
      resolve(root, "abrys-models"),
    ],
    root,
  );
  const names = new Set();
  for (const line of output.split("\n")) {
    if (line.trim()) names.add(line.trim().split("/").pop());
  }
  return [...names].sort();
}

async function checkDependencies(root) {
  const expected = new Set(await reportedLibraries(root));
  const linked = {};
  for (const name of EXECUTABLES) {
    const entries = await dependencies(resolve(root, name));
    linked[name] = [...new Set(entries.map((entry) => entry.split("/").pop()))].sort();
    for (const entry of linked[name]) expected.add(entry);
    if (entries.some((entry) => entry.startsWith("@rpath/"))) {
      const paths = await rpaths(resolve(root, name));
      if (!paths.includes("@loader_path")) {
        fail(`${name} has an @rpath dependency but no @loader_path rpath`);
      }
    }
  }
  if (expected.size === 0) fail("the executables have no runtime libraries");
  const sortedExpected = [...expected].sort();
  for (const name of sortedExpected) {
    const path = resolve(root, name);
    if (!isFileAt(path)) fail(`the archive has no ${name} for a runtime dependency`);
    await run(["codesign", "--verify", "--strict", path], root);
  }
  return [sortedExpected, linked];
}

async function checkBundledLibrariesLoad(root, libraries) {
  const store = mkdtempSync(resolve(tmpdir(), "abrys-package-store-"));
  const logPath = resolve(tmpdir(), `abrys-dyld-${process.pid}-${Date.now()}.log`);
  const logDescriptor = openSync(logPath, "w");
  let proc = null;
  try {
    const environment = {
      ...process.env,
      DYLD_LIBRARY_PATH: root,
      DYLD_FALLBACK_LIBRARY_PATH: root,
      DYLD_PRINT_LIBRARIES: "1",
    };
    proc = Bun.spawn([resolve(root, "abrys-worker")], {
      cwd: root,
      stdin: "pipe",
      stdout: "pipe",
      stderr: logDescriptor,
      env: environment,
    });
    proc.stdin.write(
      JSON.stringify({
        protocolVersion: 1,
        token: "package-check-token",
        storeRoot: store,
      }) + "\n",
    );
    await proc.stdin.flush();
    await readReadyLine(proc.stdout.getReader(), 10);
    proc.stdin.end();
    const returnCode = await waitWithTimeout(proc, 10);
    if (returnCode === "timeout") {
      fail("the worker did not exit in the dyld check");
    }
    if (returnCode !== 0) {
      fail(`the worker exited with ${returnCode} in the dyld check`);
    }
    closeSync(logDescriptor);
    const loaded = readFileSync(logPath, "utf8");
    for (const name of libraries) {
      const expected = resolve(root, name);
      if (!loaded.includes(expected)) {
        fail(`dyld did not load the bundled ${name}:\n${loaded}`);
      }
    }
    console.log("  bundled libraries loaded: " + libraries.join(", "));
  } finally {
    try {
      closeSync(logDescriptor);
    } catch {}
    if (proc !== null && proc.exitCode === null) {
      proc.kill("SIGKILL");
      await proc.exited;
    }
    unlinkSync(logPath);
    // Match the Python ignore_errors cleanup: a cleanup failure never flips
    // a passing check.
    try {
      rmSync(store, { recursive: true, force: true });
    } catch {}
  }
}

async function checkContracts(root) {
  const nativeScripts = fileURLToPath(new URL(".", import.meta.url));
  const checks = [
    ["worker", resolve(nativeScripts, "check-worker.mjs"), resolve(root, "abrys-worker")],
    ["downloads", resolve(nativeScripts, "check-downloads.mjs"), resolve(root, "abrys-worker")],
    ["models", resolve(nativeScripts, "check-models.mjs"), resolve(root, "abrys-models")],
  ];
  for (const [name, script, binary] of checks) {
    console.log(`  running the ${name} contract check`);
    const output = await run([process.execPath, script, binary], root);
    console.log("  " + output.trim().replace(/\n/g, "\n  "));
  }

  console.log("  running the contract checks with the bundled Swift runtime libraries");
  const withRuntime = {
    ...process.env,
    DYLD_LIBRARY_PATH: root,
    DYLD_FALLBACK_LIBRARY_PATH: root,
  };
  for (const [name, script, binary] of checks) {
    const output = await run([process.execPath, script, binary], root, withRuntime);
    console.log("  " + output.trim().replace(/\n/g, "\n  "));
  }
}

async function check(archiveArgument) {
  const archive = resolve(archiveArgument);
  if (!isFileAt(archive)) fail(`the archive is missing: ${archive}`);
  const name = basename(archive);
  if (!ARCHIVE_NAME.test(name)) {
    fail(`the archive name is not a versioned Apple Silicon name: ${name}`);
  }

  const work = mkdtempSync(resolve(tmpdir(), "abrys-package-check-"));
  try {
    const root = resolve(work);
    await extractArchive(archive, root);
    const entries = await checkLayout(root);
    console.log(`layout: ${entries.join(", ")}`);
    const [libraries, linked] = await checkDependencies(root);
    console.log(`runtime libraries: ${libraries.join(", ")}`);
    await checkBundledLibrariesLoad(root, linked["abrys-worker"]);
    await checkContracts(root);
  } finally {
    // Match the Python ignore_errors cleanup: a cleanup failure never flips
    // a passing check.
    try {
      rmSync(work, { recursive: true, force: true });
    } catch {}
  }

  console.log(`package check passed: ${name}`);
}

const args = process.argv.slice(2);
if (args.includes("--help") || args.includes("-h")) {
  console.log("usage: check-package.mjs <archive>");
  process.exit(0);
}
if (!args[0]) {
  console.error("usage: check-package.mjs <archive>");
  process.exit(2);
}

try {
  await check(args[0]);
} catch (error) {
  if (error instanceof CheckFailure) {
    console.error(error.message);
    process.exit(1);
  }
  throw error;
}
