#!/usr/bin/env bash
# Build and package the Apple Silicon release archive.
#
# The archive has root-level executables, Swift resource bundles, and the
# back-deployed Swift runtime libraries for both executables. Abrys extracts
# the archive into one resource directory. Keep this layout stable.
#
# Usage: native/scripts/package-release.sh <tag> [output-directory]

set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "usage: $0 <tag> [output-directory]" >&2
    exit 2
fi

TAG="$1"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NATIVE="$ROOT/native"
OUT="${2:-$ROOT/dist/release}"
ARCHIVE_NAME="abrys-inference-${TAG}-macos-arm64.tar.gz"
ARCHIVE="$OUT/$ARCHIVE_NAME"
CHECKSUM="$ARCHIVE.sha256"

if ! printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-nightly\.[0-9]{8})?$'; then
    echo "error: the tag must look like v1.2.3 or v1.2.3-nightly.YYYYMMDD: $TAG" >&2
    exit 2
fi

BASE_VERSION="$(
    printf '%s' "$TAG" | sed -E 's/^v([0-9]+\.[0-9]+\.[0-9]+)(-nightly\.[0-9]{8})?$/\1/'
)"
if [ -z "$BASE_VERSION" ]; then
    echo "error: the tag has no base version: $TAG" >&2
    exit 2
fi

if [[ "$TAG" =~ -nightly\.([0-9]{8})$ ]]; then
    NIGHTLY_DATE="${BASH_REMATCH[1]}"
    if ! bun -e '
const date = process.argv[1] ?? "";
if (!/^[0-9]{8}$/.test(date)) process.exit(1);
const year = Number(date.slice(0, 4));
const month = Number(date.slice(4, 6));
const day = Number(date.slice(6, 8));
const leap = (year % 4 === 0 && year % 100 !== 0) || year % 400 === 0;
const days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
if (year < 1 || month < 1 || month > 12 || day < 1 || day > days[month - 1]) process.exit(1);
' "$NIGHTLY_DATE" >/dev/null 2>&1; then
        echo "error: the nightly date is not valid: $NIGHTLY_DATE" >&2
        exit 2
    fi
fi

PACKAGE_VERSION="$(
    bun -e 'const pkg = await Bun.file(process.argv[1]).json(); process.stdout.write(pkg.version)' \
        "$ROOT/package.json" 2>/dev/null || true
)"
if [ "$PACKAGE_VERSION" != "$BASE_VERSION" ]; then
    echo "error: package.json version is '$PACKAGE_VERSION', tag base is '$BASE_VERSION'" >&2
    exit 2
fi

WORKER_VERSION="$(
    sed -n 's/^public let nativeWorkerVersion = "\(.*\)"$/\1/p' \
        "$NATIVE/Sources/AbrysModels/Contract.swift"
)"
if [ "$WORKER_VERSION" != "$BASE_VERSION" ]; then
    echo "error: nativeWorkerVersion is '$WORKER_VERSION', tag base is '$BASE_VERSION'" >&2
    exit 2
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/abrys-inference-release.XXXXXX")"
cleanup() {
    rm -rf "$STAGE"
}
trap cleanup EXIT

echo "Building the native release products with $(
    xcodebuild -version 2>/dev/null | head -1
)"
swift build --package-path "$NATIVE" --force-resolved-versions -c release \
    --product abrys-worker
swift build --package-path "$NATIVE" --force-resolved-versions -c release \
    --product abrys-models
BIN="$(swift build --package-path "$NATIVE" --force-resolved-versions -c release \
    --show-bin-path)"

for executable in abrys-worker abrys-models; do
    if [ ! -f "$BIN/$executable" ]; then
        echo "error: the release build has no $executable" >&2
        exit 1
    fi
    install -m 755 "$BIN/$executable" "$STAGE/$executable"
done

BUNDLE_COUNT=0
for bundle in "$BIN"/*.bundle; do
    if [ ! -d "$bundle" ]; then
        continue
    fi
    cp -R "$bundle" "$STAGE/"
    BUNDLE_COUNT=$((BUNDLE_COUNT + 1))
done
if [ "$BUNDLE_COUNT" -eq 0 ]; then
    echo "error: the release build has no Swift resource bundles" >&2
    exit 1
fi
if [ ! -f "$STAGE/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" ]; then
    echo "error: the MLX Metal resource bundle is missing" >&2
    exit 1
fi
if [ ! -f "$STAGE/swift-transformers_Hub.bundle/Contents/Resources/gpt2_tokenizer_config.json" ]; then
    echo "error: the tokenizer resource bundle is missing" >&2
    exit 1
fi

LIBRARIES="$(
    xcrun swift-stdlib-tool --print --platform macosx \
        --scan-executable "$BIN/abrys-worker" \
        --scan-executable "$BIN/abrys-models" | sort -u
)"
LIBRARY_COUNT=0
while IFS= read -r library; do
    if [ -z "$library" ]; then
        continue
    fi
    if [ ! -f "$library" ]; then
        echo "error: a runtime library is missing: $library" >&2
        exit 1
    fi
    name="$(basename "$library")"
    if [ -e "$STAGE/$name" ]; then
        echo "error: the archive would contain two entries named $name" >&2
        exit 1
    fi
    install -m 755 "$library" "$STAGE/$name"
    LIBRARY_COUNT=$((LIBRARY_COUNT + 1))
done <<< "$LIBRARIES"

mkdir -p "$OUT"
rm -f "$ARCHIVE" "$CHECKSUM"

# Use a file list so every archive entry stays at the root of the archive.
LIST="$STAGE/archive-entries.txt"
(
    cd "$STAGE"
    ls -1 | grep -v '^archive-entries.txt$'
) > "$LIST"
COPYFILE_DISABLE=1 tar -czf "$ARCHIVE" -C "$STAGE" -T "$LIST"

HASH="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
printf '%s  %s\n' "$HASH" "$ARCHIVE_NAME" > "$CHECKSUM"

echo "Archive:  $ARCHIVE"
echo "SHA-256:  $HASH"
echo "Entries:  $(tar -tzf "$ARCHIVE" | wc -l | tr -d ' ')"
echo "Bundles:  $BUNDLE_COUNT"
echo "Libraries: $LIBRARY_COUNT"
tar -tzf "$ARCHIVE" | sed 's/^/  /'
