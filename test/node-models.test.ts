import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createModelClient } from "../src/node";

test("runs model commands without a worker and decodes progress and errors", async () => {
  const storeRoot = await mkdtemp(join(tmpdir(), "abrys-model-command-"));
  const executable = join(storeRoot, "abrys-models");
  try {
    await writeFile(executable, `#!/usr/bin/env node
const fs = require("node:fs");
const request = JSON.parse(fs.readFileSync(0, "utf8"));
const emit = frame => console.log(JSON.stringify(frame));
const model = {
  repository: "mlx-community/Qwen3-0.6B-4bit",
  revision: "73e3e38d981303bc594367cd910ea6eb48349da8",
  label: "Qwen3", downloadBytes: 351383618,
};
if (request.command === "search") {
  if (request.query !== "Qwen3" || request.recommendation !== "off") process.exit(2);
  emit({ type: "result", value: { models: [model] } });
} else if (request.command === "install" && request.repository === model.repository) {
  const job = { jobId: "fixture-job", modelId: "fixture-model", totalBytes: 100, error: null };
  emit({ type: "progress", value: { ...job, state: "downloading", downloadedBytes: 25 } });
  emit({ type: "result", value: { ...job, state: "complete", downloadedBytes: 100 } });
} else if (request.command === "remove") {
  emit({ type: "result", value: { removed: request.modelId === "fixture-model" } });
} else {
  emit({ type: "error", code: "store_error", message: "Cannot read the store." });
  process.exitCode = 1;
}`, { mode: 0o700 });
    const client = createModelClient({ executable, storeRoot });
    const { models: [selected] } = await client.search({ query: "Qwen3", recommendation: "off" });
    expect(selected?.label).toBe("Qwen3");
    const progress: number[] = [];
    const job = await client.install(selected!, { onProgress: (update) => progress.push(update.downloadedBytes) });
    expect(job.modelId).toBe("fixture-model");
    expect(progress).toEqual([25]);
    expect(await client.remove("fixture-model")).toEqual({ removed: true });
    expect(await client.remove("no-such-model")).toEqual({ removed: false });
    await expect(client.list()).rejects.toMatchObject({ code: "store_error" });
  } finally {
    await rm(storeRoot, { recursive: true, force: true });
  }
});
