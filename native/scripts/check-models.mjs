#!/usr/bin/env bun
/** Offline check for the one-shot abrys-models command.
 *
 * Covers the socket-free catalog/list path, request validation, progress frames,
 * and SIGINT cancellation with staging cleanup. It never downloads real weights.
 */

import { createHash } from "node:crypto";
import { fileURLToPath } from "node:url";
import { resolve } from "node:path";
import { statSync, rmSync, readdirSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { createServer } from "node:http";

const MODEL_ID = "qwen3-4b-4bit";
const INSTALL_REPO = "mlx-community/Qwen3-0.6B-8bit";
const INSTALL_REVISION = "73e3e38d981303bc594367cd910ea6eb48349da8";
const INSTALL_ID = "mlx-community-qwen3-0-6b-8bit-73e3e38d9813";

const weightsBase = Buffer.from(Array.from({ length: 256 }, (_, index) => index));
const INSTALL_FILES = {
  "config.json": Buffer.from('{"model_type":"qwen3"}\n'),
  "tokenizer.json": Buffer.from('{"version":"fixture"}\n'),
  "tokenizer_config.json": Buffer.from('{"model":"fixture"}\n'),
  "model.safetensors": Buffer.concat([weightsBase, weightsBase, weightsBase, weightsBase]),
};
const INSTALL_WEIGHTS_SHA = createHash("sha256").update(INSTALL_FILES["model.safetensors"]).digest("hex");

class CheckFailure extends Error {}

function fail(message) {
  throw new CheckFailure(`models check failed: ${message}`);
}

function sleep(ms) {
  return new Promise((resolveSleep) => setTimeout(resolveSleep, ms));
}

function deepEqual(left, right) {
  if (left === right) return true;
  if (typeof left !== "object" || typeof right !== "object" || left === null || right === null) {
    return false;
  }
  if (Array.isArray(left) !== Array.isArray(right)) return false;
  const leftKeys = Object.keys(left);
  const rightKeys = Object.keys(right);
  if (leftKeys.length !== rightKeys.length) return false;
  for (const key of leftKeys) {
    if (!Object.hasOwn(right, key)) return false;
    if (!deepEqual(left[key], right[key])) return false;
  }
  return true;
}

function installTree() {
  const tree = [];
  for (const [path, body] of Object.entries(INSTALL_FILES)) {
    const entry = { type: "file", path, size: body.length };
    if (path === "model.safetensors") {
      entry.lfs = {
        oid: INSTALL_WEIGHTS_SHA,
        size: body.length,
        pointerSize: 134,
      };
    }
    tree.push(entry);
  }
  tree.push({ type: "file", path: "README.md", size: 4 });
  return tree;
}

const fixture = { closed: false };

function startFixture() {
  const server = createServer((req, res) => {
    res.on("error", () => {});
    if (req.method !== "GET") {
      res.writeHead(501, { "Content-Type": "text/html" });
      res.end("Unsupported method");
      return;
    }
    const path = new URL(req.url, "http://127.0.0.1").pathname;
    const sendBody = (body) => {
      res.writeHead(200, {
        "Content-Type": "application/octet-stream",
        "Content-Length": String(body.length),
      });
      res.end(body);
    };
    const sendJson = (value) => {
      sendBody(Buffer.from(JSON.stringify(value)));
    };
    const sendSlow = () => {
      res.writeHead(200, {
        "Content-Type": "application/octet-stream",
        "Content-Length": "1000000",
      });
      const chunk = Buffer.alloc(100, "x");
      (async () => {
        try {
          for (let index = 0; index < 10000; index += 1) {
            if (fixture.closed || res.writableEnded || res.destroyed) return;
            const writable = res.write(chunk);
            if (!writable) {
              await new Promise((resolveDrain) => res.once("drain", resolveDrain));
            }
            await sleep(50);
          }
          if (!res.writableEnded) res.end();
        } catch {
          // The helper cancelled the download; the fixture stops serving.
        }
      })();
    };
    if (path === "/api/models") {
      sendJson([
        {
          id: INSTALL_REPO,
          sha: INSTALL_REVISION,
          pipeline_tag: "text-generation",
        },
      ]);
      return;
    }
    if (path === `/api/models/${INSTALL_REPO}/tree/${INSTALL_REVISION}`) {
      sendJson(installTree());
      return;
    }
    const prefix = `/${INSTALL_REPO}/resolve/${INSTALL_REVISION}/`;
    if (path.startsWith(prefix)) {
      const body = INSTALL_FILES[path.slice(prefix.length)];
      if (body !== undefined) {
        sendBody(body);
        return;
      }
    }
    if (path.endsWith("/config.json") && path.toLowerCase().includes(`/${MODEL_ID}/`)) {
      sendSlow();
      return;
    }
    res.writeHead(404, { "Content-Type": "text/html" });
    res.end("error");
  });
  server.on("clientError", () => {});
  return new Promise((resolveServer) => {
    server.listen(0, "127.0.0.1", () => resolveServer(server));
  });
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

function decode(bytes) {
  return new TextDecoder().decode(bytes);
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

async function runOnce(binary, request, env = undefined) {
  const proc = Bun.spawn([binary], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
    ...(env === undefined ? {} : { env }),
  });
  const stdoutPromise = readAll(proc.stdout.getReader());
  const stderrPromise = readAll(proc.stderr.getReader());
  proc.stdin.write(JSON.stringify(request) + "\n");
  proc.stdin.end();
  const code = await waitWithTimeout(proc, 15);
  if (code === "timeout") {
    proc.kill("SIGKILL");
    await proc.exited;
    fail("the helper did not finish within 15 seconds");
  }
  const stdout = decode(await stdoutPromise);
  const stderr = decode(await stderrPromise);
  const frames = [];
  for (const line of stdout.split("\n")) {
    if (!line) continue;
    try {
      frames.push(JSON.parse(line));
    } catch {
      fail(`the helper wrote a frame that is not JSON: ${line}`);
    }
  }
  return { code, frames, stderr };
}

async function collectFrames(reader, sink) {
  const decoder = new TextDecoder();
  let buffer = "";
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    buffer += decoder.decode(value, { stream: true });
    let index;
    while ((index = buffer.indexOf("\n")) !== -1) {
      const line = buffer.slice(0, index).trim();
      buffer = buffer.slice(index + 1);
      if (line) sink.push(JSON.parse(line));
    }
  }
  const tail = buffer.trim();
  if (tail) sink.push(JSON.parse(tail));
}

async function check() {
  const nativeDir = fileURLToPath(new URL("..", import.meta.url));
  const args = process.argv.slice(2);
  if (args.includes("--help") || args.includes("-h")) {
    console.log("usage: check-models.mjs [binary]");
    process.exit(0);
  }
  let binary;
  if (args[0]) {
    binary = resolve(args[0]);
  } else {
    const probe = Bun.spawn(["swift", "build", "--show-bin-path"], {
      cwd: nativeDir,
      stdout: "pipe",
      stderr: "pipe",
    });
    const probeExit = await probe.exited;
    const probeOut = decode(await readAll(probe.stdout.getReader()));
    if (probeExit !== 0) fail(`swift build --show-bin-path returned ${probeExit}`);
    binary = resolve(probeOut.trim(), "abrys-models");
  }
  let binaryStat;
  try {
    binaryStat = statSync(binary);
  } catch {
    binaryStat = null;
  }
  if (!binaryStat || !binaryStat.isFile()) fail(`models binary not found at ${binary}`);

  const storeRoot = mkdtempSync(resolve(tmpdir(), "abrys-models-check-"));
  let server = null;
  let proc = null;
  try {
    // Offline catalog and inventory.
    const catalog = await runOnce(binary, { command: "catalog", storeRoot });
    if (catalog.code !== 0 || catalog.frames.length !== 1) {
      fail(
        `catalog returned ${catalog.code}: ${JSON.stringify(catalog.frames)} ${JSON.stringify(catalog.stderr)}`,
      );
    }
    const frame = catalog.frames[0];
    if (frame.type !== "result" || !Object.hasOwn(frame, "value")) {
      fail(`unexpected catalog frame: ${JSON.stringify(frame)}`);
    }
    const models = frame.value.models;
    if (!Array.isArray(models) || models.length !== 2) {
      fail(`unexpected catalog: ${JSON.stringify(frame)}`);
    }
    const catalogIds = new Set(models.map((model) => model.id));
    if (catalogIds.size !== 2 || !catalogIds.has("qwen3-4b-4bit") || !catalogIds.has("qwen3-0-6b-4bit")) {
      fail(`unexpected catalog IDs: ${JSON.stringify(models)}`);
    }
    if (models.some((model) => model.diskState !== "missing")) {
      fail(`a fresh store is not empty: ${JSON.stringify(models)}`);
    }

    const emptyList = await runOnce(binary, { command: "list", storeRoot });
    if (
      emptyList.code !== 0 ||
      !deepEqual(emptyList.frames, [{ type: "result", value: { models: [] } }])
    ) {
      fail(`unexpected list response: ${emptyList.code} ${JSON.stringify(emptyList.frames)}`);
    }

    // Validation errors are a single error frame and a nonzero exit.
    const relative = await runOnce(binary, { command: "search", storeRoot: "relative" });
    if (
      relative.code !== 2 ||
      relative.frames.length !== 1 ||
      relative.frames[0].code !== "invalid_store_root"
    ) {
      fail(`a relative store root was accepted: ${relative.code} ${JSON.stringify(relative.frames)}`);
    }

    const unknownCommand = await runOnce(binary, { command: "nope", storeRoot });
    if (
      unknownCommand.code !== 2 ||
      unknownCommand.frames.length !== 1 ||
      unknownCommand.frames[0].code !== "invalid_request"
    ) {
      fail(`an unknown command was accepted: ${unknownCommand.code} ${JSON.stringify(unknownCommand.frames)}`);
    }

    const unknownMode = await runOnce(binary, {
      command: "search",
      storeRoot,
      recommendation: "maybe",
    });
    if (
      unknownMode.code !== 2 ||
      unknownMode.frames.length !== 1 ||
      unknownMode.frames[0].code !== "invalid_request"
    ) {
      fail(
        `an unknown recommendation mode was accepted: ${unknownMode.code} ${JSON.stringify(unknownMode.frames)}`,
      );
    }

    server = await startFixture();
    const fixturePort = server.address().port;
    const env = {
      ...process.env,
      ABRYS_WORKER_DOWNLOAD_ORIGIN: `http://127.0.0.1:${fixturePort}`,
    };

    // A complete install of a tiny fixture snapshot, then offline list.
    const install = await runOnce(
      binary,
      {
        command: "install",
        storeRoot,
        repository: INSTALL_REPO,
        revision: INSTALL_REVISION,
      },
      env,
    );
    if (install.code !== 0 || install.frames.length === 0) {
      fail(`install returned ${install.code}: ${JSON.stringify(install.frames)} ${JSON.stringify(install.stderr)}`);
    }
    if (install.frames.slice(0, -1).some((installed) => installed.type !== "progress")) {
      fail(`install emitted an unexpected frame: ${JSON.stringify(install.frames)}`);
    }
    const installFrame = install.frames[install.frames.length - 1];
    if (installFrame.type !== "result") {
      fail(`install did not end with a result: ${JSON.stringify(install.frames)}`);
    }
    const installed = installFrame.value;
    if (installed.state !== "complete" || installed.error !== null) {
      fail(`unexpected install result: ${JSON.stringify(installed)}`);
    }
    if (installed.modelId !== INSTALL_ID) {
      fail(`unexpected installed model ID: ${JSON.stringify(installed)}`);
    }
    const metadata = resolve(storeRoot, "metadata", `${INSTALL_ID}.json`);
    const revisionDir = resolve(storeRoot, "models", INSTALL_ID, INSTALL_REVISION);
    let metadataStat;
    let revisionStat;
    try {
      metadataStat = statSync(metadata);
    } catch {
      metadataStat = null;
    }
    try {
      revisionStat = statSync(revisionDir);
    } catch {
      revisionStat = null;
    }
    if (!metadataStat || !metadataStat.isFile() || !revisionStat || !revisionStat.isDirectory()) {
      fail("the install did not publish metadata and files");
    }

    const listed = await runOnce(binary, { command: "list", storeRoot });
    if (listed.code !== 0 || listed.frames.length !== 1) {
      fail(`offline list returned ${listed.code}: ${JSON.stringify(listed.frames)} ${JSON.stringify(listed.stderr)}`);
    }
    const listedModels = listed.frames[0].value.models;
    if (!deepEqual(listedModels.map((model) => model.id), [INSTALL_ID])) {
      fail(`the dynamic install was not listed offline: ${JSON.stringify(listedModels)}`);
    }
    if (listedModels[0].diskState !== "installed") {
      fail(`the dynamic install is not installed: ${JSON.stringify(listedModels)}`);
    }

    // Cancellation during the first slow pinned file.
    proc = Bun.spawn([binary], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env,
    });
    const frames = [];
    const collectPromise = collectFrames(proc.stdout.getReader(), frames).catch(() => {});
    const stderrPromise = readAll(proc.stderr.getReader());
    proc.stdin.write(
      JSON.stringify({ command: "download", storeRoot, modelId: MODEL_ID }) + "\n",
    );
    proc.stdin.end();

    let reported = false;
    {
      const deadline = performance.now() + 10000;
      while (performance.now() < deadline) {
        if (
          frames.some(
            (reportedFrame) =>
              reportedFrame.type === "progress" &&
              reportedFrame.value !== undefined &&
              reportedFrame.value.state === "downloading",
          )
        ) {
          reported = true;
          break;
        }
        await sleep(50);
      }
      if (!reported) fail(`the helper did not report download progress: ${JSON.stringify(frames)}`);
    }

    const modelDir = resolve(storeRoot, "models", MODEL_ID);
    const stagingNames = () => {
      let modelStat;
      try {
        modelStat = statSync(modelDir);
      } catch {
        modelStat = null;
      }
      if (!modelStat || !modelStat.isDirectory()) return [];
      return readdirSync(modelDir).filter((name) => name.startsWith(".staging-"));
    };
    let staging = stagingNames();
    if (staging.length === 0) fail("the active helper has no staging directory");
    const disturbed = await runOnce(binary, { command: "list", storeRoot });
    const allStagingDirs = staging.every((name) => {
      try {
        return statSync(resolve(modelDir, name)).isDirectory();
      } catch {
        return false;
      }
    });
    if (disturbed.code !== 0 || !allStagingDirs) fail("listing disturbed the active install");
    const rejected = await runOnce(
      binary,
      { command: "download", storeRoot, modelId: MODEL_ID },
      env,
    );
    if (
      rejected.code === 0 ||
      rejected.frames.length !== 1 ||
      rejected.frames[0].code !== "busy"
    ) {
      fail(
        `the concurrent install was not rejected: ${rejected.code} ${JSON.stringify(rejected.frames)}`,
      );
    }

    proc.kill("SIGINT");
    const returnCode = await waitWithTimeout(proc, 15);
    await Promise.race([collectPromise, sleep(2000)]);
    if (returnCode === "timeout") {
      proc.kill("SIGTERM");
      await proc.exited;
      fail(`an interrupted helper did not exit: ${JSON.stringify(frames)}`);
    }
    if (returnCode !== 130) {
      fail(`an interrupted helper exited with ${returnCode}: ${JSON.stringify(frames)}`);
    }
    if (frames.length === 0 || frames[frames.length - 1].type !== "result") {
      fail(`the helper did not end with a result frame: ${JSON.stringify(frames)}`);
    }
    const terminal = frames[frames.length - 1].value;
    if (terminal.state !== "cancelled" || terminal.error !== null) {
      fail(`unexpected cancelled job: ${JSON.stringify(terminal)}`);
    }
    staging = stagingNames();
    if (staging.length > 0) fail(`an interrupted helper left staging: ${JSON.stringify(staging)}`);
    const stderr = decode(await stderrPromise);
    if (stderr.toLowerCase().includes("fatal error")) fail(`the helper crashed: ${stderr}`);
  } finally {
    fixture.closed = true;
    if (proc !== null && proc.exitCode === null) {
      proc.kill("SIGTERM");
      await waitWithTimeout(proc, 15);
    }
    if (server !== null) {
      server.close();
      server.closeAllConnections();
    }
    // Match the Python ignore_errors cleanup: a cleanup failure never flips
    // a passing check.
    try {
      rmSync(storeRoot, { recursive: true, force: true });
    } catch {}
  }

  console.log(
    "models check passed: offline catalog/list, validation frames, " +
      "progress frames, concurrent install protection, SIGINT cancellation, staging cleanup",
  );
}

try {
  await check();
} catch (error) {
  if (error instanceof CheckFailure) {
    console.error(error.message);
    process.exit(1);
  }
  throw error;
}