#!/usr/bin/env bash
set -euo pipefail

NMH_MANIFEST="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.bookmarkbridge.host.json"

if [[ -f "$NMH_MANIFEST" ]]; then
  rm -f "$NMH_MANIFEST"
  echo "[uninstall] Removed Native Messaging Host manifest: $NMH_MANIFEST"
else
  echo "[uninstall] Native Messaging Host manifest not found (already removed)."
fi

for APP_PATH in "/Applications/BookmarkBridge.app" "$HOME/Applications/BookmarkBridge.app"; do
  if [[ -d "$APP_PATH" ]]; then
    rm -rf "$APP_PATH"
    echo "[uninstall] Removed $APP_PATH"
  fi
done

echo "[uninstall] Note: Local sync state and backups in ~/Library/Application Support/BookmarkBridge/ were preserved."
echo "[uninstall] Delete that directory manually if you want to wipe all local backups and logs."
