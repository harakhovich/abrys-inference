#!/usr/bin/env node
import { accessSync, constants, mkdirSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { chatCompletion, loadModel } from "abrys-inference";
import { createModelClient, launchWorker } from "abrys-inference/node";

function usage(message) {
  if (message) process.stderr.write(`cli: ${message}\n`);
  const output = message ? process.stderr : process.stdout;
  output.write(`Usage:
  bun run cli search [query]
  bun run cli install <repository> <revision>
  bun run cli list                      Show installed models
  bun run cli chat "Your prompt" [--model <id>]
  bun run cli catalog                   Show bundled models
  bun run cli download [--model <id>]    Install a bundled model

Options:
  --model <id>     Choose a model from list for download or chat
  --recommendation <mode>  automatic (default), custom, or off
  --quantization <value>    Filter search by quantization
  --max-download-bytes <n> Filter search by download size
  --store <path>   Use a different model store
  --worker <path>  Use a different worker executable
  --models <path>  Use a different model command executable
  -h, --help       Show this help
`);
  process.exit(message ? 2 : 0);
}

let args;
try {
  args = parseArgs({
    allowPositionals: true,
    options: {
      model: { type: "string" },
      recommendation: { type: "string" },
      quantization: { type: "string" },
      "max-download-bytes": { type: "string" },
      worker: { type: "string" },
      models: { type: "string" },
      store: { type: "string" },
      prompt: { type: "string" },
      help: { type: "boolean", short: "h" },
    },
  });
} catch (error) {
  usage(error.message);
}
const { values, positionals: [command = "list", ...words] } = args;
if (values.help) usage();
if (!["search", "install", "list", "catalog", "download", "chat"].includes(command)) usage("unknown command");
if (values.model !== undefined && !["download", "chat"].includes(command)) usage("--model is for download or chat");
if (values.prompt !== undefined && command !== "chat") usage("--prompt is for chat");
const maxBytesOption = values["max-download-bytes"];
if ((values.quantization !== undefined || maxBytesOption !== undefined || values.recommendation !== undefined) &&
    command !== "search") {
  usage("search filters are for search");
}
if (values.recommendation !== undefined && !["automatic", "custom", "off"].includes(values.recommendation)) {
  usage("--recommendation must be automatic, custom, or off");
}
const maxDownloadBytes = maxBytesOption === undefined ? undefined : Number(maxBytesOption);
if (maxDownloadBytes !== undefined && (!Number.isSafeInteger(maxDownloadBytes) || maxDownloadBytes < 1)) {
  usage("--max-download-bytes must be a positive integer");
}
if (command === "install" && words.length !== 2) usage("install requires a repository and revision from search");
if (["list", "catalog", "download"].includes(command) && words.length) usage(`${command} takes no positional arguments`);
if (words.length && values.prompt !== undefined) usage("give chat one prompt");
const prompt = values.prompt ?? words.join(" ");
if (command === "chat" && !prompt.trim()) usage("chat requires a prompt");

function printInstallProgress() {
  let percent = -1;
  return (job) => {
    const progress = job.totalBytes > 0 ? Math.floor(job.downloadedBytes * 100 / job.totalBytes) : 0;
    if (progress !== percent) process.stderr.write(`Download: ${progress}%\n`);
    percent = progress;
  };
}

async function chat(model, connection, prompt, signal) {
  const options = { ...connection, signal };
  await loadModel(model.id, options);
  const text = await chatCompletion(model.id, [{ role: "user", content: prompt }], options);
  process.stdout.write(`${text}\n`);
}

function binary(name, override) {
  const path = override === undefined
    ? fileURLToPath(new URL(`../native/.build/debug/${name}`, import.meta.url))
    : resolve(override);
  try {
    accessSync(path, constants.X_OK);
  } catch {
    throw new Error(override === undefined
      ? `${name} is missing. Run \`bun run setup\` first.`
      : `File is not executable: ${path}`);
  }
  return path;
}

const store = values.store === undefined
  ? join(homedir(), "Library", "Application Support", "Abrys Inference CLI", "models")
  : resolve(values.store);

let worker;
const controller = new AbortController();
process.once("SIGINT", () => controller.abort());
try {
  mkdirSync(store, { recursive: true, mode: 0o700 });
  const models = createModelClient({ executable: binary("abrys-models", values.models), storeRoot: store });
  const { signal } = controller;
  const options = { signal };
  const installOptions = { signal, onProgress: printInstallProgress() };
  if (command === "search") {
    const result = await models.search({
      query: words.join(" "), quantization: values.quantization, maxDownloadBytes,
      recommendation: values.recommendation,
    }, options);
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
  } else if (command === "install") {
    const [repository, revision] = words;
    const job = await models.install({ repository, revision }, installOptions);
    process.stdout.write(`Installed ${job.modelId}\n`);
  } else {
    const inventory = command === "catalog" || command === "download"
      ? await models.catalog(options)
      : await models.list(options);
    if (command === "list" || command === "catalog") {
      process.stdout.write(`${JSON.stringify(inventory, null, 2)}\n`);
    } else {
      const modelId = values.model ?? inventory.models[0]?.id;
      const model = inventory.models.find((entry) => entry.id === modelId);
      if (!model) {
        throw new Error(command === "chat"
          ? "No matching installed model. Run `bun run cli list` or `bun run cli search <query>`."
          : "No matching bundled model. Run `bun run cli catalog`.");
      }
      if (command === "download") {
        const job = await models.download(model.id, installOptions);
        process.stdout.write(`Installed ${job.modelId}\n`);
      } else {
        worker = await launchWorker({ executable: binary("abrys-worker", values.worker), storeRoot: store });
        await chat(model, worker.connection, prompt, signal);
      }
    }
  }
} catch (error) {
  let message = controller.signal.aborted ? "interrupted" : error instanceof Error ? error.message : "worker failed";
  if (!controller.signal.aborted && error?.status !== undefined) {
    message += ` (HTTP ${error.status}${error.workerCode ? `: ${error.workerCode}` : ""})`;
  }
  process.stderr.write(`cli: ${message}\n`);
  process.exitCode = controller.signal.aborted ? 130 : 1;
} finally {
  if (worker) await worker.close();
}
