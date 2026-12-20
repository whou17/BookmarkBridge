import type {
  BookmarkFingerprint,
  BrowserBookmarkNode,
  BrowserSnapshot,
  WirePatchOperation,
} from "./protocol.js";

export interface ChromeRoots {
  barId: string;
  menuId: string;
  barNode: chrome.bookmarks.BookmarkTreeNode;
  menuNode: chrome.bookmarks.BookmarkTreeNode;
}

type ExtendedBookmarkNode = chrome.bookmarks.BookmarkTreeNode & {
  folderType?: string;
};

/**
 * Locates Chrome's Bookmarks Bar and Other Bookmarks roots across all Chrome locales.
 */
export async function locateChromeRoots(): Promise<ChromeRoots> {
  const tree = await chrome.bookmarks.getTree();
  const root = tree[0];
  const children = (root?.children ?? []) as ExtendedBookmarkNode[];

  const barNode =
    children.find((n) => n.folderType === "bookmarks-bar") ??
    children.find((n) => n.id === "1") ??
    children[0];

  const menuNode =
    children.find((n) => n.folderType === "other") ??
    children.find((n) => n.id === "2") ??
    children[1];

  if (!barNode || !menuNode) {
    throw new Error("Could not locate Chrome bookmarks-bar and other root folders");
  }

  return {
    barId: barNode.id,
    menuId: menuNode.id,
    barNode,
    menuNode,
  };
}

function toBrowserNode(node: chrome.bookmarks.BookmarkTreeNode): BrowserBookmarkNode {
  const isBookmark = typeof node.url === "string" && node.url.length > 0;
  return {
    nativeId: node.id,
    nodeType: isBookmark ? "bookmark" : "folder",
    title: node.title ?? "",
    url: isBookmark ? node.url : undefined,
    dateAdded:
      typeof node.dateAdded === "number" ? node.dateAdded / 1000 : undefined,
    children: isBookmark ? [] : (node.children ?? []).map(toBrowserNode),
  };
}

export async function readChromeSnapshot(): Promise<BrowserSnapshot> {
  const roots = await locateChromeRoots();
  return {
    rootBarChildren: (roots.barNode.children ?? []).map(toBrowserNode),
    rootMenuChildren: (roots.menuNode.children ?? []).map(toBrowserNode),
    observedAt: Date.now() / 1000,
    rootBarDateAdded:
      typeof roots.barNode.dateAdded === "number"
        ? roots.barNode.dateAdded / 1000
        : undefined,
    rootMenuDateAdded:
      typeof roots.menuNode.dateAdded === "number"
        ? roots.menuNode.dateAdded / 1000
        : undefined,
  };
}

async function sha256Hex(input: string): Promise<string> {
  const bytes = new TextEncoder().encode(input);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

/**
 * Generates a lightweight fingerprint matching Chrome's on-disk Bookmarks JSON
 * so BookmarkBridge.app can pinpoint this profile even when not signed into Google.
 */
export async function computeBookmarkFingerprint(
  snapshot: BrowserSnapshot
): Promise<BookmarkFingerprint> {
  const samples: string[] = [];
  let totalCount = 0;

  const visit = (nodes: BrowserBookmarkNode[]) => {
    for (const node of nodes) {
      totalCount += 1;
      if (samples.length < 20) {
        samples.push(`${node.nativeId}|${node.nodeType}|${node.url ?? node.title}`);
      }
      if (node.children.length > 0) {
        visit(node.children);
      }
    }
  };

  visit(snapshot.rootBarChildren);
  visit(snapshot.rootMenuChildren);

  const sampleDigest = await sha256Hex(samples.join("\n"));
  return {
    barDateAdded: snapshot.rootBarDateAdded,
    menuDateAdded: snapshot.rootMenuDateAdded,
    totalCount,
    sampleDigest,
  };
}

/**
 * Applies topological patch operations from BookmarkBridge.app onto Chrome bookmarks,
 * including exact interleaved folder+bookmark ordering.
 */
export async function applyChromePatchOperations(
  operations: WirePatchOperation[]
): Promise<Record<string, string>> {
  const roots = await locateChromeRoots();
  const createdChromeIdBySyncId: Record<string, string> = {};

  const resolveParentId = (
    parentSyncId: string,
    parentChromeId?: string
  ): string => {
    if (parentSyncId === "ROOT_BAR") return roots.barId;
    if (parentSyncId === "ROOT_MENU") return roots.menuId;
    if (createdChromeIdBySyncId[parentSyncId]) {
      return createdChromeIdBySyncId[parentSyncId];
    }
    if (parentChromeId) return parentChromeId;
    throw new Error(`Unable to resolve Chrome parentId for ${parentSyncId}`);
  };

  const resolveNodeId = (syncId: string, chromeId?: string): string => {
    if (createdChromeIdBySyncId[syncId]) {
      return createdChromeIdBySyncId[syncId];
    }
    if (chromeId) return chromeId;
    throw new Error(`Unable to resolve Chrome node id for ${syncId}`);
  };

  for (const op of operations) {
    switch (op.op) {
      case "createFolder": {
        const parentId = resolveParentId(op.parentSyncId, op.parentChromeId);
        const created = await chrome.bookmarks.create({
          parentId,
          title: op.title,
          index: await clampIndex(parentId, op.index),
        });
        createdChromeIdBySyncId[op.syncId] = created.id;
        break;
      }

      case "createBookmark": {
        const parentId = resolveParentId(op.parentSyncId, op.parentChromeId);
        const created = await chrome.bookmarks.create({
          parentId,
          title: op.title,
          url: op.url,
          index: await clampIndex(parentId, op.index),
        });
        createdChromeIdBySyncId[op.syncId] = created.id;
        break;
      }

      case "update": {
        const id = resolveNodeId(op.syncId, op.chromeId);
        const changes: chrome.bookmarks.BookmarkChangesArg = { title: op.title };
        if (typeof op.url === "string") {
          changes.url = op.url;
        }
        await chrome.bookmarks.update(id, changes);
        break;
      }

      case "move": {
        const id = resolveNodeId(op.syncId, op.chromeId);
        const parentId = resolveParentId(
          op.newParentSyncId,
          op.newParentChromeId
        );
        const dest: chrome.bookmarks.BookmarkDestinationArg = { parentId };
        if (typeof op.index === "number" && op.index >= 0) {
          dest.index = await clampIndex(parentId, op.index);
        }
        await chrome.bookmarks.move(id, dest);
        break;
      }

      case "reorder": {
        const parentId = resolveParentId(op.parentSyncId, op.parentChromeId);
        const targetIds: string[] = [];
        for (let i = 0; i < op.orderedChildSyncIds.length; i++) {
          const sid = op.orderedChildSyncIds[i];
          const cid = createdChromeIdBySyncId[sid] ?? op.orderedChildChromeIds[i];
          if (cid) targetIds.push(cid);
        }
        await reorderChildrenExact(parentId, targetIds);
        break;
      }

      case "delete": {
        const id = resolveNodeId(op.syncId, op.chromeId);
        try {
          await chrome.bookmarks.removeTree(id);
        } catch {
          // Node may already have been deleted by parent removeTree or user.
        }
        break;
      }
    }
  }

  return createdChromeIdBySyncId;
}

async function clampIndex(
  parentId: string,
  desired?: number
): Promise<number | undefined> {
  if (typeof desired !== "number" || desired < 0) return undefined;
  const children = await chrome.bookmarks.getChildren(parentId);
  return Math.min(desired, children.length);
}

/**
 * Moves each child sequentially into its exact target index.
 * Chrome adjusts sibling indices on forward moves, so we check current index
 * before moving to avoid redundant API calls and off-by-one shifts.
 */
async function reorderChildrenExact(
  parentId: string,
  orderedChromeIds: string[]
): Promise<void> {
  for (let targetIdx = 0; targetIdx < orderedChromeIds.length; targetIdx++) {
    const id = orderedChromeIds[targetIdx];
    const currentChildren = await chrome.bookmarks.getChildren(parentId);
    const currentIdx = currentChildren.findIndex((c) => c.id === id);
    if (currentIdx === -1 || currentIdx === targetIdx) {
      continue;
    }
    // When moving an item forward within the same parent in Chrome's bookmarks API,
    // Chrome inserts BEFORE the given index in the pre-removal array unless adjusted.
    // Moving sequentially from index 0 -> N-1 guarantees targetIdx <= currentIdx,
    // so moving backward to targetIdx is always exact!
    await chrome.bookmarks.move(id, { parentId, index: targetIdx });
  }
}
