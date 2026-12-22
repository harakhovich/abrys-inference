import { expect, test } from "bun:test";
import {
  cancelDownload,
  chatCompletion,
  getDownload,
  installModel,
  listInstalledModels,
  listModels,
  loadModel,
  ManagementError,
  removeModel,
  searchModels,
  startDownload,
  unloadModel,
  type ModelStatus,
} from "../src/client";

const connection = { port: 51234, token: "private-session-token" };
const model = {
  id: "qwen3-4b-4bit",
  label: "Qwen3 4B (4-bit)",
  repository: "mlx-community/Qwen3-4B-4bit",
  revision: "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25",
  downloadBytes: 2274445183,
  fit: "unknown",
  contextWindow: 4096,
  maxOutputTokens: 1024,
  diskState: "installed",
  runtimeState: "ready",
  download: null,
} satisfies ModelStatus;

test("lists models with an authenticated, loopback-only GET", async () => {
  const { signal } = new AbortController();
  const payload = { models: [model] };
  const result = await listModels({
    ...connection,
    signal,
    fetch: async (url, init) => {
      expect(url).toBe("http://127.0.0.1:51234/management/v1/models");
      expect(init).toEqual({
        method: "GET",
        headers: {
          Authorization: `Bearer ${connection.token}`,
          Accept: "application/json",
        },
        redirect: "error",
        credentials: "omit",
        signal,
      });
      return Response.json(payload);
    },
  });

  expect(result).toEqual(payload);
});

test("accepts an empty catalog", async () => {
  const payload = { models: [] };
  expect(
    await listModels({ ...connection, fetch: async () => Response.json(payload) }),
  ).toEqual(payload);
});

const progress = {
  jobId: "test-job",
  state: "downloading",
  downloadedBytes: 100,
  totalBytes: model.downloadBytes,
} as const;

test("shares typed search, install, inventory and chat requests across hosts", async () => {
  const selected = {
    repository: "mlx-community/Qwen3-0.6B-4bit",
    revision: "73e3e38d981303bc594367cd910ea6eb48349da8",
  };
  const found = { ...selected, label: "Qwen3 0.6B", downloadBytes: 351383618 };
  const job = { ...progress, modelId: model.id, error: null };
  const messages = [{ role: "user", content: "Say hello." }] as const;
  const paths: string[] = [];
  const options = {
    ...connection,
    fetch: async (url: string, init: RequestInit) => {
      const target = new URL(url);
      paths.push(`${init.method} ${target.pathname}`);
      expect(target.origin).toBe("http://127.0.0.1:51234");
      expect(new Headers(init.headers).get("Authorization")).toBe(`Bearer ${connection.token}`);
      expect(init.redirect).toBe("error");
      switch (target.pathname) {
        case "/management/v1/search":
          expect(Object.fromEntries(target.searchParams)).toEqual({
            q: "Qwen3 & test", quantization: "4bit", maxDownloadBytes: "500000000",
          });
          return Response.json({ models: [found] });
        case "/management/v1/install":
          expect(JSON.parse(String(init.body))).toEqual(selected);
          return Response.json(job, { status: 202 });
        case "/management/v1/installed":
          return Response.json({ models: [model] });
        case "/v1/chat/completions":
          expect(JSON.parse(String(init.body))).toEqual({ model: model.id, messages, stream: false });
          return Response.json({ choices: [{ message: { content: "Hello!" } }] });
        default:
          throw new Error(`unexpected path ${target.pathname}`);
      }
    },
  };
  expect(await searchModels({ query: "Qwen3 & test", quantization: "4bit", maxDownloadBytes: 500000000 }, options))
    .toEqual({ models: [found] });
  expect(await installModel(found, options)).toEqual(job);
  expect(await listInstalledModels(options)).toEqual({ models: [model] });
  expect(await chatCompletion(model.id, messages, options)).toBe("Hello!");
  expect(paths).toEqual([
    "GET /management/v1/search", "POST /management/v1/install",
    "GET /management/v1/installed", "POST /v1/chat/completions",
  ]);
});

test("keeps the catalog readable during an active download", async () => {
  const payload = { models: [{ ...model, diskState: "downloading", download: progress }] };
  expect(await listModels({ ...connection, fetch: async () => Response.json(payload) })).toEqual(payload);
});

test("starts, checks and cancels a download on the worker", async () => {
  const job = { ...progress, modelId: model.id, error: null };
  const requests: string[] = [];
  const options = {
    ...connection,
    fetch: async (url: string, init: RequestInit) => {
      requests.push(`${init.method} ${url}`);
      return Response.json(job, { status: init.method === "GET" ? 200 : 202 });
    },
  };

  expect(await startDownload(model.id, options)).toEqual(job);
  expect(await getDownload(job.jobId, options)).toEqual(job);
  expect(await cancelDownload(job.jobId, options)).toEqual(job);
  expect(requests).toEqual([
    "POST http://127.0.0.1:51234/management/v1/models/qwen3-4b-4bit/download",
    "GET http://127.0.0.1:51234/management/v1/downloads/test-job",
    "DELETE http://127.0.0.1:51234/management/v1/downloads/test-job",
  ]);
});

test("rejects an unsafe model ID and a mismatched download job", async () => {
  const fetch = async () => Response.json({ ...progress, modelId: model.id, error: null });
  await expect(startDownload("../models", { ...connection, fetch }))
    .rejects.toMatchObject({ code: "invalid_id" });
  await expect(getDownload("other-job", { ...connection, fetch }))
    .rejects.toMatchObject({ code: "invalid_response" });
});

test("removes only the selected model files", async () => {
  expect(await removeModel(model.id, {
    ...connection,
    fetch: async (url, init) => {
      expect(url).toBe("http://127.0.0.1:51234/management/v1/models/qwen3-4b-4bit/files");
      expect(init.method).toBe("DELETE");
      return Response.json({ removed: true });
    },
  })).toEqual({ removed: true });
});

test("loads and unloads the selected model", async () => {
  const requests: string[] = [];
  const options = {
    ...connection,
    fetch: async (url: string, init: RequestInit) => {
      requests.push(`${init.method} ${url}`);
      return Response.json({ id: model.id, runtimeState: url.endsWith("/load") ? "ready" : "unloaded" });
    },
  };
  expect(await loadModel(model.id, options)).toEqual({ id: model.id, runtimeState: "ready" });
  expect(await unloadModel(model.id, options)).toEqual({ id: model.id, runtimeState: "unloaded" });
  expect(requests).toEqual([
    "POST http://127.0.0.1:51234/management/v1/models/qwen3-4b-4bit/load",
    "POST http://127.0.0.1:51234/management/v1/models/qwen3-4b-4bit/unload",
  ]);
  await expect(loadModel(model.id, {
    ...connection,
    fetch: async () => Response.json({ id: model.id, runtimeState: "unloaded" }),
  })).rejects.toMatchObject({ code: "invalid_response" });
});

test.each([
  { port: 0 },
  { port: 65536 },
  { port: 1.5 },
  { token: "" },
  { token: `${connection.token}\r\n` },
])("rejects invalid connection input before calling fetch (%#)", async (override) => {
  let called = false;
  await expect(
    listModels({
      ...connection,
      ...override,
      fetch: async () => {
        called = true;
        return Response.json({ models: [] });
      },
    }),
  ).rejects.toMatchObject({ code: "invalid_connection" });
  expect(called).toBe(false);
});

test.each([
  [null],
  [{ data: [model] }],
  [{ models: {} }],
  [{ models: [model, null] }],
  [{ models: [{ ...model, id: "" }] }],
  [{ models: [{ ...model, label: 100 }] }],
  [{ models: [{ ...model, repository: "" }] }],
  [{ models: [{ ...model, revision: 5 }] }],
  [{ models: [{ ...model, downloadBytes: Number.MAX_SAFE_INTEGER + 1 }] }],
  [{ models: [{ ...model, fit: "unsupported-value" }] }],
  [{ models: [{ ...model, contextWindow: 0 }] }],
  [{ models: [{ ...model, maxOutputTokens: 1.5 }] }],
  [{ models: [{ ...model, diskState: "ready" }] }],
  [{ models: [{ ...model, runtimeState: "installed" }] }],
  [{ models: [{ ...model, download: undefined }] }],
  [{ models: [{ ...model, download: {} }] }],
  [{ models: [{ ...model, download: { ...progress, downloadedBytes: progress.totalBytes + 1 } }] }],
])("rejects malformed success payload (%#)", async (payload) => {
  await expect(
    listModels({ ...connection, fetch: async () => Response.json(payload) }),
  ).rejects.toMatchObject({ code: "invalid_response" });
});

test("rejects a redirect returned by an injected fetch", async () => {
  await expect(
    listModels({
      ...connection,
      fetch: async () => Response.redirect("https://example.com/"),
    }),
  ).rejects.toMatchObject({ code: "redirect" });
});

test("rejects invalid JSON without including parser diagnostics", async () => {
  const result = listModels({
    ...connection,
    fetch: async () => new Response(`invalid JSON: ${connection.token}`),
  });
  await expect(result).rejects.toMatchObject({ code: "invalid_response" });
  await expect(result).rejects.not.toThrow(connection.token);
});

test("exposes an HTTP error without including the worker body", async () => {
  const result = listModels({
    ...connection,
    fetch: async () =>
      Response.json({ error: { message: connection.token } }, { status: 401 }),
  });
  await expect(result).rejects.toBeInstanceOf(ManagementError);
  await expect(result).rejects.toMatchObject({ code: "http", status: 401 });
  await expect(result).rejects.not.toThrow(connection.token);
});

test("does not retain a transport exception that could contain the token", async () => {
  const result = listModels({
    ...connection,
    fetch: async () => {
      throw new Error(connection.token);
    },
  });
  await expect(result).rejects.toMatchObject({ code: "transport" });
  await expect(result).rejects.not.toHaveProperty("cause");
  await expect(result).rejects.not.toThrow(connection.token);
});

test("reports an abort without exposing the abort reason", async () => {
  const controller = new AbortController();
  const result = listModels({
    ...connection,
    signal: controller.signal,
    fetch: async () => {
      controller.abort(connection.token);
      throw controller.signal.reason;
    },
  });
  await expect(result).rejects.toMatchObject({ code: "aborted" });
  await expect(result).rejects.not.toHaveProperty("cause");
  await expect(result).rejects.not.toThrow(connection.token);
});
