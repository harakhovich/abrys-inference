#!/usr/bin/env bun
/** Offline check for explicit download jobs against a local HTTP fixture.
 *
 * The fixture never serves the 2.26 GB weights. It serves config.json slowly for
 * the cancellation check and wrongly for the verification check. Success paths
 * for the full pinned revision are covered by the Swift store and manager tests.
 */

import { fileURLToPath } from "node:url";
import { resolve } from "node:path";
import { statSync, rmSync, readdirSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { createServer } from "node:http";

const TOKEN = "test-token.AZaz09._~+/-==";
const MODEL_ID = "qwen3-4b-4bit";
const TOTAL_BYTES = 2278969756;

class CheckFailure extends Error {}

function fail(message) {
  throw new CheckFailure(`download check failed: ${message}`);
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

const fixture = { mode: "slow", closed: false };

function startFixture() {
  const server = createServer((req, res) => {
    res.on("error", () => {});
    const path = new URL(req.url, "http://127.0.0.1").pathname;
    if (req.method !== "GET" || !path.endsWith("/config.json")) {
      res.writeHead(404, { "Content-Type": "text/html" });
      res.end("error");
      return;
    }
    if (fixture.mode === "slow") {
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
          // The client cancelled the download; the fixture stops serving.
        }
      })();
    } else {
      const body = Buffer.from("wrong");
      res.writeHead(200, {
        "Content-Type": "application/octet-stream",
        "Content-Length": String(body.length),
      });
      res.end(body);
    }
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

async function readReadyLine(reader, timeout) {
  const decoder = new TextDecoder();
  const deadline = performance.now() + timeout * 1000;
  let data = "";
  while (!data.includes("\n")) {
    const remaining = deadline - performance.now();
    if (remaining <= 0) fail("timed out waiting for the ready frame");
    let timer;
    const timeoutPromise = new Promise((resolveTimer) => {
      timer = setTimeout(() => resolveTimer("timeout"), remaining);
    });
    const result = await Promise.race([reader.read(), timeoutPromise]);
    clearTimeout(timer);
    if (result === "timeout") fail("timed out waiting for the ready frame");
    const { value, done } = result;
    if (done) fail("worker exited before writing the ready frame");
    data += decoder.decode(value, { stream: true });
  }
  const line = data.slice(0, data.indexOf("\n"));
  return JSON.parse(line);
}

async function request(port, path, method = "GET") {
  let response;
  try {
    response = await fetch(`http://127.0.0.1:${port}${path}`, {
      headers: {
        Authorization: `Bearer ${TOKEN}`,
        Accept: "application/json",
      },
      method,
      signal: AbortSignal.timeout(3000),
    });
  } catch (error) {
    fail(`request to ${method} ${path} failed: ${error}`);
  }
  const bytes = new Uint8Array(await response.arrayBuffer());
  let body;
  try {
    body = JSON.parse(decode(bytes));
  } catch {
    fail(`response to ${method} ${path} is not JSON: ${decode(bytes)}`);
  }
  return { status: response.status, body };
}

async function terminal(port, jobId, timeout = 10) {
  const deadline = performance.now() + timeout * 1000;
  while (performance.now() < deadline) {
    const { status, body } = await request(port, `/management/v1/downloads/${jobId}`);
    if (status !== 200) fail(`job lookup returned ${status}: ${JSON.stringify(body)}`);
    if (["complete", "cancelled", "failed"].includes(body.state)) return body;
    await sleep(50);
  }
  fail(`job ${jobId} did not finish`);
}

function checkJobShape(job) {
  const keys = new Set(Object.keys(job));
  if (
    keys.size !== 6 ||
    !keys.has("jobId") ||
    !keys.has("modelId") ||
    !keys.has("state") ||
    !keys.has("downloadedBytes") ||
    !keys.has("totalBytes") ||
    !keys.has("error")
  ) {
    fail(`unexpected job shape: ${JSON.stringify(job)}`);
  }
  if (job.modelId !== MODEL_ID || job.totalBytes !== TOTAL_BYTES) {
    fail(`unexpected job identity: ${JSON.stringify(job)}`);
  }
}

function stagingEntries(storeRoot) {
  const modelDir = resolve(storeRoot, "models", MODEL_ID);
  let modelStat;
  try {
    modelStat = statSync(modelDir);
  } catch {
    modelStat = null;
  }
  if (!modelStat || !modelStat.isDirectory()) return [];
  return readdirSync(modelDir);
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

async function check() {
  const nativeDir = fileURLToPath(new URL("..", import.meta.url));
  const args = process.argv.slice(2);
  if (args.includes("--help") || args.includes("-h")) {
    console.log("usage: check-downloads.mjs [binary]");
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
    binary = resolve(probeOut.trim(), "abrys-worker");
  }
  let binaryStat;
  try {
    binaryStat = statSync(binary);
  } catch {
    binaryStat = null;
  }
  if (!binaryStat || !binaryStat.isFile()) fail(`worker binary not found at ${binary}`);

  const server = await startFixture();
  const fixturePort = server.address().port;

  const storeRoot = mkdtempSync(resolve(tmpdir(), "abrys-download-check-"));
  const proc = Bun.spawn([binary], {
    cwd: nativeDir,
    env: {
      ...process.env,
      ABRYS_WORKER_DOWNLOAD_ORIGIN: `http://127.0.0.1:${fixturePort}`,
    },
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
  });
  const stdoutReader = proc.stdout.getReader();
  try {
    proc.stdin.write(
      JSON.stringify({
        protocolVersion: 1,
        token: TOKEN,
        storeRoot,
      }) + "\n",
    );
    await proc.stdin.flush();
    const ready = await readReadyLine(stdoutReader, 10);
    const port = ready.port;

    // Cancellation during the first slow file.
    fixture.mode = "slow";
    const { status, body: first } = await request(
      port,
      `/management/v1/models/${MODEL_ID}/download`,
      "POST",
    );
    if (status !== 202) fail(`download start returned ${status}: ${JSON.stringify(first)}`);
    checkJobShape(first);
    if (!["queued", "downloading"].includes(first.state) || first.error !== null) {
      fail(`unexpected first job: ${JSON.stringify(first)}`);
    }
    const jobId = first.jobId;

    let entry = null;
    {
      const deadline = performance.now() + 5000;
      let reported = false;
      while (performance.now() < deadline) {
        const { body: models } = await request(port, "/management/v1/models");
        entry = models.models[0];
        if (entry.diskState === "downloading" && entry.download.downloadedBytes > 0) {
          reported = true;
          break;
        }
        await sleep(50);
      }
      if (!reported) fail("the download did not report progress");
    }

    const expectedDownload = {
      jobId,
      state: "downloading",
      downloadedBytes: entry.download.downloadedBytes,
      totalBytes: TOTAL_BYTES,
    };
    if (!deepEqual(entry.download, expectedDownload)) {
      fail(`unexpected download summary: ${JSON.stringify(entry.download)}`);
    }

    const { status: cancelStatus, body: accepted } = await request(
      port,
      `/management/v1/downloads/${jobId}`,
      "DELETE",
    );
    if (cancelStatus !== 202 || !["downloading", "queued"].includes(accepted.state)) {
      fail(`cancel request returned ${cancelStatus}: ${JSON.stringify(accepted)}`);
    }
    const cancelled = await terminal(port, jobId);
    if (cancelled.state !== "cancelled" || cancelled.error !== null) {
      fail(`unexpected cancelled job: ${JSON.stringify(cancelled)}`);
    }

    const { body: modelsAfterCancel } = await request(port, "/management/v1/models");
    entry = modelsAfterCancel.models[0];
    if (entry.diskState !== "missing" || entry.download !== null) {
      fail(`cancelled download changed the catalog: ${JSON.stringify(entry)}`);
    }
    if (stagingEntries(storeRoot).length > 0) {
      fail(`cancelled download left staging: ${JSON.stringify(stagingEntries(storeRoot))}`);
    }

    const { status: repeatStatus, body: repeated } = await request(
      port,
      `/management/v1/downloads/${jobId}`,
      "DELETE",
    );
    if (repeatStatus !== 200 || repeated.state !== "cancelled") {
      fail(`terminal cancel returned ${repeatStatus}: ${JSON.stringify(repeated)}`);
    }

    // Verification failure on the first file, before any weights download.
    fixture.mode = "wrong";
    const { status: secondStatus, body: second } = await request(
      port,
      `/management/v1/models/${MODEL_ID}/download`,
      "POST",
    );
    if (secondStatus !== 202) {
      fail(`second download start returned ${secondStatus}: ${JSON.stringify(second)}`);
    }
    checkJobShape(second);
    if (second.jobId === jobId) fail("a retry reused a terminal job id");
    const failed = await terminal(port, second.jobId);
    if (failed.state !== "failed") fail(`unexpected verification job: ${JSON.stringify(failed)}`);
    if (failed.error === null || failed.error.code !== "verification_failed") {
      fail(`unexpected verification error: ${JSON.stringify(failed)}`);
    }

    const { body: modelsAfterFail } = await request(port, "/management/v1/models");
    entry = modelsAfterFail.models[0];
    if (entry.diskState !== "missing" || entry.download !== null) {
      fail(`failed download changed the catalog: ${JSON.stringify(entry)}`);
    }
    if (stagingEntries(storeRoot).length > 0) {
      fail(`failed download left staging: ${JSON.stringify(stagingEntries(storeRoot))}`);
    }

    proc.stdin.end();
    const returnCode = await waitWithTimeout(proc, 5);
    if (returnCode === "timeout") {
      fail("the worker did not exit after stdin closed");
    }
    if (returnCode !== 0) {
      fail(`worker exited with ${returnCode} after stdin closed`);
    }
    const remaining = await readAll(stdoutReader);
    if (remaining.length > 0) {
      fail(`worker wrote unexpected stdout: ${decode(remaining)}`);
    }
    const stderr = decode(await readAll(proc.stderr.getReader()));
    if (stderr.includes(TOKEN)) fail("stderr contains the bearer token");
  } finally {
    fixture.closed = true;
    if (proc.exitCode === null) {
      proc.kill("SIGKILL");
      await proc.exited;
    }
    server.close();
    server.closeAllConnections();
    // Match the Python ignore_errors cleanup: a cleanup failure never flips
    // a passing check.
    try {
      rmSync(storeRoot, { recursive: true, force: true });
    } catch {}
  }

  console.log(
    "download check passed: progress, cancel cleanup, " +
      "verification failure, terminal history",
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