import { EventEmitter } from "node:events";
import { expect, test } from "bun:test";
import {
  launchWorker,
  WorkerStartError,
  type LaunchWorkerOptions,
  type WorkerInput,
  type WorkerProcess,
  type WorkerStream,
} from "../src/node";

type ExitListener = (code: number | null, signal: NodeJS.Signals | null) => void;

class FakeInput implements WorkerInput {
  written = "";
  endCalls = 0;
  onEnd: (() => void) | null = null;
  private readonly errors = new EventEmitter();

  write(chunk: string): boolean {
    this.written += chunk;
    return true;
  }

  end(): this {
    this.endCalls += 1;
    if (this.endCalls === 1) this.onEnd?.();
    return this;
  }

  on(event: "error", listener: (error: Error) => void): this {
    this.errors.on(event, listener);
    return this;
  }
}

class FakeStream implements WorkerStream {
  private readonly emitter = new EventEmitter();

  on(event: "data", listener: (chunk: Buffer | string) => void): this {
    this.emitter.on(event, listener);
    return this;
  }

  off(event: "data", listener: (chunk: Buffer | string) => void): this {
    this.emitter.off(event, listener);
    return this;
  }

  emit(chunk: Buffer | string): void {
    this.emitter.emit("data", chunk);
  }
}

interface FakeChildOptions {
  exitOnEnd?: boolean;
  exitOnTerm?: boolean;
}

class FakeChild implements WorkerProcess {
  readonly pid = 4242;
  readonly stdin = new FakeInput();
  readonly stdout = new FakeStream();
  readonly stderr = new FakeStream();
  exitCode: number | null = null;
  signalCode: NodeJS.Signals | null = null;
  readonly signals: (NodeJS.Signals | number)[] = [];
  private readonly exits = new EventEmitter();
  private readonly errors = new EventEmitter();
  private readonly options: Required<FakeChildOptions>;

  constructor(options: FakeChildOptions = {}) {
    this.options = { exitOnEnd: true, exitOnTerm: false, ...options };
    this.stdin.onEnd = () => {
      if (this.options.exitOnEnd) this.exit(0);
    };
  }

  on(event: "exit", listener: ExitListener): this;
  on(event: "error", listener: (error: Error) => void): this;
  on(event: "exit" | "error", listener: ExitListener | ((error: Error) => void)): this {
    if (event === "exit") this.exits.on(event, listener as ExitListener);
    else this.errors.on(event, listener as (error: Error) => void);
    return this;
  }

  off(event: "exit", listener: ExitListener): this;
  off(event: "error", listener: (error: Error) => void): this;
  off(event: "exit" | "error", listener: ExitListener | ((error: Error) => void)): this {
    if (event === "exit") this.exits.off(event, listener as ExitListener);
    else this.errors.off(event, listener as (error: Error) => void);
    return this;
  }

  emitError(): void {
    this.errors.emit("error", new Error("spawn failed"));
  }

  kill(signal: NodeJS.Signals | number = "SIGTERM"): boolean {
    this.signals.push(signal);
    if (signal === "SIGKILL" || (signal === "SIGTERM" && this.options.exitOnTerm)) {
      this.exit(null, signal as NodeJS.Signals);
    }
    return true;
  }

  exit(code: number | null, signal: NodeJS.Signals | null = null): void {
    if (this.exitCode !== null || this.signalCode !== null) return;
    this.exitCode = code;
    this.signalCode = signal;
    this.exits.emit("exit", code, signal);
  }

  ready(port = 51234): void {
    this.stdout.emit(`${JSON.stringify({ type: "ready", protocolVersion: 1, port })}\n`);
  }

  handshake(): { protocolVersion: number; token: string; storeRoot: string } {
    const line = this.stdin.written.slice(0, -1);
    expect(line).not.toContain("\n");
    return JSON.parse(line);
  }
}

function healthyFetch() {
  return async (): Promise<Response> => Response.json({ status: "ok", protocolVersion: 1 });
}

function options(
  child: FakeChild,
  fetch: NonNullable<LaunchWorkerOptions["fetch"]> = healthyFetch(),
): LaunchWorkerOptions {
  return {
    executable: "/trusted/abrys-worker",
    storeRoot: "/private/abrys-store",
    startupTimeoutMs: 1_000,
    healthTimeoutMs: 1_000,
    shutdownTimeoutMs: 20,
    spawn: (executable) => {
      expect(executable).toBe("/trusted/abrys-worker");
      return child;
    },
    fetch,
  };
}

async function expectFailure(
  action: Promise<unknown>,
  code: WorkerStartError["code"],
  token: string,
): Promise<WorkerStartError> {
  try {
    await action;
    throw new Error("expected launchWorker to fail");
  } catch (error) {
    expect(error).toBeInstanceOf(WorkerStartError);
    expect(error).toMatchObject({ code });
    expect(error).not.toHaveProperty("cause");
    expect(`${String(error)} ${JSON.stringify(error)} ${(error as Error).stack ?? ""}`)
      .not.toContain(token);
    return error as WorkerStartError;
  }
}

test("sends a random stdin handshake, checks health and closes idempotently", async () => {
  const child = new FakeChild({ exitOnEnd: true });
  let healthURL = "";
  let healthInit: RequestInit | null = null;
  const fetch = async (url: string, init: RequestInit): Promise<Response> => {
    healthURL = url;
    healthInit = init;
    return Response.json({ status: "ok", protocolVersion: 1 });
  };

  const launched = launchWorker(options(child, fetch));
  const handshake = child.handshake();
  expect(handshake.storeRoot).toBe("/private/abrys-store");
  expect(handshake.protocolVersion).toBe(1);
  expect(handshake.token).toMatch(/^[A-Za-z0-9_-]{43}$/u);

  const frame = JSON.stringify({ type: "ready", protocolVersion: 1, port: 51234 });
  child.stdout.emit(frame.slice(0, 8));
  child.stdout.emit(`${frame.slice(8)}\nignored output\n`);

  const worker = await launched;
  expect(worker.port).toBe(51234);
  expect(worker.connection).toEqual({
    port: 51234,
    token: handshake.token,
    fetch: expect.any(Function),
  });
  expect(Object.isFrozen(worker.connection)).toBe(true);

  expect(healthURL).toBe("http://127.0.0.1:51234/management/v1/health");
  expect(healthInit).toMatchObject({
    method: "GET",
    headers: {
      Authorization: `Bearer ${handshake.token}`,
      Accept: "application/json",
    },
    redirect: "error",
    credentials: "omit",
  });
  expect((healthInit?.signal as AbortSignal).aborted).toBe(false);

  const closing = worker.close();
  expect(worker.close()).toBe(closing);
  await closing;
  expect(child.stdin.endCalls).toBe(1);
  expect(child.signals).toEqual([]);
});

test("rejects malformed, oversized or mismatched readiness frames before health", async () => {
  const cases: string[] = [
    "\n",
    "not json\n",
    `${JSON.stringify({ type: "ready", protocolVersion: 2, port: 51234 })}\n`,
    `${JSON.stringify({ type: "ready", protocolVersion: 1, port: 0 })}\n`,
    `${JSON.stringify({ type: "ready", protocolVersion: 1, port: 65536 })}\n`,
    `${JSON.stringify({ type: "ready", protocolVersion: 1, port: 1.5 })}\n`,
    `${JSON.stringify({ type: "ready", protocolVersion: 1, port: "51234" })}\n`,
    `${JSON.stringify({ type: "ready", protocolVersion: 1, port: 51234, extra: true })}\n`,
    "x".repeat(64 * 1024 + 1),
  ];

  for (const frame of cases) {
    const child = new FakeChild();
    let healthCalled = false;
    const launched = launchWorker(options(child, async () => {
      healthCalled = true;
      return Response.json({ status: "ok", protocolVersion: 1 });
    }));
    const { token } = child.handshake();
    child.stdout.emit(frame);

    await expectFailure(launched, "worker_readiness_invalid", token);
    expect(healthCalled).toBe(false);
  }
});

test("does not expose a token echoed in an invalid readiness frame", async () => {
  const child = new FakeChild();
  const launched = launchWorker(options(child));
  const { token } = child.handshake();
  child.stdout.emit(`${JSON.stringify({
    type: "ready",
    protocolVersion: 1,
    port: 51234,
    token,
  })}\n`);

  const error = await expectFailure(launched, "worker_readiness_invalid", token);
  expect(error.exit).toBeNull();
});

test("times out a worker that never writes a readiness frame", async () => {
  const child = new FakeChild({ exitOnEnd: true });
  const launched = launchWorker({ ...options(child), startupTimeoutMs: 10 });
  const { token } = child.handshake();

  const started = Date.now();
  await expectFailure(launched, "worker_start_timeout", token);
  expect(Date.now() - started).toBeLessThan(1_000);
  expect(child.stdin.endCalls).toBe(1);
});

test("reports a spawn error before the readiness frame", async () => {
  const child = new FakeChild();
  const launched = launchWorker(options(child));
  const { token } = child.handshake();
  child.emitError();

  await expectFailure(launched, "worker_spawn_failed", token);
});

test("reports a worker that exits before the readiness frame", async () => {
  const child = new FakeChild();
  const launched = launchWorker(options(child));
  const { token } = child.handshake();
  child.exit(1);

  const error = await expectFailure(launched, "worker_exited", token);
  expect(error.exit).toEqual({ code: 1, signal: null });
  expect(child.signals).toEqual([]);
  expect(child.stdin.endCalls).toBe(0);
});

test("reports a worker that exits during the health check", async () => {
  const child = new FakeChild();
  const launched = launchWorker({
    ...options(child, async () => {
      child.exit(7);
      return new Promise<Response>(() => {});
    }),
    healthTimeoutMs: 20,
  });
  const { token } = child.handshake();
  child.ready();

  const error = await expectFailure(launched, "worker_exited", token);
  expect(error.exit).toEqual({ code: 7, signal: null });
});

test("rejects redirects, errors, invalid health bodies and timeouts without leaking", async () => {
  const cases: Array<{
    fetch: (url: string, init: RequestInit, token: string) => Promise<Response>;
    code: WorkerStartError["code"];
  }> = [
    {
      fetch: async () => Response.redirect("https://example.com/"),
      code: "worker_health_failed",
    },
    {
      fetch: async (_url, _init, token) =>
        Response.json({ error: { message: token } }, { status: 401 }),
      code: "worker_health_failed",
    },
    {
      fetch: async () => Response.json({ status: "ok", protocolVersion: 2 }),
      code: "worker_health_failed",
    },
    {
      fetch: async (_url, _init, token) => {
        throw new Error(token);
      },
      code: "worker_health_failed",
    },
    {
      fetch: (_url, init, token) => new Promise<Response>((_, reject) => {
        init.signal?.addEventListener("abort", () => reject(new Error(token)));
      }),
      code: "worker_health_timeout",
    },
  ];

  for (const current of cases) {
    const child = new FakeChild();
    let token = "";
    const launched = launchWorker({
      ...options(child, async (url, init) => current.fetch(url, init, token)),
      healthTimeoutMs: 10,
    });
    token = child.handshake().token;
    child.ready();

    await expectFailure(launched, current.code, token);
  }
});

test("escalates from stdin close to SIGTERM and SIGKILL with a bounded close", async () => {
  const child = new FakeChild({ exitOnEnd: false, exitOnTerm: false });
  const launched = launchWorker(options(child));
  child.handshake();
  child.ready();
  const worker = await launched;
  const { token } = child.handshake();
  expect(token).toBe(worker.connection.token);

  const started = Date.now();
  await worker.close();
  expect(Date.now() - started).toBeLessThan(1_000);
  expect(child.stdin.endCalls).toBe(1);
  expect(child.signals).toEqual(["SIGTERM", "SIGKILL"]);

  await worker.close();
  expect(child.stdin.endCalls).toBe(1);
  expect(child.signals).toEqual(["SIGTERM", "SIGKILL"]);
});

test("does not signal a worker that already exited", async () => {
  const child = new FakeChild({ exitOnEnd: false });
  const launched = launchWorker(options(child));
  child.handshake();
  child.ready();
  const worker = await launched;
  child.exit(0);

  await worker.close();
  expect(child.stdin.endCalls).toBe(0);
  expect(child.signals).toEqual([]);
});

test("rejects unsafe launch options before spawning", async () => {
  let spawned = false;
  const spawn = (): WorkerProcess => {
    spawned = true;
    return new FakeChild();
  };
  const fetch = healthyFetch();

  await expect(launchWorker({
    executable: "abrys-worker",
    storeRoot: "/private/store",
    spawn,
    fetch,
  })).rejects.toMatchObject({ code: "invalid_options" });
  await expect(launchWorker({
    executable: "/trusted/abrys-worker",
    storeRoot: "private/store",
    spawn,
    fetch,
  })).rejects.toMatchObject({ code: "invalid_options" });
  await expect(launchWorker({
    executable: "/trusted/abrys-worker",
    storeRoot: "/private/store",
    startupTimeoutMs: 0,
    spawn,
    fetch,
  })).rejects.toMatchObject({ code: "invalid_options" });

  expect(spawned).toBe(false);
});
