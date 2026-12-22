#!/usr/bin/env python3
"""Offline check for explicit download jobs against a local HTTP fixture.

The fixture never serves the 2.26 GB weights. It serves config.json slowly for
the cancellation check and wrongly for the verification check. Success paths
for the full pinned revision are covered by the Swift store and manager tests.
"""

import argparse
import json
import os
import selectors
import shutil
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

TOKEN = "test-token.AZaz09._~+/-=="
MODEL_ID = "qwen3-4b-4bit"
TOTAL_BYTES = 2278969756
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class FixtureHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    mode = "slow"

    def do_GET(self):
        if not self.path.endswith("/config.json"):
            self.send_error(404)
            return
        if self.mode == "slow":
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
        else:
            body = b"wrong"
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def log_message(self, *args):
        pass

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass


def fail(message):
    raise SystemExit(f"download check failed: {message}")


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
    line, _ = data.split(b"\n", 1)
    return json.loads(line)


def request(port, path, method="GET"):
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}",
        headers={
            "Authorization": f"Bearer {TOKEN}",
            "Accept": "application/json",
        },
        method=method,
    )
    try:
        with OPENER.open(req, timeout=3) as response:
            return response.status, json.loads(response.read())
    except urllib.error.HTTPError as error:
        return error.code, json.loads(error.read())


def terminal(port, job_id, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        status, job = request(port, f"/management/v1/downloads/{job_id}")
        if status != 200:
            fail(f"job lookup returned {status}: {job!r}")
        if job["state"] in {"complete", "cancelled", "failed"}:
            return job
        time.sleep(0.05)
    fail(f"job {job_id} did not finish")


def check_job_shape(job):
    if set(job) != {
        "jobId",
        "modelId",
        "state",
        "downloadedBytes",
        "totalBytes",
        "error",
    }:
        fail(f"unexpected job shape: {job!r}")
    if job["modelId"] != MODEL_ID or job["totalBytes"] != TOTAL_BYTES:
        fail(f"unexpected job identity: {job!r}")


def staging_entries(store_root):
    model_dir = Path(store_root) / "models" / MODEL_ID
    if not model_dir.is_dir():
        return []
    return [entry.name for entry in model_dir.iterdir()]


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

    server = ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    fixture_port = server.server_address[1]

    store_root = tempfile.mkdtemp(prefix="abrys-download-check-")
    process = subprocess.Popen(
        [str(binary)],
        cwd=native_dir,
        env={
            **os.environ,
            "ABRYS_WORKER_DOWNLOAD_ORIGIN": f"http://127.0.0.1:{fixture_port}",
        },
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=0,
    )
    try:
        process.stdin.write(
            (
                json.dumps(
                    {
                        "protocolVersion": 1,
                        "token": TOKEN,
                        "storeRoot": store_root,
                    }
                )
                + "\n"
            ).encode()
        )
        process.stdin.flush()
        ready = read_ready_line(process, timeout=10)
        port = ready["port"]

        # Cancellation during the first slow file.
        FixtureHandler.mode = "slow"
        status, first = request(
            port, f"/management/v1/models/{MODEL_ID}/download", "POST"
        )
        if status != 202:
            fail(f"download start returned {status}: {first!r}")
        check_job_shape(first)
        if first["state"] not in {"queued", "downloading"} or first["error"] is not None:
            fail(f"unexpected first job: {first!r}")
        job_id = first["jobId"]

        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            _, models = request(port, "/management/v1/models")
            entry = models["models"][0]
            if (
                entry["diskState"] == "downloading"
                and entry["download"]["downloadedBytes"] > 0
            ):
                break
            time.sleep(0.05)
        else:
            fail("the download did not report progress")

        expected_download = {
            "jobId": job_id,
            "state": "downloading",
            "downloadedBytes": entry["download"]["downloadedBytes"],
            "totalBytes": TOTAL_BYTES,
        }
        if entry["download"] != expected_download:
            fail(f"unexpected download summary: {entry['download']!r}")

        status, accepted = request(
            port, f"/management/v1/downloads/{job_id}", "DELETE"
        )
        if status != 202 or accepted["state"] not in {"downloading", "queued"}:
            fail(f"cancel request returned {status}: {accepted!r}")
        cancelled = terminal(port, job_id)
        if cancelled["state"] != "cancelled" or cancelled["error"] is not None:
            fail(f"unexpected cancelled job: {cancelled!r}")

        status, models = request(port, "/management/v1/models")
        entry = models["models"][0]
        if entry["diskState"] != "missing" or entry["download"] is not None:
            fail(f"cancelled download changed the catalog: {entry!r}")
        if staging_entries(store_root):
            fail(f"cancelled download left staging: {staging_entries(store_root)!r}")

        status, repeated = request(
            port, f"/management/v1/downloads/{job_id}", "DELETE"
        )
        if status != 200 or repeated["state"] != "cancelled":
            fail(f"terminal cancel returned {status}: {repeated!r}")

        # Verification failure on the first file, before any weights download.
        FixtureHandler.mode = "wrong"
        status, second = request(
            port, f"/management/v1/models/{MODEL_ID}/download", "POST"
        )
        if status != 202:
            fail(f"second download start returned {status}: {second!r}")
        check_job_shape(second)
        if second["jobId"] == job_id:
            fail("a retry reused a terminal job id")
        failed = terminal(port, second["jobId"])
        if failed["state"] != "failed":
            fail(f"unexpected verification job: {failed!r}")
        if failed["error"] is None or failed["error"]["code"] != "verification_failed":
            fail(f"unexpected verification error: {failed!r}")

        status, models = request(port, "/management/v1/models")
        entry = models["models"][0]
        if entry["diskState"] != "missing" or entry["download"] is not None:
            fail(f"failed download changed the catalog: {entry!r}")
        if staging_entries(store_root):
            fail(f"failed download left staging: {staging_entries(store_root)!r}")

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
        server.shutdown()
        server.server_close()
        shutil.rmtree(store_root, ignore_errors=True)

    print(
        "download check passed: progress, cancel cleanup, "
        "verification failure, terminal history"
    )


if __name__ == "__main__":
    check()
