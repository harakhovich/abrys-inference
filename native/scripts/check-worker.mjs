#!/usr/bin/env bun
/** Offline check for the app-owned worker's startup and management contract. */

import { fileURLToPath } from "node:url";
import { resolve } from "node:path";
import { statSync, rmSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";

const TOKEN = "test-token.AZaz09._~+/-==";

class CheckFailure extends Error {}

function fail(message) {
  throw new CheckFailure(`worker check failed: ${message}`);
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
  const newline = data.indexOf("\n");
  const line = data.slice(0, newline);
  const remainder = data.slice(newline + 1);
  if (remainder) fail("worker wrote more than one ready line");
  let frame;
  try {
    frame = JSON.parse(line);
  } catch {
    fail(`ready frame is not JSON: ${line}`);
  }
  if (line.includes(TOKEN)) fail("the ready frame contains the bearer token");
  return frame;
}

async function request(port, path, token, method = "GET", body = null) {
  const headers = { Accept: "application/json" };
  if (token !== null) headers.Authorization = `Bearer ${token}`;
  let data = null;
  if (body !== null) {
    data = JSON.stringify(body);
    headers["Content-Type"] = "application/json";
  }
  let response;
  try {
    response = await fetch(`http://127.0.0.1:${port}${path}`, {
      headers,
      method,
      body: data,
      signal: AbortSignal.timeout(2000),
    });
  } catch (error) {
    fail(`request to ${method} ${path} failed: ${error}`);
  }
  const rawType = response.headers.get("content-type") ?? "";
  const contentType = rawType.split(";")[0].trim().toLowerCase();
  const bytes = new Uint8Array(await response.arrayBuffer());
  return { status: response.status, contentType, body: bytes };
}

function decode(bytes) {
  return new TextDecoder().decode(bytes);
}

function errorCode(body) {
  let parsed;
  try {
    parsed = JSON.parse(decode(body));
  } catch {
    fail(`response is not an error envelope: ${decode(body)}`);
  }
  try {
    return parsed.error.code;
  } catch {
    fail(`response is not an error envelope: ${decode(body)}`);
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

async function check() {
  const nativeDir = fileURLToPath(new URL("..", import.meta.url));
  const args = process.argv.slice(2);
  if (args.includes("--help") || args.includes("-h")) {
    console.log("usage: check-worker.mjs [binary]");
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

  const storeRoot = mkdtempSync(resolve(tmpdir(), "abrys-worker-check-store-"));
  const proc = Bun.spawn([binary], {
    cwd: nativeDir,
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
  });
  const stdoutReader = proc.stdout.getReader();
  let port = 0;
  try {
    const handshake = {
      protocolVersion: 1,
      token: TOKEN,
      storeRoot,
    };
    proc.stdin.write(JSON.stringify(handshake) + "\n");
    await proc.stdin.flush();

    const ready = await readReadyLine(stdoutReader, 10);
    const readyKeys = new Set(Object.keys(ready));
    if (
      readyKeys.size !== 3 ||
      !readyKeys.has("type") ||
      !readyKeys.has("protocolVersion") ||
      !readyKeys.has("port")
    ) {
      fail(`unexpected ready frame shape: ${JSON.stringify(ready)}`);
    }
    if (ready.type !== "ready" || ready.protocolVersion !== 1) {
      fail(`unexpected ready frame: ${JSON.stringify(ready)}`);
    }
    port = ready.port;
    if (typeof port !== "number" || !Number.isInteger(port) || port < 1 || port > 65535) {
      fail(`invalid ready port: ${port}`);
    }

    const protectedRoutes = [
      ["/management/v1/health", "GET"],
      ["/management/v1/models", "GET"],
      ["/v1/models", "GET"],
      ["/v1/chat/completions", "POST"],
      ["/management/v1/models/qwen3-4b-4bit/download", "POST"],
      ["/management/v1/models/qwen3-4b-4bit/load", "POST"],
      ["/management/v1/models/qwen3-4b-4bit/unload", "POST"],
      ["/management/v1/downloads/nope", "GET"],
      ["/management/v1/downloads/nope", "DELETE"],
      ["/management/v1/models/nope/files", "DELETE"],
    ];
    for (const [path, method] of protectedRoutes) {
      const unauthenticated = await request(port, path, null, method);
      if (unauthenticated.status !== 401) {
        fail(`${method} ${path} without a token returned ${unauthenticated.status}`);
      }
      if (unauthenticated.contentType !== "application/json") {
        fail(`${path} unauthorized response is not JSON`);
      }
      if (
        !deepEqual(JSON.parse(decode(unauthenticated.body)), {
          error: {
            message: "Unauthorized",
            type: "invalid_request_error",
            code: "unauthorized",
          },
        })
      ) {
        fail(`${path} unauthorized body is unexpected`);
      }

      const wrong = await request(port, path, "wrong-token", method);
      if (wrong.status !== 401) {
        fail(`${method} ${path} with a wrong token returned ${wrong.status}`);
      }
    }

    const health = await request(port, "/management/v1/health", TOKEN);
    if (health.status !== 200 || health.contentType !== "application/json") {
      fail(`health returned ${health.status} ${health.contentType}`);
    }
    const healthBody = JSON.parse(decode(health.body));
    if (
      !deepEqual(healthBody, {
        status: "ok",
        protocolVersion: 1,
        workerVersion: "0.1.1",
        hardware: { state: "unknown" },
        inference: { state: "unavailable", reason: "model_not_loaded" },
      })
    ) {
      fail(`unexpected health body: ${JSON.stringify(healthBody)}`);
    }

    const models = await request(port, "/management/v1/models", TOKEN);
    if (models.status !== 200 || models.contentType !== "application/json") {
      fail(`models returned ${models.status} ${models.contentType}`);
    }
    const modelsBody = JSON.parse(decode(models.body));
    const expected = {
      models: [
        {
          id: "qwen3-4b-4bit",
          label: "Qwen3 4B (4-bit)",
          repository: "mlx-community/Qwen3-4B-4bit",
          revision: "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25",
          downloadBytes: 2278969756,
          fit: "unknown",
          contextWindow: 4096,
          maxOutputTokens: 1024,
          diskState: "missing",
          runtimeState: "unloaded",
          download: null,
        },
        {
          id: "qwen3-0-6b-4bit",
          label: "Qwen3 0.6B (4-bit)",
          repository: "mlx-community/Qwen3-0.6B-4bit",
          revision: "73e3e38d981303bc594367cd910ea6eb48349da8",
          downloadBytes: 351383618,
          fit: "unknown",
          contextWindow: 4096,
          maxOutputTokens: 1024,
          diskState: "missing",
          runtimeState: "unloaded",
          download: null,
        },
      ],
    };
    if (!deepEqual(modelsBody, expected)) {
      fail(`unexpected model list: ${JSON.stringify(modelsBody)}`);
    }

    if (decode(models.body).includes(TOKEN)) {
      fail("the model response contains the bearer token");
    }

    const runtimeModels = await request(port, "/v1/models", TOKEN);
    if (runtimeModels.status !== 200 || runtimeModels.contentType !== "application/json") {
      fail(`model list returned ${runtimeModels.status} ${runtimeModels.contentType}`);
    }
    if (!deepEqual(JSON.parse(decode(runtimeModels.body)), { object: "list", data: [] })) {
      fail(`an empty runtime did not list no models: ${decode(runtimeModels.body)}`);
    }

    const load = await request(
      port,
      "/management/v1/models/qwen3-4b-4bit/load",
      TOKEN,
      "POST",
    );
    if (load.status !== 409 || errorCode(load.body) !== "model_not_installed") {
      fail(`loading a missing model returned ${load.status} ${decode(load.body)}`);
    }

    const unload = await request(
      port,
      "/management/v1/models/qwen3-4b-4bit/unload",
      TOKEN,
      "POST",
    );
    if (
      unload.status !== 200 ||
      !deepEqual(JSON.parse(decode(unload.body)), {
        id: "qwen3-4b-4bit",
        runtimeState: "unloaded",
      })
    ) {
      fail(`idempotent unload returned ${unload.status} ${decode(unload.body)}`);
    }

    const chatBody = {
      model: "qwen3-4b-4bit",
      messages: [{ role: "user", content: "Reply with one word." }],
    };
    const chat = await request(port, "/v1/chat/completions", TOKEN, "POST", chatBody);
    if (chat.status !== 409 || chat.contentType !== "application/json") {
      fail(`chat without a loaded model returned ${chat.status} ${chat.contentType}`);
    }
    if (errorCode(chat.body) !== "model_not_loaded") {
      fail(`chat without a loaded model returned the wrong error: ${decode(chat.body)}`);
    }

    const unknownChat = await request(
      port,
      "/v1/chat/completions",
      TOKEN,
      "POST",
      { ...chatBody, model: "nope" },
    );
    if (unknownChat.status !== 404 || errorCode(unknownChat.body) !== "unknown_model") {
      fail(`chat for an unknown model returned ${unknownChat.status} ${decode(unknownChat.body)}`);
    }

    const toolChat = await request(
      port,
      "/v1/chat/completions",
      TOKEN,
      "POST",
      { ...chatBody, tools: [] },
    );
    if (toolChat.status !== 400 || errorCode(toolChat.body) !== "invalid_request") {
      fail(`chat with an unsupported option returned ${toolChat.status} ${decode(toolChat.body)}`);
    }

    const limitChat = await request(
      port,
      "/v1/chat/completions",
      TOKEN,
      "POST",
      { ...chatBody, max_tokens: 8, max_completion_tokens: 8 },
    );
    if (limitChat.status !== 400 || errorCode(limitChat.body) !== "invalid_request") {
      fail(`chat with two token limits returned ${limitChat.status} ${decode(limitChat.body)}`);
    }

    const unknownCases = [
      ["/management/v1/models/nope/download", "POST", "unknown_model"],
      ["/management/v1/models/nope/load", "POST", "unknown_model"],
      ["/management/v1/models/nope/unload", "POST", "unknown_model"],
      ["/management/v1/downloads/nope", "GET", "unknown_job"],
      ["/management/v1/downloads/nope", "DELETE", "unknown_job"],
    ];
    for (const [path, method, code] of unknownCases) {
      const response = await request(port, path, TOKEN, method);
      if (response.status !== 404 || response.contentType !== "application/json") {
        fail(`${method} ${path} returned ${response.status} ${response.contentType}`);
      }
      if (errorCode(response.body) !== code) {
        fail(`${method} ${path} returned the wrong error: ${decode(response.body)}`);
      }
    }

    const removed = await request(
      port,
      "/management/v1/models/qwen3-4b-4bit/files",
      TOKEN,
      "DELETE",
    );
    if (removed.status !== 200 || !deepEqual(JSON.parse(decode(removed.body)), { removed: false })) {
      fail(`idempotent file removal returned ${removed.status} ${decode(removed.body)}`);
    }

    const installedJob = await request(
      port,
      "/management/v1/downloads/installed-qwen3-4b-4bit",
      TOKEN,
    );
    if (installedJob.status !== 404) {
      fail(`an absent installed job returned ${installedJob.status} ${decode(installedJob.body)}`);
    }

    const afterReads = await request(port, "/management/v1/models", TOKEN);
    if (!deepEqual(JSON.parse(decode(afterReads.body)), expected)) {
      fail(`the model list changed after read-only requests: ${decode(afterReads.body)}`);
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
    if (proc.exitCode === null) {
      proc.kill("SIGKILL");
      await proc.exited;
    }
    // Match the Python ignore_errors cleanup: a cleanup failure never flips
    // a passing check.
    try {
      rmSync(storeRoot, { recursive: true, force: true });
    } catch {}
  }

  console.log(`worker check passed: ready on 127.0.0.1:${port}, auth enforced, EOF exits`);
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