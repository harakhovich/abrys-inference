# Abrys Inference

An embeddable local inference package for Apple Silicon. The long-term package
combines an app-owned Swift worker, a portable TypeScript client, and model
management. Each client app supplies its own UI. Future releases require
macOS 27.0 or later on Apple Silicon.

## Development status

The app-owned worker serves authenticated health, catalog, model download,
load, and unload requests. It verifies the pinned model files before
publishing the install. It loads one installed snapshot at a time and lists only
that model on `GET /v1/models`. Send text chat requests to
`POST /v1/chat/completions`. The endpoint supports streaming, token usage, and
cancellation by disconnect. It requires the same bearer token as the
management routes.

## TypeScript

```sh
bun install
bun run check
bun run build
```

`listModels({ port, token, fetch, signal })` reads the model inventory from an
authenticated loopback worker. `startDownload` starts a job. `getDownload`
reads its progress. `cancelDownload` requests cancellation, and `removeModel`
removes installed files. Use `loadModel` and `unloadModel` to manage the model
in memory. Aborting the download status request does not stop the download.
Call `cancelDownload` to stop it. The root `abrys-inference` export does not
import Node or Tauri APIs.

The shared Swift model library owns Hugging Face search, model recommendations,
installation, and offline inventory. The Node SDK's `createModelClient` calls
it through `abrys-models`, a one-shot executable with no listening socket. A
Tauri host can use the same native command. The CLI starts `abrys-worker` only
for chat and uses `loadModel` and `chatCompletion` over loopback HTTP.

### Node and Electron main-process launcher

The `abrys-inference/node` subpath starts the app-owned worker on Node 20 or
later. It uses `node:child_process.spawn` without a shell. The caller supplies an
absolute path to the trusted executable and an absolute private store root.

```ts
import { listModels } from "abrys-inference";
import { launchWorker } from "abrys-inference/node";

const worker = await launchWorker({
  executable: "/path/to/app/resources/abrys-worker",
  storeRoot: "/path/to/app-data/models",
});
try {
  const catalog = await listModels(worker.connection);
} finally {
  await worker.close();
}
```

`launchWorker` creates a random per-launch bearer token, writes it only in the
one-line stdin handshake, and keeps stdin open. The token never appears in argv,
logs, or thrown errors. The launcher reads one readiness frame with a 64 KiB
bound, validates `type`, `protocolVersion: 1`, and the loopback port, then sends
one authenticated `GET /management/v1/health` request with redirects rejected.

The default startup timeout is 10 seconds. The health timeout is 5 seconds. The
shutdown grace period is 2 seconds per stage. `close()` is idempotent. It closes
stdin, then escalates to `SIGTERM` and `SIGKILL`, and each wait is bounded. The
launcher starts one process and does not restart or retry. Startup failures use
`WorkerStartError` with `invalid_options`, `worker_spawn_failed`,
`worker_start_timeout`, `worker_exited`, `worker_readiness_invalid`,
`worker_health_timeout`, or `worker_health_failed`.

Use this subpath only in the Node host or Electron main process. In Electron,
expose application operations to the renderer through IPC. Tauri needs its own
native launcher; it can reuse the root TypeScript client.

### Headless CLI example

```sh
bun install --frozen-lockfile
bun run setup

bun run cli search Qwen3-0.6B --quantization 4-bit --max-download-bytes 400000000
bun run cli install mlx-community/Qwen3-0.6B-4bit 73e3e38d981303bc594367cd910ea6eb48349da8
bun run cli list
bun run cli chat "Say hello." --model mlx-community-qwen3-0-6b-4bit-73e3e38d9813
```

For another result, pass its `repository` and `revision` to `install` and use
the local ID printed by `install` or `list`. Search currently supports public
Qwen3 text models in `mlx-community` with a supported safetensors layout.

| Command | Behavior |
| --- | --- |
| `search [query]` | Search Hugging Face. Default: automatic hardware recommendations. Set `--recommendation custom` to supply your own `--quantization` or `--max-download-bytes`, or `--recommendation off` to skip hardware rules. |
| `install <repository> <revision>` | Install the selected result and print its local model ID. |
| `list` (default) | Print installed models as JSON. Works offline. |
| `chat "<prompt>" [--model <id>]` | Load the selected installed model and print one complete reply. Defaults to the first installed model. Works offline. |
| `catalog` | Print the catalog that includes the bundled manifests. |
| `download [--model <id>]` | Install a model from the bundled manifests. Defaults to Qwen3 4B. |
| `--help` | Print usage. |

| Model ID | Download size |
| --- | ---: |
| `qwen3-4b-4bit` | 2.28 GB |
| `qwen3-0-6b-4bit` | 351 MB |

Search, install, and list do not start the inference worker. By default, the CLI
uses the native executables built by `setup` and stores models in
`~/Library/Application Support/Abrys Inference CLI/models`. To override either
executable or the store, use `--models <path>`, `--worker <path>`, or
`--store <path>`. The chat command prints the
complete reply; streaming is available through the HTTP API.

```ts
import { createModelClient } from "abrys-inference/node";

const models = createModelClient({ executable: "/path/to/abrys-models", storeRoot: "/path/to/store" });
const results = await models.search({ query: "Qwen3" });
const selected = results.models[0];
if (selected) {
  await models.install(selected, { onProgress: (job) => console.log(job.downloadedBytes) });
}
const installed = await models.list();
```

For Tauri, run `abrys-models` from the Rust host with the app's absolute store
path. Write one JSON line to stdin and close it. For example:

```json
{"command":"search","storeRoot":"/absolute/app-data/models","query":"Qwen3","recommendation":"automatic"}
```

Read one JSON object per stdout line. `progress` frames carry a download job.
The final frame is `{"type":"result","value":...}` or
`{"type":"error","code":"...","message":"..."}`. Keep these calls behind
Tauri commands. Start the separate inference worker when the app needs to load
a model; keep its bearer token in the Rust host.

## Worker contract check

```sh
swift build --package-path native --force-resolved-versions --product abrys-worker
bun native/scripts/check-worker.mjs
bun native/scripts/check-downloads.mjs
swift build --package-path native --force-resolved-versions --product abrys-models
bun native/scripts/check-models.mjs
```

The host sends one JSON line on stdin with `protocolVersion: 1`, a per-launch
bearer token, and an absolute `storeRoot`. The worker binds to an available
loopback port and writes one ready line on stdout. Send the bearer token to
`GET /management/v1/health` and `GET /management/v1/models`. Close the host's
stdin pipe to stop the worker. The test checks this contract without weights.

Startup does not wait for a model load. The 10-second launch timeout covers the
ready frame only. `POST /management/v1/models/{id}/load` returns when the load
finishes. Load reads only the pinned, verified installed revision and never
fetches files. Load reserves `loading` before it awaits, and a failed or
cancelled load restores `unloaded`. `POST .../unload` drops the container and
keeps the files.

A load holds a shared `flock` lease at `<storeRoot>/locks/<model-id>.lease`.
`DELETE /management/v1/models/{id}/files` takes the exclusive lease and returns
`409 busy` while the model is loading, loaded, unloading, or leased by another
worker process. This is a non-blocking lease, not a queue. The worker does not
promise that macOS returns unused allocator memory to the process after unload.
`GET /v1/models` returns the OpenAI list shape with the loaded model only, or an
empty list. `GET /management/v1/health` reports inference readiness from the same
runtime state: `ready`, or `unavailable` with `model_not_loaded`,
`model_loading`, or `model_unloading`.

## Continuous integration and release

GitHub Actions runs the TypeScript checks and native validation on a pull
request. The native job runs on the Arm64 `xcode-27` image with Xcode 27.3
(build 27C47). This toolchain matches the local toolchain that validated the
worker. The job installs the Metal toolchain when the image does not have it.

The Nightly workflow runs at 01:00 UTC on the default branch. 01:00 UTC is
02:00 in Prague in winter and 03:00 in summer. The workflow captures the exact
default branch commit. It skips the build when a nightly is already published
for the UTC date, the daily tag exists, or the last published nightly already
built that commit. A manual dispatch on the default branch uses the same
checks.

The TypeScript checks run before the native job. The native job runs these
steps:

1. Run the Swift tests.
2. Build and package the nightly archive.
3. Check the packed archive. The check runs the worker, download, and model
   contract checks without weights.

After the tests, the package check, and the checksum check pass, the publish job
creates one nightly prerelease:
`abrys-inference-v1.2.3-nightly.YYYYMMDD-macos-arm64.tar.gz`. The workflow also
publishes a `.sha256` file. The tag is `v1.2.3-nightly.YYYYMMDD` on the tested
commit. The base version in `package.json` and `nativeWorkerVersion` does not
change. The tag suffix identifies the nightly.

The `publish` job has the only write permission. It has no checkout. It checks
the exact archive name and its SHA-256 before it publishes. It creates the tag
at the tested commit, creates a draft prerelease, and publishes the draft. It
deletes a draft when the job fails. It fails when a published release already
exists, so a published archive is never replaced. A published nightly tag is
immutable. A failed day is retried on the next run when the tag points at the
same commit and no release is published.

Abrys pins the nightly archive SHA-256 by hand. The workflow never updates an
Abrys pin automatically.

The native workflow caches only the SwiftPM dependency checkouts. The cache key
uses the runner platform, the exact Xcode version and build, the Metal toolchain
identifier, and `Package.resolved` plus `Package.swift`. A nightly run or a
manual main-branch run can save the cache. Pull requests restore the cache but
never save it. The workflow does not cache build products or release archives.
The workflows pin each GitHub Action to a full commit SHA. The checkout steps do
not persist credentials.

The CI workflow runs on a pull request only. The Nightly workflow runs on the
default branch. A pull request does not start a nightly build. Nightly runs
serialize, so one archive is published per UTC day.

The archive has this root layout:

| Entry | Content |
| --- | --- |
| `abrys-worker` | The app-owned inference worker. |
| `abrys-models` | The one-shot model command. |
| `*.bundle` | The Swift resource bundles, including the MLX Metal library. |
| `*.dylib` | Swift runtime libraries reported for both executables, when the toolchain reports any. |

The `xcrun swift-stdlib-tool --print --platform macosx --scan-executable` command
reports the runtime libraries. The packaging script copies every reported
library to the archive root and keeps its file name. The executables have an
`@loader_path` run path, so they find the libraries in the same directory. The
archive is not signed. Abrys stages and signs the files for an application
release.

The package check rejects an archive with a different architecture, a minimum
macOS version different from 27.0 in either release executable, or a missing
`@loader_path` run path. It checks the archive entry paths and file types
before it extracts the archive. It then runs the worker, download, and model
contract checks against the extracted executables. Future releases require
macOS 27.0 or later on Apple Silicon. Published v0.1.1 is unchanged.

To make and check an archive locally:

```sh
native/scripts/package-release.sh v0.1.1
bun native/scripts/check-package.mjs \
  dist/release/abrys-inference-v0.1.1-macos-arm64.tar.gz
```

To make and check a nightly archive locally:

```sh
native/scripts/package-release.sh v0.1.1-nightly.20261223
bun native/scripts/check-package.mjs \
  dist/release/abrys-inference-v0.1.1-nightly.20261223-macos-arm64.tar.gz
```

The `package-release.sh` script fails when the tag base, the `package.json`
version, and `nativeWorkerVersion` differ. Do not add a wrapper directory to the
archive. Abrys extracts the archive into one resource directory.

## Native feasibility test

Use Apple Silicon with Xcode and the Metal Toolchain. The minimum supported
version is macOS 27.0 on Apple Silicon. SwiftPM can build the debug executable
and its Metal resource bundle with the verified toolchain.

```sh
cd native
swift build --force-resolved-versions
"$(swift build --show-bin-path)/abrys-mlx-smoke" \
  "/path/to/verified/model-directory" "Reply with a short greeting."
```

Keep the executable and its generated resource bundles together. Use the
pinned Qwen3 checkpoint in the implementation plan as the initial candidate.
The smoke test takes the model directory as an argument and does not use a
cloud API.

The native dependencies are pinned in `native/Package.resolved`. A debug build
is not a substitute for checking the signed release artifact on the target OS.

On macOS 27.2.1, the Node launcher and debug worker completed a real
`mlx-community/Qwen3-4B-4bit` check. The worker downloaded and verified
2,278,969,756 bytes. A new worker loaded the installed checkpoint with the
download origin set to an unreachable address. Streaming returned token counts,
a finish reason, and `[DONE]`. Closing a live chat stream cancelled generation,
and the next non-streaming request succeeded. Unload preserved the files.

This check did not qualify a signed release or a Tauri or Electron
application bundle. The release package check verifies that each release
executable encodes minimum macOS 27.0.
