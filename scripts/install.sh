#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXT_ID="${1:-}"

if [[ -z "$EXT_ID" ]]; then
  cat <<'USAGE'
Usage: ./scripts/install.sh <CHROME_EXTENSION_ID>

Steps to get <CHROME_EXTENSION_ID>:
  1. Build the Chrome extension first (or let this script build it):
       cd chrome-extension && npm install && npm run build
  2. Open chrome://extensions in Google Chrome, enable "Developer mode",
     click "Load unpacked", and select the `chrome-extension/` folder.
  3. Copy the 32-character Extension ID shown on the card and pass it to:
       ./scripts/install.sh <CHROME_EXTENSION_ID>
USAGE
  exit 1
fi

if [[ ! "$EXT_ID" =~ ^[a-p]{32}$ ]]; then
  echo "[install] Warning: Extension ID '$EXT_ID' does not look like a standard 32-char Chrome extension ID (a-p)."
  echo "[install] Continuing anyway..."
fi

# 1. Build Chrome extension if needed
if [[ ! -f "$ROOT_DIR/chrome-extension/dist/background.js" ]]; then
  echo "[install] Building Chrome extension..."
  (cd "$ROOT_DIR/chrome-extension" && npm install && npm run build)
fi

# 2. Build & package BookmarkBridge.app
"$ROOT_DIR/scripts/package-app.sh"

# 3. Install .app into /Applications (or ~/Applications if /Applications is not writable)
INSTALL_BASE="/Applications"
if [[ ! -w "$INSTALL_BASE" ]]; then
  INSTALL_BASE="$HOME/Applications"
  mkdir -p "$INSTALL_BASE"
fi

DEST_APP="$INSTALL_BASE/BookmarkBridge.app"
rm -rf "$DEST_APP"
cp -R "$ROOT_DIR/dist/BookmarkBridge.app" "$DEST_APP"
HOST_BIN="$DEST_APP/Contents/MacOS/BookmarkBridgeHost"

# 4. Register Chrome Native Messaging Host manifest
NMH_DIR="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"
mkdir -p "$NMH_DIR"
MANIFEST_PATH="$NMH_DIR/com.bookmarkbridge.host.json"

cat > "$MANIFEST_PATH" <<EOF
{
  "name": "com.bookmarkbridge.host",
  "description": "BookmarkBridge Native Messaging Host (Chrome <-> BookmarkBridge.app UDS forwarder)",
  "path": "${HOST_BIN}",
  "type": "stdio",
  "allowed_origins": [
    "chrome-extension://${EXT_ID}/"
  ]
}
EOF

echo ""
echo "[install] Installation complete!"
echo "  App installed : $DEST_APP"
echo "  Host binary   : $HOST_BIN"
echo "  NMH manifest  : $MANIFEST_PATH"
echo ""
echo "Next steps:"
echo "  1. Open BookmarkBridge.app (open \"$DEST_APP\")"
echo "  2. Grant Full Disk Access in System Settings -> Privacy & Security -> Full Disk Access"
echo "  3. Reload the extension in chrome://extensions"
echo "  4. Optional: Run the safe Safari+iCloud probe before switching to Live Write mode:"
echo "       \"$HOST_BIN\" --safari-probe add"
