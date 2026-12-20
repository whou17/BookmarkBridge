import {
  applyChromePatchOperations,
  computeBookmarkFingerprint,
  readChromeSnapshot,
} from "./bookmarks.js";
import type {
  ApplyPatchPayload,
  BindProfilePayload,
  BookmarkEventRecord,
  BookmarkEventsPayload,
  BridgeEnvelope,
  HelloPayload,
  PatchAckPayload,
  PopupStatusResponse,
  WelcomePayload,
} from "./protocol.js";

const HOST_NAME = "com.bookmarkbridge.host";
const INSTANCE_ID_KEY = "bookmarkbridge_instance_id";
const EVENT_DEBOUNCE_MS = 1500;
const ECHO_COOLDOWN_MS = 1500;

let port: chrome.runtime.Port | null = null;
let role: "active" | "standby" | "disconnected" = "disconnected";
let matchedProfileDir: string | undefined;
let boundProfileDir: string | undefined;
let boundProfileDisplayName: string | undefined;
let boundProfileDirs: string[] | undefined;
let boundProfileDisplayNames: string[] | undefined;
let lastError: string | undefined;

let isApplyingPatch = false;
let echoSuppressUntil = 0;
let pendingEvents: BookmarkEventRecord[] = [];
let debounceTimer: ReturnType<typeof setTimeout> | null = null;
let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
let reconnectBackoffMs = 2000;

async function getOrCreateInstanceId(): Promise<string> {
  const stored = await chrome.storage.local.get(INSTANCE_ID_KEY);
  const existing = stored[INSTANCE_ID_KEY];
  if (typeof existing === "string" && existing.length > 0) {
    return existing;
  }
  const created = crypto.randomUUID();
  await chrome.storage.local.set({ [INSTANCE_ID_KEY]: created });
  return created;
}

async function getProfileIdentity(): Promise<{
  email?: string;
  gaiaId?: string;
}> {
  try {
    const info = await chrome.identity.getProfileUserInfo({
      accountStatus: "ANY" as chrome.identity.AccountStatus,
    });
    return {
      email: info.email || undefined,
      gaiaId: info.id || undefined,
    };
  } catch {
    return {};
  }
}

function makeEnvelope<T>(
  type: BridgeEnvelope["type"],
  payload: T,
  requestId: string = crypto.randomUUID()
): BridgeEnvelope<T> {
  return {
    type,
    requestId,
    timestamp: Date.now() / 1000,
    payload,
  };
}

function sendToHost<T>(envelope: BridgeEnvelope<T>): boolean {
  if (!port) return false;
  try {
    port.postMessage(envelope);
    return true;
  } catch (err) {
    lastError = err instanceof Error ? err.message : String(err);
    disconnectCleanup();
    return false;
  }
}

function disconnectCleanup(): void {
  port = null;
  role = "disconnected";
  updateBadge();
}

function updateBadge(): void {
  if (role === "active") {
    void chrome.action.setBadgeText({ text: "" });
  } else if (role === "standby") {
    void chrome.action.setBadgeText({ text: "…" });
    void chrome.action.setBadgeBackgroundColor({ color: "#FF9F0A" });
  } else {
    void chrome.action.setBadgeText({ text: "!" });
    void chrome.action.setBadgeBackgroundColor({ color: "#8E8E93" });
  }
}

async function buildHelloPayload(): Promise<HelloPayload> {
  const [instanceId, identity, snapshot] = await Promise.all([
    getOrCreateInstanceId(),
    getProfileIdentity(),
    readChromeSnapshot(),
  ]);
  const fingerprint = await computeBookmarkFingerprint(snapshot);
  return {
    extensionId: chrome.runtime.id,
    instanceId,
    email: identity.email,
    gaiaId: identity.gaiaId,
    fingerprint,
  };
}

function scheduleReconnect(): void {
  if (reconnectTimer !== null) return;
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    reconnectBackoffMs = Math.min(reconnectBackoffMs * 2, 30000);
    void connectNativeHost();
  }, reconnectBackoffMs);
}

async function connectNativeHost(): Promise<void> {
  if (port) return;
  if (reconnectTimer !== null) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }

  try {
    const newPort = chrome.runtime.connectNative(HOST_NAME);
    port = newPort;
    lastError = undefined;

    newPort.onMessage.addListener((raw: unknown) => {
      void handleHostMessage(raw as BridgeEnvelope);
    });

    newPort.onDisconnect.addListener(() => {
      const errMsg = chrome.runtime.lastError?.message;
      if (errMsg) {
        lastError = errMsg;
      }
      disconnectCleanup();
      scheduleReconnect();
    });

    const hello = await buildHelloPayload();
    sendToHost(makeEnvelope("hello", hello));
  } catch (err) {
    lastError = err instanceof Error ? err.message : String(err);
    disconnectCleanup();
    scheduleReconnect();
  }
}

async function handleHostMessage(msg: BridgeEnvelope): Promise<void> {
  if (!msg || typeof msg.type !== "string") return;

  switch (msg.type) {
    case "welcome": {
      const payload = msg.payload as WelcomePayload;
      role = payload.role;
      matchedProfileDir = payload.matchedProfileDir;
      boundProfileDir = payload.boundProfileDir;
      boundProfileDisplayName = payload.boundProfileDisplayName;
      boundProfileDirs = payload.boundProfileDirs;
      boundProfileDisplayNames = payload.boundProfileDisplayNames;
      lastError = undefined;
      reconnectBackoffMs = 2000;
      updateBadge();
      break;
    }

    case "request_snapshot": {
      const snapshot = await readChromeSnapshot();
      sendToHost(makeEnvelope("tree_snapshot", snapshot, msg.requestId));
      break;
    }

    case "apply_patch": {
      const payload = msg.payload as ApplyPatchPayload;
      isApplyingPatch = true;
      try {
        const createdMap = await applyChromePatchOperations(payload.operations);
        const snapshot = await readChromeSnapshot();
        const ack: PatchAckPayload = {
          ok: true,
          createdChromeIdBySyncId: createdMap,
          snapshot,
        };
        sendToHost(makeEnvelope("patch_ack", ack, msg.requestId));
      } catch (err) {
        const ack: PatchAckPayload = {
          ok: false,
          createdChromeIdBySyncId: {},
          error: err instanceof Error ? err.message : String(err),
        };
        sendToHost(makeEnvelope("patch_ack", ack, msg.requestId));
      } finally {
        echoSuppressUntil = Date.now() + ECHO_COOLDOWN_MS;
        isApplyingPatch = false;
      }
      break;
    }
  }
}

function recordBookmarkEvent(
  kind: BookmarkEventRecord["kind"],
  chromeId: string
): void {
  if (isApplyingPatch || Date.now() < echoSuppressUntil) {
    return;
  }

  pendingEvents.push({
    kind,
    chromeId,
    timestamp: Date.now() / 1000,
  });

  if (!port) {
    void connectNativeHost();
  }

  if (debounceTimer !== null) {
    clearTimeout(debounceTimer);
  }

  // Calm debounce: bookmark changes are infrequent, so aggregate bursts into one sync push.
  debounceTimer = setTimeout(() => {
    debounceTimer = null;
    void flushPendingEvents();
  }, EVENT_DEBOUNCE_MS);
}

async function flushPendingEvents(): Promise<void> {
  if (pendingEvents.length === 0) return;
  if (role !== "active") {
    pendingEvents = [];
    return;
  }

  const batch = pendingEvents;
  pendingEvents = [];

  try {
    const snapshot = await readChromeSnapshot();
    const payload: BookmarkEventsPayload = {
      events: batch,
      snapshot,
    };
    sendToHost(makeEnvelope("bookmark_events", payload));
  } catch (err) {
    lastError = err instanceof Error ? err.message : String(err);
  }
}

// Event-driven bookmark listeners (zero periodic polling).
chrome.bookmarks.onCreated.addListener((id) => recordBookmarkEvent("created", id));
chrome.bookmarks.onChanged.addListener((id) => recordBookmarkEvent("changed", id));
chrome.bookmarks.onMoved.addListener((id) => recordBookmarkEvent("moved", id));
chrome.bookmarks.onRemoved.addListener((id) => recordBookmarkEvent("removed", id));
chrome.bookmarks.onChildrenReordered.addListener((id) =>
  recordBookmarkEvent("moved", id)
);

// Lifecycle wakeups
chrome.runtime.onStartup.addListener(() => {
  void connectNativeHost();
});

chrome.runtime.onInstalled.addListener(() => {
  void connectNativeHost();
});

// Popup communication
chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (!message || typeof message.cmd !== "string") return false;

  if (message.cmd === "get_status") {
    if (!port) {
      void connectNativeHost();
    }
    const status: PopupStatusResponse = {
      connected: port !== null,
      role,
      matchedProfileDir,
      boundProfileDir,
      boundProfileDisplayName,
      boundProfileDirs,
      boundProfileDisplayNames,
      lastError,
    };
    sendResponse(status);
    return false;
  }

  if (message.cmd === "bind_current_profile") {
    void (async () => {
      if (!port) {
        await connectNativeHost();
      }
      const hello = await buildHelloPayload();
      const bindPayload: BindProfilePayload = {
        instanceId: hello.instanceId,
        email: hello.email,
        gaiaId: hello.gaiaId,
        fingerprint: hello.fingerprint,
      };
      const sent = sendToHost(makeEnvelope("bind_profile", bindPayload));
      sendResponse({ ok: sent });
    })();
    return true;
  }

  if (message.cmd === "reconnect") {
    reconnectBackoffMs = 2000;
    void connectNativeHost().then(() => sendResponse({ ok: true }));
    return true;
  }

  return false;
});

// Initial connection when service worker starts.
void connectNativeHost();
