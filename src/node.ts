import { spawn as spawnProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { isAbsolute } from "node:path";
import type { ManagementOptions } from "./client.js";

export { createModelClient, ModelCommandError, type ModelCommandOptions, type ModelInstallOptions } from "./node-models.js";

/** The worker startup protocol version. */
const protocolVersion = 1;

/** The worker writes one small JSON line before it accepts requests. */
const maximumReadyBytes = 64 * 1024;

const defaultStartupTimeoutMs = 10_000;
const defaultHealthTimeoutMs = 5_000;
const defaultShutdownTimeoutMs = 2_000;

export type WorkerStartErrorCode =
  | "invalid_options"
  | "worker_spawn_failed"
  | "worker_start_timeout"
  | "worker_exited"
  | "worker_readiness_invalid"
  | "worker_health_timeout"
  | "worker_health_failed";

const errorMessages: Record<WorkerStartErrorCode, string> = {
  invalid_options: "The worker launch options are invalid.",
  worker_spawn_failed: "The worker process could not be started.",
  worker_start_timeout: "The worker did not become ready before the startup timeout.",
  worker_exited: "The worker exited before it became ready.",
  worker_readiness_invalid: "The worker readiness frame is invalid.",
  worker_health_timeout: "The worker did not answer the health check in time.",
  worker_health_failed: "The worker health check failed.",
};

/** A startup failure. Messages and fields never contain the bearer token. */
export class WorkerStartError extends Error {
  constructor(
    readonly code: WorkerStartErrorCode,
    readonly exit: { code: number | null; signal: NodeJS.Signals | null } | null = null,
  ) {
    super(errorMessages[code]);
    this.name = "WorkerStartError";
  }
}

/** The minimum child-process surface the launcher needs. */
export interface WorkerProcess {
  readonly pid?: number;
  stdin: WorkerInput | null;
  stdout: WorkerStream | null;
  stderr: WorkerStream | null;
  readonly exitCode: number | null;
  readonly signalCode?: NodeJS.Signals | null;
  on(event: "exit", listener: (code: number | null, signal: NodeJS.Signals | null) => void): unknown;
  off(event: "exit", listener: (code: number | null, signal: NodeJS.Signals | null) => void): unknown;
  on(event: "error", listener: (error: Error) => void): unknown;
  off(event: "error", listener: (error: Error) => void): unknown;
  kill(signal?: NodeJS.Signals | number): boolean;
}

export interface WorkerStream {
  on(event: "data", listener: (chunk: Buffer | string) => void): unknown;
  off(event: "data", listener: (chunk: Buffer | string) => void): unknown;
}

export interface WorkerInput {
  write(chunk: string): unknown;
  end(): unknown;
  on(event: "error", listener: (error: Error) => void): unknown;
}

export interface LaunchWorkerOptions {
  /** Absolute path to the trusted worker executable. It is started without a shell. */
  executable: string;
  /** Absolute, private directory for the worker model store. */
  storeRoot: string;
  /** Time to wait for the readiness frame. Defaults to 10 seconds. */
  startupTimeoutMs?: number;
  /** Time to wait for the authenticated health response. Defaults to 5 seconds. */
  healthTimeoutMs?: number;
  /** Grace period for each shutdown stage. Defaults to 2 seconds. */
  shutdownTimeoutMs?: number;
  /** Override for tests and alternate hosts. Defaults to `node:child_process.spawn`. */
  spawn?: (executable: string) => WorkerProcess;
  /** Override for tests. Defaults to the global `fetch`. */
  fetch?: (url: string, init: RequestInit) => Promise<Response>;
}

/** A running worker and its per-launch connection. */
export interface WorkerHandle {
  readonly port: number;
  readonly connection: Readonly<ManagementOptions>;
  /** Stops the worker. Safe to call more than once. */
  close(): Promise<void>;
}

function invalidOptions(): WorkerStartError {
  return new WorkerStartError("invalid_options");
}

function requireAbsolutePath(value: string): void {
  if (typeof value !== "string" || !isAbsolute(value) || value.includes("\0")) {
    throw invalidOptions();
  }
}

function requireTimeout(value: number | undefined, fallback: number): number {
  if (value === undefined) return fallback;
  if (!Number.isSafeInteger(value) || value < 1) throw invalidOptions();
  return value;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function defaultSpawn(executable: string): WorkerProcess {
  return spawnProcess(executable, [], {
    shell: false,
    stdio: ["pipe", "pipe", "pipe"],
    windowsHide: true,
  }) as WorkerProcess;
}

function hasExited(child: WorkerProcess): boolean {
  return child.exitCode !== null || child.signalCode != null;
}

function exitDetails(child: WorkerProcess): { code: number | null; signal: NodeJS.Signals | null } {
  return { code: child.exitCode, signal: child.signalCode ?? null };
}

/** Parse exactly one readiness frame. Extra fields are rejected like the native check. */
function parseReadyFrame(line: string): number | null {
  if (line.length === 0) return null;

  let frame: unknown;
  try {
    frame = JSON.parse(line);
  } catch {
    return null;
  }
  if (!isRecord(frame)) return null;

  const keys = Object.keys(frame).sort();
  if (keys.length !== 3 || keys[0] !== "port" || keys[1] !== "protocolVersion" || keys[2] !== "type") {
    return null;
  }
  if (frame.type !== "ready" || frame.protocolVersion !== protocolVersion) return null;

  const { port } = frame;
  if (typeof port !== "number" || !Number.isInteger(port) || port < 1 || port > 65535) {
    return null;
  }
  return port;
}

function waitForReady(child: WorkerProcess, timeoutMs: number): Promise<number> {
  return new Promise((resolve, reject) => {
    let buffer = Buffer.alloc(0);
    let settled = false;

    const finish = (result: number | WorkerStartError): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      child.stdout?.off("data", onData);
      child.off("exit", onExit);
      child.off("error", onError);
      if (typeof result === "number") resolve(result);
      else reject(result);
    };

    const onData = (chunk: Buffer | string): void => {
      const piece = typeof chunk === "string" ? Buffer.from(chunk) : chunk;
      if (buffer.length + piece.length > maximumReadyBytes) {
        finish(new WorkerStartError("worker_readiness_invalid"));
        return;
      }
      buffer = Buffer.concat([buffer, piece]);
      const newline = buffer.indexOf(0x0a);
      if (newline < 0) return;

      const line = buffer.subarray(0, newline).toString("utf8").replace(/\r$/u, "");
      const port = parseReadyFrame(line);
      finish(port ?? new WorkerStartError("worker_readiness_invalid"));
    };

    const onExit = (code: number | null, signal: NodeJS.Signals | null): void => {
      finish(new WorkerStartError("worker_exited", { code, signal }));
    };

    const onError = (): void => {
      finish(new WorkerStartError("worker_spawn_failed"));
    };

    const timer = setTimeout(() => {
      finish(new WorkerStartError("worker_start_timeout"));
    }, timeoutMs);

    child.stdout?.on("data", onData);
    child.on("exit", onExit);
    child.on("error", onError);
  });
}

async function checkHealth(
  port: number,
  token: string,
  fetchImpl: (url: string, init: RequestInit) => Promise<Response>,
  timeoutMs: number,
): Promise<void> {
  const controller = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;

  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => {
      controller.abort();
      reject(new WorkerStartError("worker_health_timeout"));
    }, timeoutMs);
  });

  const health = (async (): Promise<void> => {
    const response = await fetchImpl(`http://127.0.0.1:${port}/management/v1/health`, {
      method: "GET",
      headers: { Authorization: `Bearer ${token}`, Accept: "application/json" },
      redirect: "error",
      credentials: "omit",
      signal: controller.signal,
    });

    if (response.redirected || (response.status >= 300 && response.status < 400) || !response.ok) {
      throw new WorkerStartError("worker_health_failed");
    }

    let body: unknown;
    try {
      body = await response.json();
    } catch {
      throw new WorkerStartError(controller.signal.aborted ? "worker_health_timeout" : "worker_health_failed");
    }
    if (!isRecord(body) || body.status !== "ok" || body.protocolVersion !== protocolVersion) {
      throw new WorkerStartError("worker_health_failed");
    }
  })();

  try {
    await Promise.race([health, timeout]);
  } catch (error) {
    if (error instanceof WorkerStartError) throw error;
    throw new WorkerStartError(controller.signal.aborted ? "worker_health_timeout" : "worker_health_failed");
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

function endInput(child: WorkerProcess): void {
  try {
    child.stdin?.end();
  } catch {
    // The child may already be gone. Shutdown continues with escalation.
  }
}

function waitForExit(child: WorkerProcess, timeoutMs: number): Promise<boolean> {
  if (hasExited(child)) return Promise.resolve(true);

  return new Promise((resolve) => {
    let settled = false;
    const finish = (exited: boolean): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      child.off("exit", onExit);
      resolve(exited);
    };
    const onExit = (): void => finish(true);
    const timer = setTimeout(() => finish(false), timeoutMs);

    child.on("exit", onExit);
    if (hasExited(child)) finish(true);
  });
}

/**
 * Close stdin, then escalate to SIGTERM and SIGKILL. Each stage is bounded.
 * This function never rejects.
 */
async function stopChild(child: WorkerProcess, graceMs: number): Promise<void> {
  if (hasExited(child)) return;

  endInput(child);
  if (await waitForExit(child, graceMs)) return;

  try {
    child.kill("SIGTERM");
  } catch {
    // Continue to the final escalation.
  }
  if (await waitForExit(child, graceMs)) return;

  try {
    child.kill("SIGKILL");
  } catch {
    // The process may have exited between the check and the signal.
  }
  await waitForExit(child, graceMs);
}

/**
 * Start the trusted worker executable and return its authenticated loopback
 * connection. The bearer token is random per launch, written only to stdin,
 * and never included in errors or logs. This function does not retry.
 */
export async function launchWorker(options: LaunchWorkerOptions): Promise<WorkerHandle> {
  if (!isRecord(options)) throw invalidOptions();

  const { executable, storeRoot } = options;
  requireAbsolutePath(executable);
  requireAbsolutePath(storeRoot);

  const startupTimeoutMs = requireTimeout(options.startupTimeoutMs, defaultStartupTimeoutMs);
  const healthTimeoutMs = requireTimeout(options.healthTimeoutMs, defaultHealthTimeoutMs);
  const shutdownTimeoutMs = requireTimeout(options.shutdownTimeoutMs, defaultShutdownTimeoutMs);

  if (options.spawn !== undefined && typeof options.spawn !== "function") throw invalidOptions();
  if (options.fetch !== undefined && typeof options.fetch !== "function") throw invalidOptions();

  const fetchImpl = options.fetch ?? globalThis.fetch;
  if (typeof fetchImpl !== "function") throw invalidOptions();

  const token = randomBytes(32).toString("base64url");
  const spawnWorker = options.spawn ?? defaultSpawn;

  let child: WorkerProcess;
  try {
    child = spawnWorker(executable);
  } catch {
    throw new WorkerStartError("worker_spawn_failed");
  }

  child.stderr?.on("data", () => {});
  child.stdin?.on("error", () => {});
  // A spawn error can arrive before the first readiness chunk. Keep a
  // permanent listener so a late error does not crash the host.
  child.on("error", () => {});

  try {
    if (!child.stdin || !child.stdout) throw new WorkerStartError("worker_spawn_failed");

    child.stdin.write(
      `${JSON.stringify({ protocolVersion, token, storeRoot })}\n`,
    );

    const port = await waitForReady(child, startupTimeoutMs);
    await checkHealth(port, token, fetchImpl, healthTimeoutMs);

    // The worker has no further stdout protocol. Drain extra output so it
    // cannot fill the pipe and block the worker.
    child.stdout.on("data", () => {});

    let closePromise: Promise<void> | null = null;
    const connection: Readonly<ManagementOptions> = Object.freeze({
      port,
      token,
      fetch: (url: string, init: RequestInit) => fetchImpl(url, init),
    });

    return {
      port,
      connection,
      close(): Promise<void> {
        closePromise ??= stopChild(child, shutdownTimeoutMs);
        return closePromise;
      },
    };
  } catch (error) {
    const exited = hasExited(child);
    const details = exitDetails(child);
    await stopChild(child, shutdownTimeoutMs);

    if (error instanceof WorkerStartError) {
      if ((error.code === "worker_health_failed" || error.code === "worker_health_timeout") && exited) {
        throw new WorkerStartError("worker_exited", details);
      }
      throw error;
    }
    // A stream write can fail if the child exits at once. Do not retain it:
    // transport errors are host-specific and must not carry the token.
    throw new WorkerStartError("worker_spawn_failed");
  }
}
