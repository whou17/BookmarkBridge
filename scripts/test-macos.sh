#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MACOS_DIR="$ROOT_DIR/macos"
OUT_DIR="$MACOS_DIR/.build/direct-debug"

"$ROOT_DIR/scripts/build-macos.sh" debug

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/bookmarkbridge-clang-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

TEST_SOURCES=()
while IFS= read -r f; do TEST_SOURCES+=("$f"); done < <(find "$MACOS_DIR/Tests/BookmarkBridgeCoreTests" -name '*.swift' | sort)
TEST_SOURCES+=("$MACOS_DIR/Tests/TestRunner/main.swift")

echo "[test-macos] Building BookmarkBridgeTestRunner..."
swiftc -target arm64-apple-macosx13.0 -swift-version 5 -Onone -g \
  -I "$OUT_DIR" -L "$OUT_DIR" -lBookmarkBridgeCore \
  -Xlinker -rpath -Xlinker "$OUT_DIR" \
  -lsqlite3 -framework CoreServices -framework AppKit \
  -o "$OUT_DIR/BookmarkBridgeTestRunner" \
  "${TEST_SOURCES[@]}"

if [[ "${1:-}" == "--build-only" ]]; then
  exit 0
fi

echo "[test-macos] Running tests..."
BOOKMARK_BRIDGE_HOST_BIN="$OUT_DIR/BookmarkBridgeHost" "$OUT_DIR/BookmarkBridgeTestRunner"
