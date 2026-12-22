#!/usr/bin/env python3
"""Offline check for the one-shot abrys-models command.

Covers the socket-free catalog/list path, request validation, progress frames,
and SIGINT cancellation with staging cleanup. It never downloads real weights.
"""

import argparse
import hashlib
import json
import os
import shutil
import signal
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

MODEL_ID = "qwen3-4b-4bit"
INSTALL_REPO = "mlx-community/Qwen3-0.6B-8bit"
INSTALL_REVISION = "73e3e38d981303bc594367cd910ea6eb48349da8"
INSTALL_ID = "mlx-community-qwen3-0-6b-8bit-73e3e38d9813"

INSTALL_FILES = {
    "config.json": b'{"model_type":"qwen3"}\n',
    "tokenizer.json": b'{"version":"fixture"}\n',
    "tokenizer_config.json": b'{"model":"fixture"}\n',
    "model.safetensors": bytes(range(256)) * 4,
}
INSTALL_WEIGHTS_SHA = hashlib.sha256(INSTALL_FILES["model.safetensors"]).hexdigest()


def install_tree():
    tree = []
    for path, body in INSTALL_FILES.items():
        entry = {"type": "file", "path": path, "size": len(body)}
        if path == "model.safetensors":
            entry["lfs"] = {
                "oid": INSTALL_WEIGHTS_SHA,
                "size": len(body),
                "pointerSize": 134,
            }
        tree.append(entry)
    tree.append({"type": "file", "path": "README.md", "size": 4})
    return tree


class FixtureHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/api/models":
            self.send_json(
                [
                    {
                        "id": INSTALL_REPO,
                        "sha": INSTALL_REVISION,
                        "pipeline_tag": "text-generation",
                    }
                ]
            )
            return
        if path == f"/api/models/{INSTALL_REPO}/tree/{INSTALL_REVISION}":
            self.send_json(install_tree())
            return
        prefix = f"/{INSTALL_REPO}/resolve/{INSTALL_REVISION}/"
        if path.startswith(prefix):
            body = INSTALL_FILES.get(path[len(prefix):])
            if body is not None:
                self.send_body(body)
                return
        if path.endswith("/config.json") and f"/{MODEL_ID}/" in path.lower():
            self.send_slow()
            return
        self.send_error(404)

    def send_json(self, value):
        self.send_body(json.dumps(value).encode())

    def send_body(self, body):
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_slow(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", "1000000")
        self.end_headers()
        chunk = b"x" * 100
        try:
            for _ in range(10000):
                self.wfile.write(chunk)
                self.wfile.flush()
                time.sleep(0.05)
        except (BrokenPipeError, ConnectionResetError):
            return

    def log_message(self, *args):
        pass

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass


def fail(message):
    raise SystemExit(f"models check failed: {message}")


def run_once(binary, request, env=None):
    process = subprocess.run(
        [str(binary)],
        input=(json.dumps(request) + "\n").encode(),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        timeout=15,
    )
    lines = [line for line in process.stdout.split(b"\n") if line]
    frames = [json.loads(line) for line in lines]
    return process.returncode, frames, process.stderr.decode(errors="replace")


def read_lines(stream, sink):
    for line in stream:
        line = line.strip()
        if line:
            sink.append(json.loads(line))


def check():
    native_dir = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", nargs="?")
    args = parser.parse_args()
    if args.binary:
        binary = Path(args.binary).resolve()
    else:
        binary = Path(
            subprocess.check_output(
                ["swift", "build", "--show-bin-path"], cwd=native_dir, text=True
            ).strip()
        ) / "abrys-models"
    if not binary.is_file():
        fail(f"models binary not found at {binary}")

    store_root = tempfile.mkdtemp(prefix="abrys-models-check-")
    fixture = None
    process = None
    try:
        # Offline catalog and inventory.
        code, frames, stderr = run_once(
            binary, {"command": "catalog", "storeRoot": store_root}
        )
        if code != 0 or len(frames) != 1:
            fail(f"catalog returned {code}: {frames!r} {stderr!r}")
        frame = frames[0]
        if frame.get("type") != "result" or "value" not in frame:
            fail(f"unexpected catalog frame: {frame!r}")
        models = frame["value"].get("models")
        if not isinstance(models, list) or len(models) != 2:
            fail(f"unexpected catalog: {frame!r}")
        if {model["id"] for model in models} != {"qwen3-4b-4bit", "qwen3-0-6b-4bit"}:
            fail(f"unexpected catalog IDs: {models!r}")
        if any(model["diskState"] != "missing" for model in models):
            fail(f"a fresh store is not empty: {models!r}")

        code, frames, _ = run_once(
            binary, {"command": "list", "storeRoot": store_root}
        )
        if code != 0 or frames != [{"type": "result", "value": {"models": []}}]:
            fail(f"unexpected list response: {code} {frames!r}")

        # Validation errors are a single error frame and a nonzero exit.
        code, frames, _ = run_once(
            binary, {"command": "search", "storeRoot": "relative"}
        )
        if code != 2 or len(frames) != 1 or frames[0].get("code") != "invalid_store_root":
            fail(f"a relative store root was accepted: {code} {frames!r}")

        code, frames, _ = run_once(
            binary, {"command": "nope", "storeRoot": store_root}
        )
        if code != 2 or len(frames) != 1 or frames[0].get("code") != "invalid_request":
            fail(f"an unknown command was accepted: {code} {frames!r}")

        code, frames, _ = run_once(
            binary,
            {"command": "search", "storeRoot": store_root, "recommendation": "maybe"},
        )
        if code != 2 or len(frames) != 1 or frames[0].get("code") != "invalid_request":
            fail(f"an unknown recommendation mode was accepted: {code} {frames!r}")

        fixture = ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
        fixture.daemon_threads = True
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        env = {
            **os.environ,
            "ABRYS_WORKER_DOWNLOAD_ORIGIN": f"http://127.0.0.1:{fixture.server_address[1]}",
        }

        # A complete install of a tiny fixture snapshot, then offline list.
        code, frames, stderr = run_once(
            binary,
            {
                "command": "install",
                "storeRoot": store_root,
                "repository": INSTALL_REPO,
                "revision": INSTALL_REVISION,
            },
            env=env,
        )
        if code != 0 or not frames:
            fail(f"install returned {code}: {frames!r} {stderr!r}")
        if any(frame.get("type") != "progress" for frame in frames[:-1]):
            fail(f"install emitted an unexpected frame: {frames!r}")
        frame = frames[-1]
        if frame.get("type") != "result":
            fail(f"install did not end with a result: {frames!r}")
        installed = frame["value"]
        if installed.get("state") != "complete" or installed.get("error") is not None:
            fail(f"unexpected install result: {installed!r}")
        if installed.get("modelId") != INSTALL_ID:
            fail(f"unexpected installed model ID: {installed!r}")
        metadata = Path(store_root) / "metadata" / f"{INSTALL_ID}.json"
        revision_dir = Path(store_root) / "models" / INSTALL_ID / INSTALL_REVISION
        if not metadata.is_file() or not revision_dir.is_dir():
            fail("the install did not publish metadata and files")

        code, frames, stderr = run_once(
            binary, {"command": "list", "storeRoot": store_root}
        )
        if code != 0 or len(frames) != 1:
            fail(f"offline list returned {code}: {frames!r} {stderr!r}")
        listed = frames[0]["value"]["models"]
        if [model["id"] for model in listed] != [INSTALL_ID]:
            fail(f"the dynamic install was not listed offline: {listed!r}")
        if listed[0]["diskState"] != "installed":
            fail(f"the dynamic install is not installed: {listed!r}")

        # Cancellation during the first slow pinned file.
        process = subprocess.Popen(
            [str(binary)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            env=env,
        )
        frames = []
        reader = threading.Thread(
            target=read_lines, args=(process.stdout, frames), daemon=True
        )
        reader.start()
        process.stdin.write(
            (
                json.dumps(
                    {"command": "download", "storeRoot": store_root, "modelId": MODEL_ID}
                )
                + "\n"
            ).encode()
        )
        process.stdin.close()

        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if any(
                frame.get("type") == "progress"
                and frame.get("value", {}).get("state") == "downloading"
                for frame in frames
            ):
                break
            time.sleep(0.05)
        else:
            fail(f"the helper did not report download progress: {frames!r}")

        model_dir = Path(store_root) / "models" / MODEL_ID
        staging = list(model_dir.glob(".staging-*"))
        if not staging:
            fail("the active helper has no staging directory")
        code, _, _ = run_once(binary, {"command": "list", "storeRoot": store_root})
        if code != 0 or not all(path.is_dir() for path in staging):
            fail("listing disturbed the active install")
        code, rejected, _ = run_once(
            binary, {"command": "download", "storeRoot": store_root, "modelId": MODEL_ID}, env
        )
        if code == 0 or len(rejected) != 1 or rejected[0].get("code") != "busy":
            fail(f"the concurrent install was not rejected: {code} {rejected!r}")

        process.send_signal(signal.SIGINT)
        return_code = process.wait(timeout=15)
        reader.join(timeout=2)
        if return_code != 130:
            fail(f"an interrupted helper exited with {return_code}: {frames!r}")
        if not frames or frames[-1].get("type") != "result":
            fail(f"the helper did not end with a result frame: {frames!r}")
        terminal = frames[-1]["value"]
        if terminal.get("state") != "cancelled" or terminal.get("error") is not None:
            fail(f"unexpected cancelled job: {terminal!r}")
        staging = (
            [entry.name for entry in model_dir.iterdir() if entry.name.startswith(".staging-")]
            if model_dir.is_dir()
            else []
        )
        if staging:
            fail(f"an interrupted helper left staging: {staging!r}")
        stderr = process.stderr.read().decode(errors="replace")
        if "fatal error" in stderr.lower():
            fail(f"the helper crashed: {stderr!r}")
    finally:
        if process is not None and process.poll() is None:
            process.terminate()
            process.wait(timeout=15)
        if fixture is not None:
            fixture.shutdown()
            fixture.server_close()
        shutil.rmtree(store_root, ignore_errors=True)

    print(
        "models check passed: offline catalog/list, validation frames, "
        "progress frames, concurrent install protection, SIGINT cancellation, staging cleanup"
    )


if __name__ == "__main__":
    check()
