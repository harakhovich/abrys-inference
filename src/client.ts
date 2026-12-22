const downloadStates = ["queued", "downloading", "verifying", "complete", "cancelled", "failed"] as const;

export interface DownloadProgress {
  jobId: string;
  state: (typeof downloadStates)[number];
  downloadedBytes: number;
  totalBytes: number;
}

export interface DownloadJob extends DownloadProgress {
  modelId: string;
  error: { code: string; message: string } | null;
}

export interface ModelStatus {
  id: string;
  label: string;
  /** Stable install identity: repository and exact revision. */
  repository: string;
  revision: string;
  downloadBytes: number;
  fit: "unknown";
  contextWindow: number;
  maxOutputTokens: number;
  diskState: "missing" | "downloading" | "installed" | "invalid";
  runtimeState: "unloaded" | "loading" | "ready" | "generating" | "unloading";
  download: DownloadProgress | null;
}

export interface ListModelsResponse {
  models: ModelStatus[];
}

export interface HubModelRevision {
  repository: string;
  revision: string;
}

export interface HubModel extends HubModelRevision {
  label: string;
  downloadBytes: number | null;
  fit?: "estimated_fit";
  estimatedRuntimeBytes?: number;
}

export interface ModelSearchResponse {
  models: HubModel[];
  recommendation?: {
    mode: "automatic";
    estimated: boolean;
    basis: string;
    physicalMemoryBytes: number;
    metalRecommendedWorkingSetBytes?: number;
    availableDiskBytes?: number;
    memoryBudgetBytes: number;
    includedCandidates: number;
    excludedCandidates: number;
  };
}

export interface ModelSearch {
  query: string;
  quantization?: string;
  maxDownloadBytes?: number;
}

export type RecommendationMode = "automatic" | "custom" | "off";

export interface ChatMessage {
  role: "system" | "user" | "assistant";
  content: string;
}

export interface ModelRuntimeResponse<State extends "ready" | "unloaded"> {
  id: string;
  runtimeState: State;
}

export interface ManagementOptions {
  port: number;
  token: string;
  fetch: (url: string, init: RequestInit) => Promise<Response>;
  signal?: AbortSignal;
}

export type ListModelsOptions = ManagementOptions;

export type ManagementErrorCode =
  | "invalid_connection"
  | "invalid_id"
  | "aborted"
  | "transport"
  | "redirect"
  | "http"
  | "invalid_response";

const errorMessages: Record<ManagementErrorCode, string> = {
  invalid_connection: "A valid worker port and bearer token are required.",
  invalid_id: "A valid model or download ID is required.",
  aborted: "The worker request was aborted.",
  transport: "The worker request failed.",
  redirect: "The worker returned a redirect.",
  http: "The worker returned an HTTP error.",
  invalid_response: "The worker returned an invalid response.",
};

export class ManagementError extends Error {
  constructor(
    readonly code: ManagementErrorCode,
    readonly status?: number,
    readonly workerCode?: string,
  ) {
    super(errorMessages[code]);
    this.name = "ManagementError";
  }
}

function isValidConnection(port: number, token: string): boolean {
  return (
    Number.isInteger(port) &&
    port >= 1 &&
    port <= 65535 &&
    typeof token === "string" &&
    /^[A-Za-z0-9._~+/-]+=*$/u.test(token)
  );
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isNonemptyString(value: unknown): value is string {
  return typeof value === "string" && value.trim().length > 0;
}

function isIntegerAtLeast(value: unknown, minimum: number): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= minimum;
}

function isID(value: unknown): value is string {
  return typeof value === "string" && /^[A-Za-z0-9_-]{1,128}$/u.test(value);
}

function requireID(value: string): string {
  if (!isID(value)) throw new ManagementError("invalid_id");
  return value;
}

function isDownloadProgress(value: unknown): value is DownloadProgress {
  return isRecord(value) &&
    isID(value.jobId) &&
    downloadStates.some((state) => state === value.state) &&
    isIntegerAtLeast(value.downloadedBytes, 0) &&
    isIntegerAtLeast(value.totalBytes, value.downloadedBytes);
}

/** @internal Shared by the HTTP and native command adapters. */
export function isDownloadJob(value: unknown): value is DownloadJob {
  if (!isRecord(value)) return false;
  const { modelId, error } = value;
  return isDownloadProgress(value) && isID(modelId) &&
    (error === null || (isRecord(error) && isID(error.code) && isNonemptyString(error.message)));
}

function isModelStatus(value: unknown): value is ModelStatus {
  if (!isRecord(value)) return false;

  const { diskState, runtimeState } = value;
  return (
    isNonemptyString(value.id) &&
    isNonemptyString(value.label) &&
    isNonemptyString(value.repository) &&
    isNonemptyString(value.revision) &&
    isIntegerAtLeast(value.downloadBytes, 0) &&
    value.fit === "unknown" &&
    isIntegerAtLeast(value.contextWindow, 1) &&
    isIntegerAtLeast(value.maxOutputTokens, 1) &&
    (diskState === "missing" ||
      diskState === "downloading" ||
      diskState === "installed" ||
      diskState === "invalid") &&
    (runtimeState === "unloaded" ||
      runtimeState === "loading" ||
      runtimeState === "ready" ||
      runtimeState === "generating" ||
      runtimeState === "unloading") &&
    (value.download === null || isDownloadProgress(value.download))
  );
}

/** @internal Shared by the HTTP and native command adapters. */
export function isListModelsResponse(value: unknown): value is ListModelsResponse {
  return isRecord(value) && Array.isArray(value.models) && value.models.every(isModelStatus);
}

/** @internal Shared by the HTTP and native command adapters. */
export function isSearchResponse(value: unknown): value is ModelSearchResponse {
  if (!isRecord(value) || !Array.isArray(value.models) || !value.models.every(
    (model: unknown) => isRecord(model) &&
      isNonemptyString(model.repository) && isNonemptyString(model.revision) &&
      isNonemptyString(model.label) &&
      (model.downloadBytes === null || isIntegerAtLeast(model.downloadBytes, 1)) &&
      (model.fit === undefined || model.fit === "estimated_fit") &&
      (model.estimatedRuntimeBytes === undefined || isIntegerAtLeast(model.estimatedRuntimeBytes, 1)),
  )) return false;
  const info = value.recommendation;
  return info === undefined || (
    isRecord(info) && info.mode === "automatic" && typeof info.estimated === "boolean" &&
    isNonemptyString(info.basis) && isIntegerAtLeast(info.physicalMemoryBytes, 0) &&
    (info.metalRecommendedWorkingSetBytes === undefined || isIntegerAtLeast(info.metalRecommendedWorkingSetBytes, 0)) &&
    (info.availableDiskBytes === undefined || isIntegerAtLeast(info.availableDiskBytes, 0)) &&
    isIntegerAtLeast(info.memoryBudgetBytes, 0) &&
    isIntegerAtLeast(info.includedCandidates, 0) && isIntegerAtLeast(info.excludedCandidates, 0)
  );
}

function checkAbort(signal: AbortSignal | undefined): void {
  if (signal?.aborted) throw new ManagementError("aborted");
}

async function requestJSON<T>(
  { port, token, fetch: request, signal }: ManagementOptions,
  method: "GET" | "POST" | "DELETE",
  path: string,
  accepts: (value: unknown) => value is T,
  body?: object,
): Promise<T> {
  if (!isValidConnection(port, token)) throw new ManagementError("invalid_connection");
  checkAbort(signal);

  let response: Response;
  try {
    response = await request(`http://127.0.0.1:${port}${path}`, {
      method,
      headers: {
        Authorization: `Bearer ${token}`,
        Accept: "application/json",
        ...(body === undefined ? {} : { "Content-Type": "application/json" }),
      },
      redirect: "error",
      credentials: "omit",
      ...(signal ? { signal } : {}),
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
  } catch {
    checkAbort(signal);
    throw new ManagementError("transport");
  }

  checkAbort(signal);
  // Also reject redirects returned by injected transports.
  if (response.redirected || (response.status >= 300 && response.status < 400)) {
    throw new ManagementError("redirect");
  }
  if (!response.ok) {
    const payload: unknown = await response.json().catch(() => undefined);
    checkAbort(signal);
    const error = isRecord(payload) ? payload.error : undefined;
    const workerCode = isRecord(error) && isID(error.code) ? error.code : undefined;
    throw new ManagementError("http", response.status, workerCode);
  }

  let payload: unknown;
  try {
    payload = await response.json();
  } catch {
    checkAbort(signal);
    throw new ManagementError("invalid_response");
  }

  checkAbort(signal);
  if (!accepts(payload)) throw new ManagementError("invalid_response");
  return payload;
}

export function listModels(options: ListModelsOptions): Promise<ListModelsResponse> {
  return requestJSON(options, "GET", "/management/v1/models", isListModelsResponse);
}

export function listInstalledModels(options: ManagementOptions): Promise<ListModelsResponse> {
  return requestJSON(options, "GET", "/management/v1/installed",
    (value): value is ListModelsResponse =>
      isListModelsResponse(value) && value.models.every((model) => model.diskState === "installed"));
}

export function searchModels(
  { query, quantization, maxDownloadBytes }: ModelSearch,
  options: ManagementOptions,
): Promise<ModelSearchResponse> {
  const params = new URLSearchParams({ q: query });
  if (quantization !== undefined) params.set("quantization", quantization);
  if (maxDownloadBytes !== undefined) params.set("maxDownloadBytes", String(maxDownloadBytes));
  return requestJSON(options, "GET", `/management/v1/search?${params}`, isSearchResponse);
}

export function installModel(
  { repository, revision }: HubModelRevision,
  options: ManagementOptions,
): Promise<DownloadJob> {
  return requestJSON(options, "POST", "/management/v1/install", isDownloadJob, { repository, revision });
}

export async function chatCompletion(
  modelId: string,
  messages: readonly ChatMessage[],
  options: ManagementOptions,
): Promise<string> {
  const model = requireID(modelId);
  const result = await requestJSON(options, "POST", "/v1/chat/completions",
    (value): value is { choices: [{ message: { content: string } }] } => {
      if (!isRecord(value) || !Array.isArray(value.choices) || value.choices.length !== 1) return false;
      const [choice] = value.choices;
      return isRecord(choice) && isRecord(choice.message) && typeof choice.message.content === "string";
    },
    { model, messages, stream: false });
  return result.choices[0].message.content;
}

export async function startDownload(modelId: string, options: ManagementOptions): Promise<DownloadJob> {
  const id = requireID(modelId);
  return requestJSON(options, "POST", `/management/v1/models/${id}/download`,
    (value): value is DownloadJob => isDownloadJob(value) && value.modelId === id);
}

export async function getDownload(jobId: string, options: ManagementOptions): Promise<DownloadJob> {
  const id = requireID(jobId);
  return requestJSON(options, "GET", `/management/v1/downloads/${id}`,
    (value): value is DownloadJob => isDownloadJob(value) && value.jobId === id);
}

export async function cancelDownload(jobId: string, options: ManagementOptions): Promise<DownloadJob> {
  const id = requireID(jobId);
  return requestJSON(options, "DELETE", `/management/v1/downloads/${id}`,
    (value): value is DownloadJob => isDownloadJob(value) && value.jobId === id);
}

export async function removeModel(modelId: string, options: ManagementOptions): Promise<{ removed: boolean }> {
  const id = requireID(modelId);
  return requestJSON(options, "DELETE", `/management/v1/models/${id}/files`,
    (value): value is { removed: boolean } => isRecord(value) && typeof value.removed === "boolean");
}

async function changeModelState<State extends "ready" | "unloaded">(
  action: "load" | "unload",
  runtimeState: State,
  modelId: string,
  options: ManagementOptions,
): Promise<ModelRuntimeResponse<State>> {
  const id = requireID(modelId);
  return requestJSON(options, "POST", `/management/v1/models/${id}/${action}`,
    (value): value is ModelRuntimeResponse<State> =>
      isRecord(value) && value.id === id && value.runtimeState === runtimeState);
}

export function loadModel(modelId: string, options: ManagementOptions): Promise<ModelRuntimeResponse<"ready">> {
  return changeModelState("load", "ready", modelId, options);
}

export function unloadModel(modelId: string, options: ManagementOptions): Promise<ModelRuntimeResponse<"unloaded">> {
  return changeModelState("unload", "unloaded", modelId, options);
}
