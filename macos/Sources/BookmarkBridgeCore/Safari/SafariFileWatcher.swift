import AppKit
import CoreServices
import Foundation

/// Zero-polling directory-level FSEvents watcher for `~/Library/Safari/Bookmarks.plist`.
/// Features:
/// - Immune to atomic temp-file + rename replacement (watches parent directory)
/// - Calm configurable debounce (default 5s) to coalesce iCloud batch writes & keep CPU ~0%
/// - Echo suppression cooldown + SHA-256 hash check to ignore our own writes
/// - 10s macOS sleep/wake grace period so cloud sync finishes settling after wake
public final class SafariFileWatcher {
    public let plistURL: URL
    public let debounceInterval: TimeInterval
    public let wakeGracePeriod: TimeInterval

    private let queue = DispatchQueue(label: "com.bookmarkbridge.safari.fsevents", qos: .utility)
    private let stateLock = NSLock()
    private var streamRef: FSEventStreamRef?
    private var debounceWorkItem: DispatchWorkItem?
    private var suppressUntil: Date = .distantPast
    private var lastWrittenHash: String?
    private var wakeObserver: NSObjectProtocol?

    public var onChangeDetected: (() -> Void)?

    public init(
        plistURL: URL = SafariPlistStore.defaultPlistURL,
        debounceInterval: TimeInterval = 5.0,
        wakeGracePeriod: TimeInterval = 10.0
    ) {
        self.plistURL = plistURL
        self.debounceInterval = debounceInterval
        self.wakeGracePeriod = wakeGracePeriod
    }

    deinit {
        stop()
    }

    public func start() {
        stateLock.lock()
        if streamRef != nil {
            stateLock.unlock()
            return
        }

        let directoryPath = plistURL.deletingLastPathComponent().path as CFString
        let pathsToWatch = [directoryPath] as CFArray

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            nil,
            SafariFileWatcher.fsEventsCallback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0, // Kernel-level latency coalescing (1s) for ultra-low CPU wakeups
            flags
        ) else {
            stateLock.unlock()
            return
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        streamRef = stream

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.extendSuppression(seconds: self.wakeGracePeriod)
        }
        stateLock.unlock()
    }

    public func stop() {
        stateLock.lock()
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }
        guard let stream = streamRef else {
            stateLock.unlock()
            return
        }
        streamRef = nil
        stateLock.unlock()

        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// Marks an expected self-write so FSEvents ignores echo notifications.
    public func recordSelfWrite(sha256: String, cooldownSeconds: TimeInterval = 2.5) {
        stateLock.lock()
        lastWrittenHash = sha256
        let until = Date().addingTimeInterval(cooldownSeconds)
        if until > suppressUntil {
            suppressUntil = until
        }
        stateLock.unlock()
    }

    public func extendSuppression(seconds: TimeInterval) {
        stateLock.lock()
        let until = Date().addingTimeInterval(seconds)
        if until > suppressUntil {
            suppressUntil = until
        }
        stateLock.unlock()
    }

    private func handleFSEventPaths(_ paths: [String]) {
        let targetName = plistURL.lastPathComponent
        let matchesTarget = paths.contains { URL(fileURLWithPath: $0).lastPathComponent == targetName }
        guard matchesTarget else { return }

        stateLock.lock()
        let now = Date()
        let remainingSuppress = suppressUntil.timeIntervalSince(now)
        let delay = max(debounceInterval, remainingSuppress > 0 ? remainingSuppress + 1.0 : debounceInterval)

        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.fireIfHashChanged()
        }
        debounceWorkItem = work
        stateLock.unlock()

        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func fireIfHashChanged() {
        stateLock.lock()
        let expectedHash = lastWrittenHash
        stateLock.unlock()

        if let expectedHash,
           let data = try? Data(contentsOf: plistURL),
           URLNormalizer.sha256Hex(data) == expectedHash {
            // File content matches our own last write -> suppress echo.
            return
        }

        onChangeDetected?()
    }

    private static let fsEventsCallback: FSEventStreamCallback = {
        _, clientInfo, numEvents, eventPaths, _, _ in
        guard let clientInfo else { return }
        let watcher = Unmanaged<SafariFileWatcher>.fromOpaque(clientInfo).takeUnretainedValue()
        let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
        var paths: [String] = []
        paths.reserveCapacity(numEvents)
        for i in 0..<numEvents {
            if let cfStr = CFArrayGetValueAtIndex(cfArray, i) {
                let str = Unmanaged<CFString>.fromOpaque(cfStr).takeUnretainedValue() as String
                paths.append(str)
            }
        }
        watcher.handleFSEventPaths(paths)
    }
}
