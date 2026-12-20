import Darwin
import Foundation

public enum BridgeMessageType: String, Codable, Equatable, Sendable {
    case hello
    case welcome
    case bindProfile = "bind_profile"
    case requestSnapshot = "request_snapshot"
    case treeSnapshot = "tree_snapshot"
    case bookmarkEvents = "bookmark_events"
    case applyPatch = "apply_patch"
    case patchAck = "patch_ack"
}

public struct BookmarkFingerprint: Codable, Equatable, Sendable {
    public var barDateAdded: TimeInterval?
    public var menuDateAdded: TimeInterval?
    public var totalCount: Int
    public var sampleDigest: String

    public init(
        barDateAdded: TimeInterval? = nil,
        menuDateAdded: TimeInterval? = nil,
        totalCount: Int,
        sampleDigest: String
    ) {
        self.barDateAdded = barDateAdded
        self.menuDateAdded = menuDateAdded
        self.totalCount = totalCount
        self.sampleDigest = sampleDigest
    }
}

public struct HelloPayload: Codable, Equatable, Sendable {
    public var extensionId: String
    public var instanceId: String
    public var email: String?
    public var gaiaId: String?
    public var fingerprint: BookmarkFingerprint

    public init(
        extensionId: String,
        instanceId: String,
        email: String? = nil,
        gaiaId: String? = nil,
        fingerprint: BookmarkFingerprint
    ) {
        self.extensionId = extensionId
        self.instanceId = instanceId
        self.email = email
        self.gaiaId = gaiaId
        self.fingerprint = fingerprint
    }
}

public struct BindProfilePayload: Codable, Equatable, Sendable {
    public var instanceId: String
    public var email: String?
    public var gaiaId: String?
    public var fingerprint: BookmarkFingerprint

    public init(
        instanceId: String,
        email: String? = nil,
        gaiaId: String? = nil,
        fingerprint: BookmarkFingerprint
    ) {
        self.instanceId = instanceId
        self.email = email
        self.gaiaId = gaiaId
        self.fingerprint = fingerprint
    }
}

public enum ClientRole: String, Codable, Equatable, Sendable {
    case active
    case standby
}

public struct WelcomePayload: Codable, Equatable, Sendable {
    public var role: ClientRole
    public var matchedProfileDir: String?
    public var boundProfileDir: String?
    public var boundProfileDisplayName: String?
    public var boundProfileDirs: [String]?
    public var boundProfileDisplayNames: [String]?

    public init(
        role: ClientRole,
        matchedProfileDir: String? = nil,
        boundProfileDir: String? = nil,
        boundProfileDisplayName: String? = nil,
        boundProfileDirs: [String]? = nil,
        boundProfileDisplayNames: [String]? = nil
    ) {
        self.role = role
        self.matchedProfileDir = matchedProfileDir
        self.boundProfileDir = boundProfileDir
        self.boundProfileDisplayName = boundProfileDisplayName
        self.boundProfileDirs = boundProfileDirs
        self.boundProfileDisplayNames = boundProfileDisplayNames
    }
}

public struct EmptyPayload: Codable, Equatable, Sendable {
    public init() {}
}

public struct BookmarkEventRecord: Codable, Equatable, Sendable {
    public var kind: String
    public var chromeId: String
    public var timestamp: TimeInterval

    public init(kind: String, chromeId: String, timestamp: TimeInterval) {
        self.kind = kind
        self.chromeId = chromeId
        self.timestamp = timestamp
    }
}

public struct BookmarkEventsPayload: Codable, Equatable, Sendable {
    public var events: [BookmarkEventRecord]
    public var snapshot: BrowserSnapshot

    public init(events: [BookmarkEventRecord], snapshot: BrowserSnapshot) {
        self.events = events
        self.snapshot = snapshot
    }
}

public struct WirePatchOperation: Codable, Equatable, Sendable {
    public var op: String
    public var syncId: String?
    public var chromeId: String?
    public var parentSyncId: String?
    public var parentChromeId: String?
    public var newParentSyncId: String?
    public var newParentChromeId: String?
    public var title: String?
    public var url: String?
    public var index: Int?
    public var orderedChildSyncIds: [String]?
    public var orderedChildChromeIds: [String]?

    public static func from(
        _ operation: PatchOperation,
        syncIdToChromeId: [String: String]
    ) -> WirePatchOperation {
        switch operation {
        case .createFolder(let syncId, let parentSyncId, let title, let index):
            return WirePatchOperation(
                op: "createFolder",
                syncId: syncId,
                parentSyncId: parentSyncId,
                parentChromeId: syncIdToChromeId[parentSyncId],
                title: title,
                index: index
            )
        case .createBookmark(let syncId, let parentSyncId, let title, let url, let index):
            return WirePatchOperation(
                op: "createBookmark",
                syncId: syncId,
                parentSyncId: parentSyncId,
                parentChromeId: syncIdToChromeId[parentSyncId],
                title: title,
                url: url,
                index: index
            )
        case .update(let syncId, let title, let url):
            return WirePatchOperation(
                op: "update",
                syncId: syncId,
                chromeId: syncIdToChromeId[syncId],
                title: title,
                url: url
            )
        case .move(let syncId, let newParentSyncId, let index):
            return WirePatchOperation(
                op: "move",
                syncId: syncId,
                chromeId: syncIdToChromeId[syncId],
                newParentSyncId: newParentSyncId,
                newParentChromeId: syncIdToChromeId[newParentSyncId],
                index: index
            )
        case .reorder(let parentSyncId, let orderedChildSyncIds):
            return WirePatchOperation(
                op: "reorder",
                parentSyncId: parentSyncId,
                parentChromeId: syncIdToChromeId[parentSyncId],
                orderedChildSyncIds: orderedChildSyncIds,
                orderedChildChromeIds: orderedChildSyncIds.map { syncIdToChromeId[$0] ?? "" }
            )
        case .delete(let syncId):
            return WirePatchOperation(
                op: "delete",
                syncId: syncId,
                chromeId: syncIdToChromeId[syncId]
            )
        }
    }
}

public struct ApplyPatchPayload: Codable, Equatable, Sendable {
    public var operations: [WirePatchOperation]

    public init(operations: [WirePatchOperation]) {
        self.operations = operations
    }
}

public struct PatchAckPayload: Codable, Equatable, Sendable {
    public var ok: Bool
    public var createdChromeIdBySyncId: [String: String]
    public var snapshot: BrowserSnapshot?
    public var error: String?

    public init(
        ok: Bool,
        createdChromeIdBySyncId: [String: String] = [:],
        snapshot: BrowserSnapshot? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.createdChromeIdBySyncId = createdChromeIdBySyncId
        self.snapshot = snapshot
        self.error = error
    }
}

public struct BridgeEnvelope<Payload: Codable>: Codable {
    public var type: BridgeMessageType
    public var requestId: String
    public var timestamp: TimeInterval
    public var payload: Payload

    public init(
        type: BridgeMessageType,
        requestId: String = UUID().uuidString,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        payload: Payload
    ) {
        self.type = type
        self.requestId = requestId
        self.timestamp = timestamp
        self.payload = payload
    }
}

public struct BridgeEnvelopeHeader: Codable, Sendable {
    public var type: BridgeMessageType
    public var requestId: String
    public var timestamp: TimeInterval
}

/// 4-byte little-endian length-prefixed framing compatible with Chrome Native Messaging and UDS.
/// Uses blocking POSIX read/write calls so idle connections consume 0% CPU.
public enum FramedJSONChannel {
    public static let maxFrameBytes: UInt32 = 16 * 1024 * 1024 // 16 MB guard

    public static func readFrame(from fd: Int32) -> Data? {
        guard let header = readExact(fd: fd, count: 4) else { return nil }
        let length = header.withUnsafeBytes { ptr -> UInt32 in
            ptr.load(as: UInt32.self).littleEndian
        }
        guard length > 0, length <= maxFrameBytes else { return nil }
        return readExact(fd: fd, count: Int(length))
    }

    @discardableResult
    public static func writeFrame(_ payload: Data, to fd: Int32) -> Bool {
        guard payload.count <= Int(maxFrameBytes) else { return false }
        var leLen = UInt32(payload.count).littleEndian
        var framed = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: &leLen) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return writeAll(fd: fd, data: framed)
    }

    public static func encodeEnvelope<T: Codable>(_ envelope: BridgeEnvelope<T>) throws -> Data {
        try JSONEncoder().encode(envelope)
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var buffer = Data(count: count)
        var totalRead = 0
        while totalRead < count {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: totalRead), count - totalRead)
            }
            if n > 0 {
                totalRead += n
            } else if n == 0 {
                return nil // EOF
            } else {
                if errno == EINTR { continue }
                return nil
            }
        }
        return buffer
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        var totalWritten = 0
        let count = data.count
        while totalWritten < count {
            let n = data.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: totalWritten), count - totalWritten)
            }
            if n > 0 {
                totalWritten += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}
