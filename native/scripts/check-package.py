#!/usr/bin/env python3
"""Verify a packaged Abrys Inference release archive offline.

The check extracts the archive into a temporary directory and never downloads
model weights. It checks the root layout, the Mach-O dependencies, the Metal
resource bundle, and the worker, model, and download contracts. It also forces
the bundled Swift runtime libraries to load through DYLD_LIBRARY_PATH.
"""

import argparse
import json
import os
import re
import selectors
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

EXECUTABLES = ("abrys-worker", "abrys-models")
REQUIRED_BUNDLES = {
    "mlx-swift_Cmlx.bundle": "Contents/Resources/default.metallib",
    "swift-transformers_Hub.bundle": "Contents/Resources/gpt2_tokenizer_config.json",
}
MINIMUM_MACOS = (14, 0)
ARCHIVE_NAME = re.compile(
    r"abrys-inference-v[0-9]+\.[0-9]+\.[0-9]+(?:[-.][0-9A-Za-z.-]+)?-macos-arm64\.tar\.gz"
)
MAX_MEMBERS = 10_000
MAX_EXTRACTED_BYTES = 1 << 30


def fail(message):
    raise SystemExit(f"package check failed: {message}")


def extract_archive(archive, root):
    """Validate the tar entries before extraction. Allow files and directories only."""
    try:
        with tarfile.open(archive, "r:gz") as tar:
            members = tar.getmembers()
            if len(members) > MAX_MEMBERS:
                fail(f"the archive has too many entries: {len(members)}")
            seen = set()
            total = 0
            for member in members:
                name = member.name
                if not name or Path(name).is_absolute() or ".." in Path(name).parts:
                    fail(f"the archive has an unsafe path: {name!r}")
                if name in seen:
                    fail(f"the archive has a duplicate entry: {name}")
                seen.add(name)
                if member.issym() or member.islnk():
                    fail(f"the archive has a link: {name}")
                if not (member.isfile() or member.isdir()):
                    fail(f"the archive has a special file: {name}")
                if member.isfile():
                    total += member.size
                    if total > MAX_EXTRACTED_BYTES:
                        fail("the archive is too large when extracted")
            tar.extractall(path=root, members=members, filter="data")
    except (tarfile.TarError, EOFError) as error:
        fail(f"the archive is not a valid gzip tar: {error}")


def run(command, cwd, env=None):
    result = subprocess.run(
        [str(part) for part in command],
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if result.returncode != 0:
        fail(
            f"{' '.join(str(part) for part in command)} returned "
            f"{result.returncode}:\n{result.stdout}{result.stderr}"
        )
    return result.stdout


def build_target(executable):
    output = run(["xcrun", "vtool", "-show-build", executable], executable.parent)
    platform = None
    minos = None
    for line in output.splitlines():
        parts = line.split()
        if parts[:1] == ["platform"]:
            platform = parts[1]
        elif parts[:1] == ["minos"]:
            minos = parts[1]
        elif parts[:1] == ["version"] and minos is None:
            minos = parts[1]
    if platform is None or minos is None:
        fail(f"{executable.name} has no macOS build version")
    try:
        version = tuple(int(part) for part in minos.split(".")[:2])
    except ValueError:
        fail(f"{executable.name} has an invalid minimum macOS version: {minos}")
    return platform, version, minos


def rpaths(executable):
    output = run(["dyld_info", "-dependents", executable], executable.parent)
    in_rpaths = False
    for line in output.splitlines():
        line = line.strip()
        if line.startswith("-rpaths:"):
            in_rpaths = True
            continue
        if in_rpaths and line:
            yield line


def dependencies(executable):
    output = run(["dyld_info", "-dependents", executable], executable.parent)
    in_dylibs = False
    for line in output.splitlines():
        line = line.strip()
        if line.startswith("-linked_dylibs:"):
            in_dylibs = True
            continue
        if line.startswith("-rpaths:"):
            break
        if not in_dylibs or not line:
            continue
        if line.startswith("weak-link "):
            line = line[len("weak-link ") :].strip()
        if line.startswith(("@rpath/", "@loader_path/")):
            yield line
        elif line.startswith("/") and not line.startswith(("/usr/lib/", "/System/")):
            fail(f"{executable.name} depends on a build path: {line}")


def check_layout(root):
    entries = sorted(os.listdir(root))
    if "abrys-worker" not in entries or "abrys-models" not in entries:
        fail(f"the archive has no root-level executables: {entries!r}")

    for name in EXECUTABLES:
        path = root / name
        if not path.is_file():
            fail(f"{name} is not a file")
        if not os.access(path, os.X_OK):
            fail(f"{name} is not executable")
        archs = run(["lipo", "-archs", path], root).strip()
        if archs != "arm64":
            fail(f"{name} has the wrong architecture: {archs}")
        platform, version, minos = build_target(path)
        if platform != "MACOS":
            fail(f"{name} targets {platform}, not macOS")
        if version > MINIMUM_MACOS:
            fail(f"{name} requires macOS {minos}; the release supports macOS 14.0")

    for bundle, resource in REQUIRED_BUNDLES.items():
        path = root / bundle
        if not path.is_dir():
            fail(f"the {bundle} resource bundle is missing")
        if not (path / resource).is_file():
            fail(f"{bundle} has no {resource}")

    for entry in entries:
        path = root / entry
        if path.is_dir() and not entry.endswith(".bundle"):
            fail(f"the archive has a wrapper directory: {entry}")

    return entries


def reported_libraries(root):
    output = run(
        [
            "xcrun",
            "swift-stdlib-tool",
            "--print",
            "--platform",
            "macosx",
            "--scan-executable",
            root / "abrys-worker",
            "--scan-executable",
            root / "abrys-models",
        ],
        root,
    )
    return sorted(
        {line.strip().rsplit("/", 1)[-1] for line in output.splitlines() if line.strip()}
    )


def check_dependencies(root):
    expected = set(reported_libraries(root))
    linked = {}
    for name in EXECUTABLES:
        entries = list(dependencies(root / name))
        linked[name] = sorted({entry.rsplit("/", 1)[-1] for entry in entries})
        expected.update(linked[name])
        if any(entry.startswith("@rpath/") for entry in entries):
            if "@loader_path" not in set(rpaths(root / name)):
                fail(f"{name} has an @rpath dependency but no @loader_path rpath")
    if not expected:
        fail("the executables have no runtime libraries")
    for name in sorted(expected):
        path = root / name
        if not path.is_file():
            fail(f"the archive has no {name} for a runtime dependency")
        run(["codesign", "--verify", "--strict", path], root)
    return sorted(expected), linked


def start_ready(process, timeout):
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    deadline = time.monotonic() + timeout
    data = b""
    while b"\n" not in data:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            fail("timed out waiting for the worker ready frame")
        if not selector.select(remaining):
            fail("timed out waiting for the worker ready frame")
        chunk = os.read(process.stdout.fileno(), 4096)
        if not chunk:
            fail("the worker exited before the ready frame")
        data += chunk
    return json.loads(data.split(b"\n", 1)[0])


def check_bundled_libraries_load(root, libraries):
    """Force dyld to load the bundled copies and read the loaded paths."""
    store = tempfile.mkdtemp(prefix="abrys-package-store-")
    log = tempfile.NamedTemporaryFile(
        prefix="abrys-dyld-", suffix=".log", delete=False
    )
    process = None
    try:
        environment = {
            **os.environ,
            "DYLD_LIBRARY_PATH": str(root),
            "DYLD_FALLBACK_LIBRARY_PATH": str(root),
            "DYLD_PRINT_LIBRARIES": "1",
        }
        with log:
            process = subprocess.Popen(
                [str(root / "abrys-worker")],
                cwd=root,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=log,
                env=environment,
            )
            process.stdin.write(
                (
                    json.dumps(
                        {
                            "protocolVersion": 1,
                            "token": "package-check-token",
                            "storeRoot": store,
                        }
                    )
                    + "\n"
                ).encode()
            )
            process.stdin.flush()
            start_ready(process, timeout=10)
            process.stdin.close()
            return_code = process.wait(timeout=10)
            if return_code != 0:
                fail(f"the worker exited with {return_code} in the dyld check")
        loaded = Path(log.name).read_text(errors="replace")
        for name in libraries:
            expected = str(root / name)
            if expected not in loaded:
                fail(f"dyld did not load the bundled {name}:\n{loaded}")
        print(
            "  bundled libraries loaded: " + ", ".join(libraries)
        )
    finally:
        if process is not None and process.poll() is None:
            process.kill()
            process.wait()
        os.unlink(log.name)
        shutil.rmtree(store, ignore_errors=True)


def check_contracts(root):
    native_scripts = Path(__file__).resolve().parent
    environment = {**os.environ, "PYTHONDONTWRITEBYTECODE": "1"}
    checks = [
        ("worker", native_scripts / "check-worker.py", str(root / "abrys-worker")),
        ("downloads", native_scripts / "check-downloads.py", str(root / "abrys-worker")),
        ("models", native_scripts / "check-models.py", str(root / "abrys-models")),
    ]
    for name, script, binary in checks:
        print(f"  running the {name} contract check")
        output = run([sys.executable, script, binary], root, environment)
        print("  " + output.strip().replace("\n", "\n  "))

    print("  running the contract checks with the bundled Swift runtime libraries")
    with_runtime = {
        **environment,
        "DYLD_LIBRARY_PATH": str(root),
        "DYLD_FALLBACK_LIBRARY_PATH": str(root),
    }
    for name, script, binary in checks:
        output = run([sys.executable, script, binary], root, with_runtime)
        print("  " + output.strip().replace("\n", "\n  "))


def check(archive):
    archive = Path(archive).resolve()
    if not archive.is_file():
        fail(f"the archive is missing: {archive}")
    name = archive.name
    if not ARCHIVE_NAME.fullmatch(name):
        fail(f"the archive name is not a versioned Apple Silicon name: {name}")

    work = tempfile.mkdtemp(prefix="abrys-package-check-")
    try:
        root = Path(work).resolve()
        extract_archive(archive, root)
        entries = check_layout(root)
        print(f"layout: {', '.join(entries)}")
        libraries, linked = check_dependencies(root)
        print("runtime libraries: " + ", ".join(libraries))
        check_bundled_libraries_load(root, linked["abrys-worker"])
        check_contracts(root)
    finally:
        shutil.rmtree(work, ignore_errors=True)

    print(f"package check passed: {name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("archive")
    check(parser.parse_args().archive)
