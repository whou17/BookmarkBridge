import Foundation

public struct BackupMetadata: Codable, Equatable, Sendable {
    public let createdAt: TimeInterval
    public let reason: String
    public let chromeOpCount: Int
    public let safariOpCount: Int
    public let hasSafariPlist: Bool
    public let hasChromeSnapshot: Bool
}

/// Automatically snapshots Safari `Bookmarks.plist` and Chrome bookmark tree before
/// any write operation, maintaining a rolling window (default 30 backups).
public final class BackupManager: Sendable {
    public static var defaultBackupsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BookmarkBridge/backups")
    }

    public let backupsDirectory: URL
    public let maxBackups: Int

    public init(
        backupsDirectory: URL = BackupManager.defaultBackupsDirectory,
        maxBackups: Int = 30
    ) {
        self.backupsDirectory = backupsDirectory
        self.maxBackups = max(1, maxBackups)
    }

    @discardableResult
    public func createBackup(
        safariPlistURL: URL?,
        chromeSnapshot: BrowserSnapshot?,
        reason: String,
        chromeOpCount: Int = 0,
        safariOpCount: Int = 0,
        date: Date = Date()
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let baseName = formatter.string(from: date)
        var targetDir = backupsDirectory.appendingPathComponent(baseName)
        var suffix = 1
        while fm.fileExists(atPath: targetDir.path) {
            targetDir = backupsDirectory.appendingPathComponent("\(baseName)-\(suffix)")
            suffix += 1
        }
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        var hasSafari = false
        if let safariPlistURL, fm.fileExists(atPath: safariPlistURL.path) {
            let raw = try Data(contentsOf: safariPlistURL)
            try raw.write(to: targetDir.appendingPathComponent("Bookmarks.plist"), options: .atomic)
            hasSafari = true
        }

        var hasChrome = false
        if let chromeSnapshot {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let jsonData = try encoder.encode(chromeSnapshot)
            try jsonData.write(to: targetDir.appendingPathComponent("chrome_tree.json"), options: .atomic)
            hasChrome = true
        }

        let meta = BackupMetadata(
            createdAt: date.timeIntervalSince1970,
            reason: reason,
            chromeOpCount: chromeOpCount,
            safariOpCount: safariOpCount,
            hasSafariPlist: hasSafari,
            hasChromeSnapshot: hasChrome
        )
        let metaEncoder = JSONEncoder()
        metaEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let metaData = try metaEncoder.encode(meta)
        try metaData.write(to: targetDir.appendingPathComponent("metadata.json"), options: .atomic)

        try pruneOldBackups()
        return targetDir
    }

    public func listBackups() throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: backupsDirectory.path) else { return [] }
        let items = try fm.contentsOfDirectory(
            at: backupsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func pruneOldBackups() throws {
        let sorted = try listBackups()
        guard sorted.count > maxBackups else { return }
        let excess = sorted.count - maxBackups
        let fm = FileManager.default
        for oldDir in sorted.prefix(excess) {
            try? fm.removeItem(at: oldDir)
        }
    }
}
