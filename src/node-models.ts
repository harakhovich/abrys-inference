import { spawn } from "node:child_process";
import { isAbsolute } from "node:path";
import {
  isDownloadJob, isListModelsResponse, isSearchResponse,
  type DownloadJob, type HubModelRevision, type ModelSearch, type RecommendationMode,
} from "./client.js";

export interface ModelCommandOptions {
  signal?: AbortSignal;
}

export interface ModelInstallOptions extends ModelCommandOptions {
  onProgress?: (job: DownloadJob) => void;
}

export class ModelCommandError extends Error {
  constructor(readonly code: string, message: string) {
    super(message);
    this.name = "ModelCommandError";
  }
}

const maximumFrameBytes = 1024 * 1024;

function invalidFrame(): ModelCommandError {
  return new ModelCommandError("invalid_response", "The model command returned an invalid response.");
}

function parseFrame(line: Buffer): Record<string, unknown> {
  let frame: unknown;
  try {
    frame = JSON.parse(line.toString("utf8"));
  } catch {
    throw invalidFrame();
  }
  if (typeof frame !== "object" || frame === null || Array.isArray(frame)) throw invalidFrame();
  return frame as Record<string, unknown>;
}

export function createModelClient({ executable, storeRoot }: { executable: string; storeRoot: string }) {
  if ([executable, storeRoot].some((path) => !isAbsolute(path) || path.includes("\0"))) {
    throw new ModelCommandError("invalid_options", "Use absolute paths for the model command and store.");
  }

  async function run<T>(
    request: object,
    accepts: (value: unknown) => value is T,
    { signal, onProgress }: ModelInstallOptions = {},
  ): Promise<T> {
    const aborted = () => new ModelCommandError("aborted", "The model command was cancelled.");
    if (signal?.aborted) throw aborted();
    const child = spawn(executable, [], { shell: false, stdio: ["pipe", "pipe", "ignore"] });
    const exit = new Promise<number | null>((resolve) => {
      child.once("close", resolve);
      child.on("error", () => resolve(null));
    });
    child.stdin.on("error", () => {});
    let killTimer: ReturnType<typeof setTimeout> | undefined;
    function stop() {
      if (killTimer !== undefined || child.exitCode !== null || child.signalCode !== null) return;
      child.kill("SIGTERM");
      killTimer = setTimeout(() => child.kill("SIGKILL"), 3_000);
      killTimer.unref();
    }

    signal?.addEventListener("abort", stop, { once: true });
    try {
      child.stdin.end(JSON.stringify({ ...request, storeRoot }) + "\n");
      let partial = Buffer.alloc(0);
      let terminal: Record<string, unknown> | undefined;
      for await (const chunk of child.stdout as AsyncIterable<Buffer>) {
        let start = 0;
        while (start < chunk.length) {
          const newline = chunk.indexOf(10, start);
          const end = newline === -1 ? chunk.length : newline;
          const fragment = chunk.subarray(start, end);
          if (partial.length + fragment.length > maximumFrameBytes) throw invalidFrame();
          partial = Buffer.concat([partial, fragment]);
          if (newline === -1) break;
          if (terminal) throw invalidFrame();
          const frame = parseFrame(partial);
          partial = Buffer.alloc(0);
          start = newline + 1;
          if (frame.type === "progress" && isDownloadJob(frame.value)) {
            onProgress?.(frame.value);
          } else if (frame.type === "result" || frame.type === "error") {
            terminal = frame;
          } else {
            throw invalidFrame();
          }
        }
      }
      const status = await exit;
      if (signal?.aborted) throw aborted();
      if (partial.length !== 0) throw invalidFrame();
      if (terminal?.type === "error" && typeof terminal.code === "string" && typeof terminal.message === "string") {
        throw new ModelCommandError(terminal.code, terminal.message);
      }
      if (status !== 0) throw new ModelCommandError("command_failed", "The model command could not complete.");
      if (terminal?.type !== "result" || !accepts(terminal.value)) throw invalidFrame();
      return terminal.value;
    } catch (error) {
      stop();
      await exit;
      if (signal?.aborted) throw aborted();
      throw error;
    } finally {
      signal?.removeEventListener("abort", stop);
      if (killTimer !== undefined) clearTimeout(killTimer);
    }
  }

  async function install(request: object, options?: ModelInstallOptions): Promise<DownloadJob> {
    const job = await run(request, isDownloadJob, options);
    if (job.state === "complete") return job;
    if (job.error) throw new ModelCommandError(job.error.code, job.error.message);
    if (job.state === "cancelled") throw new ModelCommandError("aborted", "The installation was cancelled.");
    throw invalidFrame();
  }

  return {
    search: (
      { query, quantization, maxDownloadBytes, recommendation }: Partial<ModelSearch> & {
        recommendation?: RecommendationMode;
      } = {},
      options?: ModelCommandOptions,
    ) => run({ command: "search", query, quantization, maxDownloadBytes, recommendation }, isSearchResponse, options),
    install: ({ repository, revision }: HubModelRevision, options?: ModelInstallOptions) =>
      install({ command: "install", repository, revision }, options),
    list: (options?: ModelCommandOptions) => run({ command: "list" }, isListModelsResponse, options),
    catalog: (options?: ModelCommandOptions) => run({ command: "catalog" }, isListModelsResponse, options),
    download: (modelId: string, options?: ModelInstallOptions) =>
      install({ command: "download", modelId }, options),
    remove: (modelId: string, options?: ModelCommandOptions) =>
      run({ command: "remove", modelId }, isRemoveFilesResponse, options),
  };
}

function isRemoveFilesResponse(value: unknown): value is { removed: boolean } {
  return typeof value === "object" && value !== null && !Array.isArray(value) &&
    typeof (value as { removed?: unknown }).removed === "boolean";
}
