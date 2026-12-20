export type LogicalRoot = "ROOT_BAR" | "ROOT_MENU";
export type BookmarkNodeType = "folder" | "bookmark";

export interface BrowserBookmarkNode {
  nativeId: string;
  nodeType: BookmarkNodeType;
  title: string;
  url?: string;
  dateAdded?: number; // seconds since 1970
  children: BrowserBookmarkNode[];
}

export interface BrowserSnapshot {
  rootBarChildren: BrowserBookmarkNode[];
  rootMenuChildren: BrowserBookmarkNode[];
  observedAt: number; // seconds since 1970
  rootBarDateAdded?: number;
  rootMenuDateAdded?: number;
}

export interface BookmarkFingerprint {
  barDateAdded?: number;
  menuDateAdded?: number;
  totalCount: number;
  sampleDigest: string;
}

export interface HelloPayload {
  extensionId: string;
  instanceId: string;
  email?: string;
  gaiaId?: string;
  fingerprint: BookmarkFingerprint;
}

export interface BindProfilePayload {
  instanceId: string;
  email?: string;
  gaiaId?: string;
  fingerprint: BookmarkFingerprint;
}

export interface WelcomePayload {
  role: "active" | "standby";
  matchedProfileDir?: string;
  boundProfileDir?: string;
  boundProfileDisplayName?: string;
  boundProfileDirs?: string[];
  boundProfileDisplayNames?: string[];
}

export interface BookmarkEventRecord {
  kind: "created" | "changed" | "moved" | "removed";
  chromeId: string;
  timestamp: number; // seconds since 1970
}

export interface BookmarkEventsPayload {
  events: BookmarkEventRecord[];
  snapshot: BrowserSnapshot;
}

export type WirePatchOperation =
  | {
      op: "createFolder";
      syncId: string;
      parentSyncId: string;
      parentChromeId?: string;
      title: string;
      index?: number;
    }
  | {
      op: "createBookmark";
      syncId: string;
      parentSyncId: string;
      parentChromeId?: string;
      title: string;
      url: string;
      index?: number;
    }
  | {
      op: "update";
      syncId: string;
      chromeId: string;
      title: string;
      url?: string;
    }
  | {
      op: "move";
      syncId: string;
      chromeId: string;
      newParentSyncId: string;
      newParentChromeId?: string;
      index?: number;
    }
  | {
      op: "reorder";
      parentSyncId: string;
      parentChromeId?: string;
      orderedChildSyncIds: string[];
      orderedChildChromeIds: string[];
    }
  | {
      op: "delete";
      syncId: string;
      chromeId: string;
    };

export interface ApplyPatchPayload {
  operations: WirePatchOperation[];
}

export interface PatchAckPayload {
  ok: boolean;
  createdChromeIdBySyncId: Record<string, string>;
  snapshot?: BrowserSnapshot;
  error?: string;
}

export interface BridgeEnvelope<T = unknown> {
  type:
    | "hello"
    | "welcome"
    | "bind_profile"
    | "request_snapshot"
    | "tree_snapshot"
    | "bookmark_events"
    | "apply_patch"
    | "patch_ack";
  requestId: string;
  timestamp: number;
  payload: T;
}

export interface PopupStatusResponse {
  connected: boolean;
  role: "active" | "standby" | "disconnected";
  matchedProfileDir?: string;
  boundProfileDir?: string;
  boundProfileDisplayName?: string;
  boundProfileDirs?: string[];
  boundProfileDisplayNames?: string[];
  lastError?: string;
}
