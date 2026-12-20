#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MACOS_DIR="$ROOT_DIR/macos"
CONFIG="${1:-debug}" # debug | release
OUT_DIR="$MACOS_DIR/.build/direct-$CONFIG"

mkdir -p "$OUT_DIR"

SWIFT_FLAGS=(-target arm64-apple-macosx13.0 -swift-version 5)
if [[ "$CONFIG" == "release" ]]; then
  SWIFT_FLAGS+=(-O)
else
  SWIFT_FLAGS+=(-Onone -g)
fi

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/bookmarkbridge-clang-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH"

CORE_SOURCES=()
while IFS= read -r f; do CORE_SOURCES+=("$f"); done < <(find "$MACOS_DIR/Sources/BookmarkBridgeCore" -name '*.swift' | sort)

HOST_SOURCES=()
while IFS= read -r f; do HOST_SOURCES+=("$f"); done < <(find "$MACOS_DIR/Sources/BookmarkBridgeHost" -name '*.swift' | sort)

APP_SOURCES=()
while IFS= read -r f; do APP_SOURCES+=("$f"); done < <(find "$MACOS_DIR/Sources/BookmarkBridgeApp" -name '*.swift' | sort)

echo "[build-macos] Building BookmarkBridgeCore ($CONFIG)..."
swiftc "${SWIFT_FLAGS[@]}" \
  -parse-as-library \
  -emit-module -emit-module-path "$OUT_DIR/BookmarkBridgeCore.swiftmodule" \
  -emit-library -o "$OUT_DIR/libBookmarkBridgeCore.dylib" \
  -Xlinker -install_name -Xlinker "@rpath/libBookmarkBridgeCore.dylib" \
  -module-name BookmarkBridgeCore \
  -lsqlite3 -framework CoreServices -framework AppKit \
  "${CORE_SOURCES[@]}"

RPATH_FLAGS=(-Xlinker -rpath -Xlinker "@executable_path" -Xlinker -rpath -Xlinker "@executable_path/../Frameworks")
if [[ "$CONFIG" != "release" ]]; then
  RPATH_FLAGS+=(-Xlinker -rpath -Xlinker "$OUT_DIR")
fi

echo "[build-macos] Building BookmarkBridgeHost ($CONFIG)..."
swiftc "${SWIFT_FLAGS[@]}" \
  -I "$OUT_DIR" -L "$OUT_DIR" -lBookmarkBridgeCore \
  "${RPATH_FLAGS[@]}" \
  -lsqlite3 -framework CoreServices -framework AppKit \
  -o "$OUT_DIR/BookmarkBridgeHost" \
  "${HOST_SOURCES[@]}"

echo "[build-macos] Building BookmarkBridgeApp ($CONFIG)..."
swiftc "${SWIFT_FLAGS[@]}" \
  -parse-as-library \
  -I "$OUT_DIR" -L "$OUT_DIR" -lBookmarkBridgeCore \
  "${RPATH_FLAGS[@]}" \
  -lsqlite3 -framework CoreServices -framework AppKit -framework SwiftUI -framework ServiceManagement \
  -o "$OUT_DIR/BookmarkBridgeApp" \
  "${APP_SOURCES[@]}"

echo "[build-macos] Done -> $OUT_DIR"
