#!/usr/bin/env python3
"""Offline check for the app-owned worker's startup and management contract."""

import argparse
import json
import os
import selectors
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

TOKEN = "test-token.AZaz09._~+/-=="
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def fail(message):
    raise SystemExit(f"worker check failed: {message}")


def read_ready_line(process, timeout):
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    deadline = time.monotonic() + timeout
    data = b""
    while b"\n" not in data:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            fail("timed out waiting for the ready frame")
        if not selector.select(remaining):
            fail("timed out waiting for the ready frame")
        chunk = os.read(process.stdout.fileno(), 4096)
        if not chunk:
            fail("worker exited before writing the ready frame")
        data += chunk
    line, remainder = data.split(b"\n", 1)
    if remainder:
        fail("worker wrote more than one ready line")
    try:
        frame = json.loads(line)
    except json.JSONDecodeError:
        fail(f"ready frame is not JSON: {line!r}")
    if TOKEN.encode() in line:
        fail("the ready frame contains the bearer token")
    return frame


def request(port, path, token, method="GET", body=None):
    headers = {"Accept": "application/json"}
    if token is not None:
        headers["Authorization"] = f"Bearer {token}"
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}", headers=headers, method=method, data=data
    )
    try:
        with OPENER.open(req, timeout=2) as response:
            return response.status, response.headers.get_content_type(), response.read()
    except urllib.error.HTTPError as error:
        return error.code, error.headers.get_content_type(), error.read()


def error_code(body):
    try:
        return json.loads(body)["error"]["code"]
    except (KeyError, TypeError, json.JSONDecodeError):
        fail(f"response is not an error envelope: {body!r}")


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
        ) / "abrys-worker"
    if not binary.is_file():
        fail(f"worker binary not found at {binary}")

    store_root = tempfile.mkdtemp(prefix="abrys-worker-check-store-")
    process = subprocess.Popen(
        [str(binary)],
        cwd=native_dir,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=0,
    )
    try:
        handshake = {
            "protocolVersion": 1,
            "token": TOKEN,
            "storeRoot": store_root,
        }
        process.stdin.write((json.dumps(handshake) + "\n").encode())
        process.stdin.flush()

        ready = read_ready_line(process, timeout=10)
        if set(ready) != {"type", "protocolVersion", "port"}:
            fail(f"unexpected ready frame shape: {ready!r}")
        if ready["type"] != "ready" or ready["protocolVersion"] != 1:
            fail(f"unexpected ready frame: {ready!r}")
        port = ready["port"]
        if not isinstance(port, int) or port < 1 or port > 65535:
            fail(f"invalid ready port: {port!r}")

        protected = [
            ("/management/v1/health", "GET"),
            ("/management/v1/models", "GET"),
            ("/v1/models", "GET"),
            ("/v1/chat/completions", "POST"),
            ("/management/v1/models/qwen3-4b-4bit/download", "POST"),
            ("/management/v1/models/qwen3-4b-4bit/load", "POST"),
            ("/management/v1/models/qwen3-4b-4bit/unload", "POST"),
            ("/management/v1/downloads/nope", "GET"),
            ("/management/v1/downloads/nope", "DELETE"),
            ("/management/v1/models/nope/files", "DELETE"),
        ]
        for path, method in protected:
            status, content_type, body = request(port, path, None, method)
            if status != 401:
                fail(f"{method} {path} without a token returned {status}")
            if content_type != "application/json":
                fail(f"{path} unauthorized response is not JSON")
            if json.loads(body) != {
                "error": {
                    "message": "Unauthorized",
                    "type": "invalid_request_error",
                    "code": "unauthorized",
                }
            }:
                fail(f"{path} unauthorized body is unexpected")

            status, _, _ = request(port, path, "wrong-token", method)
            if status != 401:
                fail(f"{method} {path} with a wrong token returned {status}")

        status, content_type, body = request(port, "/management/v1/health", TOKEN)
        if status != 200 or content_type != "application/json":
            fail(f"health returned {status} {content_type}")
        health = json.loads(body)
        if health != {
            "status": "ok",
            "protocolVersion": 1,
            "workerVersion": "0.1.1",
            "hardware": {"state": "unknown"},
            "inference": {"state": "unavailable", "reason": "model_not_loaded"},
        }:
            fail(f"unexpected health body: {health!r}")

        status, content_type, body = request(port, "/management/v1/models", TOKEN)
        if status != 200 or content_type != "application/json":
            fail(f"models returned {status} {content_type}")
        models = json.loads(body)
        expected = {
            "models": [
                {
                    "id": "qwen3-4b-4bit",
                    "label": "Qwen3 4B (4-bit)",
                    "repository": "mlx-community/Qwen3-4B-4bit",
                    "revision": "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25",
                    "downloadBytes": 2278969756,
                    "fit": "unknown",
                    "contextWindow": 4096,
                    "maxOutputTokens": 1024,
                    "diskState": "missing",
                    "runtimeState": "unloaded",
                    "download": None,
                },
                {
                    "id": "qwen3-0-6b-4bit",
                    "label": "Qwen3 0.6B (4-bit)",
                    "repository": "mlx-community/Qwen3-0.6B-4bit",
                    "revision": "73e3e38d981303bc594367cd910ea6eb48349da8",
                    "downloadBytes": 351383618,
                    "fit": "unknown",
                    "contextWindow": 4096,
                    "maxOutputTokens": 1024,
                    "diskState": "missing",
                    "runtimeState": "unloaded",
                    "download": None,
                },
            ]
        }
        if models != expected:
            fail(f"unexpected model list: {models!r}")

        if TOKEN.encode() in body:
            fail("the model response contains the bearer token")

        status, content_type, body = request(port, "/v1/models", TOKEN)
        if status != 200 or content_type != "application/json":
            fail(f"model list returned {status} {content_type}")
        if json.loads(body) != {"object": "list", "data": []}:
            fail(f"an empty runtime did not list no models: {body!r}")

        status, _, body = request(
            port, "/management/v1/models/qwen3-4b-4bit/load", TOKEN, "POST"
        )
        if status != 409 or error_code(body) != "model_not_installed":
            fail(f"loading a missing model returned {status} {body!r}")

        status, _, body = request(
            port, "/management/v1/models/qwen3-4b-4bit/unload", TOKEN, "POST"
        )
        if status != 200 or json.loads(body) != {
            "id": "qwen3-4b-4bit",
            "runtimeState": "unloaded",
        }:
            fail(f"idempotent unload returned {status} {body!r}")

        chat_body = {
            "model": "qwen3-4b-4bit",
            "messages": [{"role": "user", "content": "Reply with one word."}],
        }
        status, content_type, body = request(
            port, "/v1/chat/completions", TOKEN, "POST", chat_body
        )
        if status != 409 or content_type != "application/json":
            fail(f"chat without a loaded model returned {status} {content_type}")
        if error_code(body) != "model_not_loaded":
            fail(f"chat without a loaded model returned the wrong error: {body!r}")

        status, _, body = request(
            port,
            "/v1/chat/completions",
            TOKEN,
            "POST",
            {**chat_body, "model": "nope"},
        )
        if status != 404 or error_code(body) != "unknown_model":
            fail(f"chat for an unknown model returned {status} {body!r}")

        status, _, body = request(
            port,
            "/v1/chat/completions",
            TOKEN,
            "POST",
            {**chat_body, "tools": []},
        )
        if status != 400 or error_code(body) != "invalid_request":
            fail(f"chat with an unsupported option returned {status} {body!r}")

        status, _, body = request(
            port,
            "/v1/chat/completions",
            TOKEN,
            "POST",
            {**chat_body, "max_tokens": 8, "max_completion_tokens": 8},
        )
        if status != 400 or error_code(body) != "invalid_request":
            fail(f"chat with two token limits returned {status} {body!r}")

        unknown_cases = [
            ("/management/v1/models/nope/download", "POST", "unknown_model"),
            ("/management/v1/models/nope/load", "POST", "unknown_model"),
            ("/management/v1/models/nope/unload", "POST", "unknown_model"),
            ("/management/v1/downloads/nope", "GET", "unknown_job"),
            ("/management/v1/downloads/nope", "DELETE", "unknown_job"),
        ]
        for path, method, code in unknown_cases:
            status, content_type, body = request(port, path, TOKEN, method)
            if status != 404 or content_type != "application/json":
                fail(f"{method} {path} returned {status} {content_type}")
            if error_code(body) != code:
                fail(f"{method} {path} returned the wrong error: {body!r}")

        status, _, body = request(
            port, "/management/v1/models/qwen3-4b-4bit/files", TOKEN, "DELETE"
        )
        if status != 200 or json.loads(body) != {"removed": False}:
            fail(f"idempotent file removal returned {status} {body!r}")

        status, _, body = request(port, "/management/v1/downloads/installed-qwen3-4b-4bit", TOKEN)
        if status != 404:
            fail(f"an absent installed job returned {status} {body!r}")

        status, _, body = request(port, "/management/v1/models", TOKEN)
        if json.loads(body) != expected:
            fail(f"the model list changed after read-only requests: {body!r}")

        process.stdin.close()
        return_code = process.wait(timeout=5)
        if return_code != 0:
            fail(f"worker exited with {return_code} after stdin closed")
        remaining = process.stdout.read()
        if remaining:
            fail(f"worker wrote unexpected stdout: {remaining!r}")
        stderr = process.stderr.read().decode(errors="replace")
        if TOKEN in stderr:
            fail("stderr contains the bearer token")
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
        shutil.rmtree(store_root, ignore_errors=True)

    print(f"worker check passed: ready on 127.0.0.1:{port}, auth enforced, EOF exits")


if __name__ == "__main__":
    check()
