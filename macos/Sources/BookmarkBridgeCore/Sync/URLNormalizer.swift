import CryptoKit
import Foundation

public enum URLNormalizer {
    /// Safe URL normalization for cross-browser deduplication and comparison:
    /// - trims surrounding whitespace
    /// - lowercases scheme and host
    /// - removes default ports (:80 for http, :443 for https)
    /// - equates bare root path "/" and empty path "" (e.g. https://example.com/ == https://example.com)
    /// - strictly preserves non-root path, query string, and #fragment
    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard var components = URLComponents(string: trimmed) else {
            return trimmed
        }

        if let scheme = components.scheme?.lowercased() {
            components.scheme = scheme
        }
        if let host = components.host?.lowercased() {
            components.host = host
        }

        if let scheme = components.scheme, let port = components.port {
            if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) {
                components.port = nil
            }
        }

        if components.host != nil && components.percentEncodedPath == "/" {
            components.percentEncodedPath = ""
        }

        return components.string ?? trimmed
    }

    /// Computes SHA-256 hex digest of UTF-8 string.
    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    /// Computes SHA-256 hex digest of raw bytes.
    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Deterministic content hash excluding sibling order (order is merged independently at folder level).
    public static func contentHash(
        nodeType: BookmarkNodeType,
        title: String,
        url: String?,
        parentSyncId: String
    ) -> String {
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedURL = normalize(url) ?? ""
        let payload = "\(nodeType.rawValue)\u{1F}\(normalizedTitle)\u{1F}\(normalizedURL)\u{1F}\(parentSyncId)"
        return sha256Hex(payload)
    }
}
