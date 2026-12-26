import AppKit
import Foundation

public enum SyncStatus: Equatable, Sendable {
    case idle
    case syncing
    case missingPermission
    case waitingForChrome
    case pendingDeletionApproval
    case deferredSafariWrite(Int)
    case error(String)
}

public struct PendingDeletionApproval: Equatable, Sendable {
    public let trips: [CircuitBreakerTrip]
    public let triggerSource: SyncSource
    public let profileKey: String

    public init(trips: [CircuitBreakerTrip], triggerSource: SyncSource, profileKey: String = "Default") {
        self.trips = trips
        self.triggerSource = triggerSource
        self.profileKey = profileKey
    }
}

public struct CoordinatorStateSnapshot: Equatable, Sendable {
    public var status: SyncStatus
    public var lastSyncedAt: TimeInterval?
    public var autoSyncEnabled: Bool
    public var safariWritePolicy: SafariWritePolicy
    public var conflictPreference: ConflictPreference
    public var hasFullDiskAccess: Bool
    public var availableProfiles: [ChromeProfileInfo]
    public var boundProfileDirs: [String]
    public var boundProfileDir: String?
    public var connectedClients: [ConnectedClientInfo]
    public var deferredSafariOperationCount: Int
    public var pendingDeletionApproval: PendingDeletionApproval?
    public var recentLogs: [SyncLogEntry]

    public init(
        status: SyncStatus,
        lastSyncedAt: TimeInterval?,
        autoSyncEnabled: Bool,
        safariWritePolicy: SafariWritePolicy,
        conflictPreference: ConflictPreference,
        hasFullDiskAccess: Bool,
        availableProfiles: [ChromeProfileInfo],
        boundProfileDirs: [String] = [],
        boundProfileDir: String? = nil,
        connectedClients: [ConnectedClientInfo],
        deferredSafariOperationCount: Int,
        pendingDeletionApproval: PendingDeletionApproval?,
        recentLogs: [SyncLogEntry]
    ) {
        self.status = status
        self.lastSyncedAt = lastSyncedAt
        self.autoSyncEnabled = autoSyncEnabled
        self.safariWritePolicy = safariWritePolicy
        self.conflictPreference = conflictPreference
        self.hasFullDiskAccess = hasFullDiskAccess
        self.availableProfiles = availableProfiles
        let resolvedDirs = !boundProfileDirs.isEmpty ? boundProfileDirs : (boundProfileDir.map { [$0] } ?? [])
        self.boundProfileDirs = resolvedDirs
        self.boundProfileDir = boundProfileDir ?? resolvedDirs.first
        self.connectedClients = connectedClients
        self.deferredSafariOperationCount = deferredSafariOperationCount
        self.pendingDeletionApproval = pendingDeletionApproval
        self.recentLogs = recentLogs
    }

    public var isChromeConnected: Bool {
        connectedClients.contains { $0.role == .active }
    }

    public var activeClientCount: Int {
        connectedClients.filter { $0.role == .active }.count
    }

    public var boundProfileDisplayNames: [String] {
        boundProfileDirs.map { dir in
            availableProfiles.first(where: { $0.directoryName == dir })?.displayName ?? dir
        }
    }

    public var boundProfileDisplayName: String? {
        guard !boundProfileDisplayNames.isEmpty else { return nil }
        return boundProfileDisplayNames.joined(separator: "、")
    }

    public func isProfileBound(_ directoryName: String) -> Bool {
        boundProfileDirs.contains(directoryName)
    }

    public func isProfileOnline(_ directoryName: String) -> Bool {
        connectedClients.contains { $0.matchedProfileDir == directoryName }
    }
}

/// Central stateful orchestrator for BookmarkBridge.
/// Supports simultaneous multi-profile Hub-and-Spoke synchronization (Safari <-> N Chrome Profiles),
/// where every enabled Chrome Profile maintains its own independent 3-way merge base against Safari
/// so all enabled profiles and Safari stay 100% unified with zero duplicates and identical ordering.
public final class SyncCoordinator {
    private enum MetaKey {
        static let boundProfileDir = "bound_profile_dir" // Legacy single-profile key
        static let boundProfileDirs = "bound_profile_dirs_json" // Multi-profile JSON array
        static let instanceBindings = "instance_bindings_json"
        static let autoSyncEnabled = "auto_sync_enabled"
        static let safariWritePolicy = "safari_write_policy"
        static let conflictPreference = "conflict_preference"
        static let lastSyncedAt = "last_synced_at"
    }

    public let sqliteStore: SQLiteStore
    public let safariStore: SafariPlistStore
    public let backupManager: BackupManager
    public let profileDiscovery: ChromeProfileDiscovery
    public let udsServer: UDSServer
    public let safariWatcher: SafariFileWatcher

    private let mergeEngine = ThreeWayMergeEngine()
    private let circuitBreaker: DeletionCircuitBreaker
    private let syncQueue = DispatchQueue(label: "com.bookmarkbridge.sync.serial", qos: .utility)

    /// Injectable hook for checking whether Safari is currently running (overridable in unit tests).
    public var isSafariRunningProvider: () -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").isEmpty
    }

    private struct DeferredSafariQueue {
        let profileKey: String
        let signature: String
        let operations: [PatchOperation]
        let syncIdToSafariUUID: [String: String]
        let pendingBaseNodes: [CanonicalNode]
        let pendingFolderOrders: [String: [String]]
        let chromeSnapshot: BrowserSnapshot
    }

    private struct PendingApprovalState {
        let approval: PendingDeletionApproval
        let profileKey: String
        let plan: MergePlan
        let chromeSnapshot: BrowserSnapshot
        let baseNodes: [CanonicalNode]
        let baseOrders: [String: [String]]
        let applyChromePatch: ([WirePatchOperation]) throws -> PatchAckPayload
    }

    private struct SingleSyncOutcome {
        let safariDiskMutated: Bool
        let deferred: Bool
        let trippedCircuitBreaker: Bool
    }

    private enum HubKey {
        static let virtualHub = "__HUB__"
        static let safariBase = "__SAFARI__"
    }

    private var status: SyncStatus = .idle
    private var lastSyncedAt: TimeInterval?
    private var autoSyncEnabled: Bool = true
    private var safariWritePolicy: SafariWritePolicy = .iCloudSafeReadOnly
    private var conflictPreference: ConflictPreference = .chrome
    private var boundProfileDirs: [String] = []
    private var instanceBindings: [String: String] = [:]
    private var availableProfiles: [ChromeProfileInfo] = []
    private var connectedClients: [ConnectedClientInfo] = []
    private var deferredSafariQueues: [String: DeferredSafariQueue] = [:]
    private var pendingApproval: PendingApprovalState?
    private var safariTerminateObserver: NSObjectProtocol?
    private var lastChromePatchCompletedAtByProfile: [String: TimeInterval] = [:]

    public var onStateChanged: ((CoordinatorStateSnapshot) -> Void)?

    public init(
        sqliteStore: SQLiteStore,
        safariStore: SafariPlistStore = SafariPlistStore(),
        backupManager: BackupManager = BackupManager(),
        profileDiscovery: ChromeProfileDiscovery = ChromeProfileDiscovery(),
        udsServer: UDSServer = UDSServer(),
        safariWatcher: SafariFileWatcher? = nil,
        circuitBreaker: DeletionCircuitBreaker = DeletionCircuitBreaker()
    ) {
        self.sqliteStore = sqliteStore
        self.safariStore = safariStore
        self.backupManager = backupManager
        self.profileDiscovery = profileDiscovery
        self.udsServer = udsServer
        self.safariWatcher = safariWatcher ?? SafariFileWatcher(plistURL: safariStore.plistURL)
        self.circuitBreaker = circuitBreaker

        loadPersistedSettings()
        wireCallbacks()
    }

    deinit {
        stop()
    }

    public func start() {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.refreshProfilesUnlocked()

            do {
                try self.udsServer.start()
            } catch {
                self.status = .error("UDS 服务启动失败: \(error.localizedDescription)")
                self.log(.error, action: "uds", source: .engine, summary: "UDS start failed: \(error.localizedDescription)")
            }

            if self.safariStore.checkReadAccess() {
                self.safariWatcher.start()
            } else {
                self.status = .missingPermission
            }

            self.safariTerminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.apple.Safari" else {
                    return
                }
                self?.flushDeferredSafariWrites(force: false)
            }

            self.publishStateUnlocked()
        }
    }

    public func stop() {
        safariWatcher.stop()
        udsServer.stop()
        if let observer = safariTerminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            safariTerminateObserver = nil
        }
    }

    public func currentSnapshot() -> CoordinatorStateSnapshot {
        syncQueue.sync { buildStateSnapshotUnlocked() }
    }

    public func recheckPermissions() {
        syncQueue.async { [weak self] in
            guard let self else { return }
            if self.safariStore.checkReadAccess() {
                self.safariWatcher.start()
                if self.status == .missingPermission {
                    self.status = self.udsServer.hasActiveClient ? .idle : .waitingForChrome
                }
                self.log(.info, action: "permission", source: .engine, summary: "已获得完全磁盘访问权限")
            } else {
                self.status = .missingPermission
            }
            self.publishStateUnlocked()
        }
    }

    public func refreshProfiles() {
        syncQueue.async { [weak self] in
            self?.refreshProfilesUnlocked()
            self?.publishStateUnlocked()
        }
    }

    public func setAutoSyncEnabled(_ enabled: Bool) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.autoSyncEnabled = enabled
            try? self.sqliteStore.setMeta(MetaKey.autoSyncEnabled, value: enabled ? "true" : "false")
            self.publishStateUnlocked()
        }
    }

    public func setSafariWritePolicy(_ policy: SafariWritePolicy) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.safariWritePolicy = policy
            try? self.sqliteStore.setMeta(MetaKey.safariWritePolicy, value: policy.rawValue)
            self.log(.info, action: "config", source: .engine, summary: "Safari 写入模式切换为: \(policy.rawValue)")
            if policy == .iCloudSafeReadOnly {
                self.deferredSafariQueues.removeAll()
                self.status = .idle
            } else if policy == .live, !self.deferredSafariQueues.isEmpty {
                self.flushDeferredSafariWritesUnlocked(force: true)
            }
            self.publishStateUnlocked()
        }
    }

    /// Exports the current unified bookmark tree (Hub / Chrome / Safari) as Netscape HTML
    /// for safe native import via Safari -> File -> Import From -> Bookmarks HTML File...
    public func exportBookmarksHTML(to url: URL) throws {
        try syncQueue.sync {
            let snapshot: BrowserSnapshot
            let hubNodes = try sqliteStore.loadBaseNodes(forProfile: HubKey.virtualHub)
            let hubOrders = try sqliteStore.loadFolderOrders(forProfile: HubKey.virtualHub)
            if !hubNodes.isEmpty {
                snapshot = InMemoryBookmarkTree.snapshot(from: hubNodes, folderOrders: hubOrders)
            } else if let firstActive = udsServer.activeClients().first,
                      let chromeSnap = try? udsServer.requestSnapshot(from: firstActive.clientId, timeout: 8.0) {
                snapshot = chromeSnap
            } else {
                let (safariSnap, _) = try safariStore.readSnapshot()
                snapshot = safariSnap
            }
            try NetscapeBookmarkHTMLExporter.export(snapshot: snapshot, to: url)
            log(.info, action: "export", source: .engine, summary: "已导出 Safari 原生导入 HTML 文件: \(url.lastPathComponent)")
        }
    }

    public func setConflictPreference(_ pref: ConflictPreference) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.conflictPreference = pref
            try? self.sqliteStore.setMeta(MetaKey.conflictPreference, value: pref.rawValue)
            self.publishStateUnlocked()
        }
    }

    /// Toggles a Chrome profile in the multi-profile sync set (supports selecting multiple profiles simultaneously).
    public func toggleBoundProfile(_ directoryName: String) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            let wasAdded: Bool
            if let idx = self.boundProfileDirs.firstIndex(of: directoryName) {
                self.boundProfileDirs.remove(at: idx)
                self.deferredSafariQueues.removeValue(forKey: directoryName)
                wasAdded = false
            } else {
                self.boundProfileDirs.append(directoryName)
                wasAdded = true
            }
            self.saveBoundProfileDirsUnlocked()
            self.recomputeClientRolesUnlocked()
            let verb = wasAdded ? "已加入同步列表" : "已移出同步列表"
            self.log(.info, action: "profile", source: .engine, summary: "\(verb): \(self.displayName(for: directoryName))")
            self.publishStateUnlocked()

            if wasAdded && self.autoSyncEnabled && self.udsServer.hasActiveClient {
                self.performLiveSyncAllUnlocked(triggerSource: .engine, priorityClientId: nil)
            }
        }
    }

    /// Adds a profile to the enabled set if not already present (backward-compatible helper).
    public func selectBoundProfile(_ directoryName: String) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            if !self.boundProfileDirs.contains(directoryName) {
                self.boundProfileDirs.append(directoryName)
                self.saveBoundProfileDirsUnlocked()
                self.recomputeClientRolesUnlocked()
                self.log(.info, action: "profile", source: .engine, summary: "已启用 Chrome 配置: \(self.displayName(for: directoryName))")
                self.publishStateUnlocked()
            }
        }
    }

    /// Triggers an immediate two-way sync across Safari and ALL online enabled Chrome profiles.
    public func triggerManualSync() {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.performLiveSyncAllUnlocked(triggerSource: .engine, priorityClientId: nil)
        }
    }

    /// Flushes queued Safari writes (called automatically on Safari exit or manually from menu bar),
    /// then propagates any Safari changes to all other online enabled Chrome profiles.
    public func flushDeferredSafariWrites(force: Bool = true) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.flushDeferredSafariWritesUnlocked(force: force)
            self.publishStateUnlocked()
        }
    }

    /// User approved a tripped mass-deletion circuit breaker.
    public func approvePendingDeletion() {
        syncQueue.async { [weak self] in
            guard let self, let pending = self.pendingApproval else { return }
            self.pendingApproval = nil
            self.log(.warning, action: "circuit_break", source: .engine, summary: "用户已确认放行批量删除计划 (\(pending.profileKey))")
            let outcome: SingleSyncOutcome
            if self.safariWritePolicy == .iCloudSafeReadOnly {
                let hubNodes = (try? self.sqliteStore.loadBaseNodes(forProfile: HubKey.virtualHub)) ?? []
                let hubOrders = (try? self.sqliteStore.loadFolderOrders(forProfile: HubKey.virtualHub)) ?? [:]
                let hubSnapshot = InMemoryBookmarkTree.snapshot(from: hubNodes, folderOrders: hubOrders)
                outcome = self.executeVirtualHubMergePlanUnlocked(
                    profileKey: pending.profileKey,
                    plan: pending.plan,
                    chromeSnapshot: pending.chromeSnapshot,
                    hubSnapshot: hubSnapshot,
                    baseNodes: pending.baseNodes,
                    triggerSource: pending.approval.triggerSource,
                    applyChromePatch: pending.applyChromePatch
                )
            } else {
                outcome = self.executeMergePlanUnlocked(
                    profileKey: pending.profileKey,
                    plan: pending.plan,
                    chromeSnapshot: pending.chromeSnapshot,
                    baseNodes: pending.baseNodes,
                    baseOrders: pending.baseOrders,
                    triggerSource: pending.approval.triggerSource,
                    applyChromePatch: pending.applyChromePatch
                )
            }
            if outcome.safariDiskMutated && self.udsServer.activeClients().count > 1 {
                self.performLiveSyncAllUnlocked(triggerSource: .safari, priorityClientId: nil)
            } else {
                self.publishStateUnlocked()
            }
        }
    }

    /// User rejected a tripped mass-deletion circuit breaker.
    public func cancelPendingDeletion() {
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.pendingApproval = nil
            self.status = self.deferredStatusOrIdleUnlocked()
            self.log(.info, action: "circuit_break", source: .engine, summary: "用户已取消批量删除计划，两端书签未改动")
            self.publishStateUnlocked()
        }
    }

    /// Synchronous testability entry point allowing full single- or multi-profile end-to-end verification.
    @discardableResult
    public func runSyncOnce(
        profileKey: String = "Default",
        chromeSnapshot: BrowserSnapshot,
        triggerSource: SyncSource = .engine,
        ingestSafariFirst: Bool = true,
        applyChromePatch: @escaping ([WirePatchOperation]) throws -> PatchAckPayload
    ) -> CoordinatorStateSnapshot {
        syncQueue.sync {
            if safariWritePolicy == .iCloudSafeReadOnly {
                if ingestSafariFirst {
                    _ = ingestSafariIntoVirtualHubUnlocked(triggerSource: triggerSource)
                }
                _ = performSyncProfileAgainstVirtualHubUnlocked(
                    profileKey: profileKey,
                    chromeSnapshot: chromeSnapshot,
                    triggerSource: triggerSource,
                    applyChromePatch: applyChromePatch
                )
            } else {
                _ = performSyncForProfileUnlocked(
                    profileKey: profileKey,
                    chromeSnapshot: chromeSnapshot,
                    triggerSource: triggerSource,
                    applyChromePatch: applyChromePatch
                )
            }
            return buildStateSnapshotUnlocked()
        }
    }

    // MARK: - Private Setup & Callbacks

    private func loadPersistedSettings() {
        if let dirsRaw = try? sqliteStore.getMeta(MetaKey.boundProfileDirs),
           let data = dirsRaw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            boundProfileDirs = decoded
        } else if let legacyDir = try? sqliteStore.getMeta(MetaKey.boundProfileDir), !legacyDir.isEmpty {
            boundProfileDirs = [legacyDir]
            saveBoundProfileDirsUnlocked()
        }

        if let autoRaw = try? sqliteStore.getMeta(MetaKey.autoSyncEnabled) {
            autoSyncEnabled = (autoRaw != "false")
        }
        if let policyRaw = try? sqliteStore.getMeta(MetaKey.safariWritePolicy),
           let policy = SafariWritePolicy(rawValue: policyRaw) {
            safariWritePolicy = policy
        }
        if let prefRaw = try? sqliteStore.getMeta(MetaKey.conflictPreference),
           let pref = ConflictPreference(rawValue: prefRaw) {
            conflictPreference = pref
        }
        if let lastRaw = try? sqliteStore.getMeta(MetaKey.lastSyncedAt),
           let ts = Double(lastRaw) {
            lastSyncedAt = ts
        }
        if let bindingsRaw = try? sqliteStore.getMeta(MetaKey.instanceBindings),
           let data = bindingsRaw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            instanceBindings = decoded
        }

        // Seamless migration of legacy single-profile SQLite rows to per-profile table.
        if let firstProfile = boundProfileDirs.first {
            let resolvedKey: String
            if firstProfile.hasPrefix("instance:") {
                let inst = String(firstProfile.dropFirst("instance:".count))
                resolvedKey = instanceBindings[inst] ?? firstProfile
            } else {
                resolvedKey = firstProfile
            }
            try? sqliteStore.migrateLegacyStateIfNeeded(toProfileKey: resolvedKey)
        }
    }

    private func saveBoundProfileDirsUnlocked() {
        // Deduplicate preserving order
        var seen = Set<String>()
        boundProfileDirs = boundProfileDirs.filter { seen.insert($0).inserted }
        if let data = try? JSONEncoder().encode(boundProfileDirs),
           let json = String(data: data, encoding: .utf8) {
            try? sqliteStore.setMeta(MetaKey.boundProfileDirs, value: json)
        }
        if let first = boundProfileDirs.first {
            try? sqliteStore.setMeta(MetaKey.boundProfileDir, value: first)
        }
    }

    private func saveInstanceBindingsUnlocked() {
        if let data = try? JSONEncoder().encode(instanceBindings),
           let json = String(data: data, encoding: .utf8) {
            try? sqliteStore.setMeta(MetaKey.instanceBindings, value: json)
        }
    }

    private func wireCallbacks() {
        udsServer.onHello = { [weak self] clientId, hello in
            guard let self else { return WelcomePayload(role: .standby) }
            return self.syncQueue.sync {
                self.refreshProfilesUnlocked()
                let matchedDir = self.profileDiscovery.matchProfileDirectory(
                    instanceId: hello.instanceId,
                    email: hello.email,
                    gaiaId: hello.gaiaId,
                    fingerprint: hello.fingerprint,
                    savedInstanceBindings: self.instanceBindings,
                    profiles: self.availableProfiles
                )
                if let matchedDir {
                    self.instanceBindings[hello.instanceId] = matchedDir
                    self.saveInstanceBindingsUnlocked()
                    // Upgrade legacy "instance:<uuid>" entry in boundProfileDirs to real directory name if matched
                    let instKey = "instance:\(hello.instanceId)"
                    if let idx = self.boundProfileDirs.firstIndex(of: instKey) {
                        self.boundProfileDirs[idx] = matchedDir
                        self.saveBoundProfileDirsUnlocked()
                    }
                    try? self.sqliteStore.migrateLegacyStateIfNeeded(toProfileKey: matchedDir)
                }

                // Auto-enable first seen profile if user hasn't enabled any yet.
                if self.boundProfileDirs.isEmpty {
                    let initialKey = matchedDir ?? self.availableProfiles.first?.directoryName ?? "instance:\(hello.instanceId)"
                    self.boundProfileDirs = [initialKey]
                    self.saveBoundProfileDirsUnlocked()
                }

                let isActive = self.isClientBoundUnlocked(instanceId: hello.instanceId, matchedDir: matchedDir)
                let welcome = self.makeWelcomeUnlocked(role: isActive ? .active : .standby, matchedDir: matchedDir)

                if isActive && self.autoSyncEnabled {
                    self.syncQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.performLiveSyncAllUnlocked(triggerSource: .chrome, priorityClientId: clientId)
                    }
                }
                return welcome
            }
        }

        udsServer.onBindProfile = { [weak self] clientId, payload in
            guard let self else { return }
            self.syncQueue.async {
                self.refreshProfilesUnlocked()
                let matchedDir = self.profileDiscovery.matchProfileDirectory(
                    instanceId: payload.instanceId,
                    email: payload.email,
                    gaiaId: payload.gaiaId,
                    fingerprint: payload.fingerprint,
                    savedInstanceBindings: self.instanceBindings,
                    profiles: self.availableProfiles
                ) ?? "instance:\(payload.instanceId)"

                self.instanceBindings[payload.instanceId] = matchedDir
                self.saveInstanceBindingsUnlocked()
                if !self.boundProfileDirs.contains(matchedDir) {
                    self.boundProfileDirs.append(matchedDir)
                    self.saveBoundProfileDirsUnlocked()
                }

                self.recomputeClientRolesUnlocked()
                self.log(.info, action: "profile", source: .chrome, summary: "已从 Chrome 扩展将当前窗口加入同步列表: \(self.displayName(for: matchedDir))")
                self.publishStateUnlocked()

                if self.autoSyncEnabled {
                    self.performLiveSyncAllUnlocked(triggerSource: .chrome, priorityClientId: clientId)
                }
            }
        }

        udsServer.onBookmarkEvents = { [weak self] clientId, payload in
            guard let self else { return }
            self.syncQueue.async {
                guard self.autoSyncEnabled else { return }
                let profileKey = self.profileKey(forClientId: clientId)
                let lastPatchAt = self.lastChromePatchCompletedAtByProfile[profileKey] ?? 0
                if payload.snapshot.observedAt <= lastPatchAt + 0.5 {
                    return
                }
                // Always pull a fresh snapshot inside syncQueue to prevent stale-snapshot races.
                self.performLiveSyncAllUnlocked(triggerSource: .chrome, priorityClientId: clientId)
            }
        }

        udsServer.onClientsChanged = { [weak self] clients in
            guard let self else { return }
            self.syncQueue.async {
                self.connectedClients = clients
                if self.status == .waitingForChrome && clients.contains(where: { $0.role == .active }) {
                    self.status = self.deferredStatusOrIdleUnlocked()
                }
                self.publishStateUnlocked()
            }
        }

        safariWatcher.onChangeDetected = { [weak self] in
            guard let self else { return }
            self.syncQueue.async {
                guard self.autoSyncEnabled else { return }
                self.performLiveSyncAllUnlocked(triggerSource: .safari, priorityClientId: nil)
            }
        }
    }

    private func refreshProfilesUnlocked() {
        availableProfiles = profileDiscovery.listProfiles()
    }

    private func profileKey(for client: ConnectedClientInfo) -> String {
        if let dir = client.matchedProfileDir, !dir.isEmpty {
            return dir
        }
        if let inst = client.instanceId, let mapped = instanceBindings[inst], !mapped.isEmpty {
            return mapped
        }
        if let inst = client.instanceId {
            return "instance:\(inst)"
        }
        return client.clientId
    }

    private func profileKey(forClientId clientId: String) -> String {
        if let info = udsServer.clientInfo(for: clientId) {
            return profileKey(for: info)
        }
        return clientId
    }

    private func isClientBoundUnlocked(instanceId: String?, matchedDir: String?) -> Bool {
        if let matchedDir, boundProfileDirs.contains(matchedDir) {
            return true
        }
        if let instanceId {
            if boundProfileDirs.contains("instance:\(instanceId)") { return true }
            if let mapped = instanceBindings[instanceId], boundProfileDirs.contains(mapped) { return true }
        }
        return false
    }

    private func makeWelcomeUnlocked(role: ClientRole, matchedDir: String?) -> WelcomePayload {
        let names = boundProfileDirs.map { displayName(for: $0) }
        return WelcomePayload(
            role: role,
            matchedProfileDir: matchedDir,
            boundProfileDir: boundProfileDirs.first,
            boundProfileDisplayName: names.isEmpty ? nil : names.joined(separator: "、"),
            boundProfileDirs: boundProfileDirs,
            boundProfileDisplayNames: names
        )
    }

    private func recomputeClientRolesUnlocked() {
        udsServer.broadcastRoles { [weak self] info in
            guard let self else { return WelcomePayload(role: .standby) }
            let active = self.isClientBoundUnlocked(instanceId: info.instanceId, matchedDir: info.matchedProfileDir)
            return self.makeWelcomeUnlocked(role: active ? .active : .standby, matchedDir: info.matchedProfileDir)
        }
    }

    private func displayName(for dir: String) -> String {
        availableProfiles.first(where: { $0.directoryName == dir })?.displayName ?? dir
    }

    private func totalDeferredCountUnlocked() -> Int {
        deferredSafariQueues.values.reduce(0) { $0 + $1.operations.count }
    }

    private func deferredStatusOrIdleUnlocked() -> SyncStatus {
        let count = totalDeferredCountUnlocked()
        return count > 0 ? .deferredSafariWrite(count) : .idle
    }

    // MARK: - Core Multi-Profile Hub-and-Spoke Sync Pipeline

    private func performLiveSyncAllUnlocked(
        triggerSource: SyncSource,
        priorityClientId: String?
    ) {
        guard safariStore.checkReadAccess() else {
            status = .missingPermission
            publishStateUnlocked()
            return
        }

        let active = udsServer.activeClients()
        guard !active.isEmpty else {
            if triggerSource == .engine {
                status = .waitingForChrome
                publishStateUnlocked()
            }
            return
        }

        if safariWritePolicy == .iCloudSafeReadOnly {
            performLiveSyncICloudSafeUnlocked(triggerSource: triggerSource, priorityClientId: priorityClientId, activeClients: active)
            return
        }

        // If Safari is no longer running and any deferred writes exist, flush them first.
        if !deferredSafariQueues.isEmpty && !isSafariRunningProvider() {
            flushDeferredSafariWritesUnlocked(force: true)
        }

        // Order clients: originating Chrome client first so its changes land on Safari hub before propagating to siblings.
        var orderedClients = active
        if let priorityClientId,
           let idx = orderedClients.firstIndex(where: { $0.clientId == priorityClientId }) {
            let origin = orderedClients.remove(at: idx)
            orderedClients.insert(origin, at: 0)
        }

        var anySafariDiskMutated = false
        var syncedClientsBeforeLastMutation: [ConnectedClientInfo] = []

        for client in orderedClients {
            let pKey = profileKey(for: client)
            let snap: BrowserSnapshot
            do {
                snap = try udsServer.requestSnapshot(from: client.clientId, timeout: 10.0)
            } catch {
                status = .error("读取 Chrome (\(displayName(for: pKey))) 失败: \(error.localizedDescription)")
                log(.error, action: "sync", source: .chrome, summary: "[\(pKey)] \(error.localizedDescription)")
                publishStateUnlocked()
                continue
            }

            let outcome = performSyncForProfileUnlocked(
                profileKey: pKey,
                chromeSnapshot: snap,
                triggerSource: triggerSource,
                applyChromePatch: { [weak self] ops in
                    guard let self else { throw UDSServerError.noActiveClient }
                    return try self.udsServer.applyPatch(ops, to: client.clientId, timeout: 15.0)
                }
            )

            if outcome.trippedCircuitBreaker {
                publishStateUnlocked()
                return
            }

            if outcome.safariDiskMutated {
                anySafariDiskMutated = true
            } else {
                syncedClientsBeforeLastMutation.append(client)
            }
        }

        // Convergence pass: if a later profile (e.g. Profile 1) wrote new/updated/deleted items into Safari,
        // propagate those Safari hub updates back to earlier online profiles (e.g. Default) immediately!
        if anySafariDiskMutated && orderedClients.count > 1 {
            for client in orderedClients {
                let pKey = profileKey(for: client)
                guard let freshSnap = try? udsServer.requestSnapshot(from: client.clientId, timeout: 10.0) else {
                    continue
                }
                let outcome = performSyncForProfileUnlocked(
                    profileKey: pKey,
                    chromeSnapshot: freshSnap,
                    triggerSource: .safari,
                    applyChromePatch: { [weak self] ops in
                        guard let self else { throw UDSServerError.noActiveClient }
                        return try self.udsServer.applyPatch(ops, to: client.clientId, timeout: 15.0)
                    }
                )
                if outcome.trippedCircuitBreaker {
                    publishStateUnlocked()
                    return
                }
            }
        }

        publishStateUnlocked()
    }

    // MARK: - iCloud-Safe Read-Only Safari + Virtual Hub Multi-Chrome Pipeline

    private func performLiveSyncICloudSafeUnlocked(
        triggerSource: SyncSource,
        priorityClientId: String?,
        activeClients: [ConnectedClientInfo]
    ) {
        // 1. Ingest any Safari / iPhone iCloud changes into Virtual Hub (strictly read-only on Bookmarks.plist).
        guard ingestSafariIntoVirtualHubUnlocked(triggerSource: triggerSource) else {
            publishStateUnlocked()
            return
        }

        var orderedClients = activeClients
        if let priorityClientId,
           let idx = orderedClients.firstIndex(where: { $0.clientId == priorityClientId }) {
            let origin = orderedClients.remove(at: idx)
            orderedClients.insert(origin, at: 0)
        }

        var anyHubMutated = false

        // 2. Sync each online Chrome profile bidirectionally with the Virtual Hub.
        for client in orderedClients {
            let pKey = profileKey(for: client)
            let snap: BrowserSnapshot
            do {
                snap = try udsServer.requestSnapshot(from: client.clientId, timeout: 10.0)
            } catch {
                status = .error("读取 Chrome (\(displayName(for: pKey))) 失败: \(error.localizedDescription)")
                log(.error, action: "sync", source: .chrome, summary: "[\(pKey)] \(error.localizedDescription)")
                publishStateUnlocked()
                continue
            }

            let outcome = performSyncProfileAgainstVirtualHubUnlocked(
                profileKey: pKey,
                chromeSnapshot: snap,
                triggerSource: triggerSource,
                applyChromePatch: { [weak self] ops in
                    guard let self else { throw UDSServerError.noActiveClient }
                    return try self.udsServer.applyPatch(ops, to: client.clientId, timeout: 15.0)
                }
            )
            if outcome.trippedCircuitBreaker {
                publishStateUnlocked()
                return
            }
            if outcome.safariDiskMutated { // reused flag: virtual hub mutated by Chrome
                anyHubMutated = true
            }
        }

        // 3. Propagate any Chrome-originated changes from Virtual Hub to all sibling Chrome profiles immediately!
        if anyHubMutated && orderedClients.count > 1 {
            for client in orderedClients {
                let pKey = profileKey(for: client)
                guard let freshSnap = try? udsServer.requestSnapshot(from: client.clientId, timeout: 10.0) else {
                    continue
                }
                let outcome = performSyncProfileAgainstVirtualHubUnlocked(
                    profileKey: pKey,
                    chromeSnapshot: freshSnap,
                    triggerSource: .engine,
                    applyChromePatch: { [weak self] ops in
                        guard let self else { throw UDSServerError.noActiveClient }
                        return try self.udsServer.applyPatch(ops, to: client.clientId, timeout: 15.0)
                    }
                )
                if outcome.trippedCircuitBreaker {
                    publishStateUnlocked()
                    return
                }
            }
        }

        publishStateUnlocked()
    }

    /// Reads `~/Library/Safari/Bookmarks.plist` (NEVER writes to it) and merges Safari/iCloud deltas into `__HUB__`.
    /// Chrome-only bookmarks inside `__HUB__` are preserved untouched and never treated as Safari deletions.
    @discardableResult
    private func ingestSafariIntoVirtualHubUnlocked(triggerSource: SyncSource) -> Bool {
        do {
            let (safariSnapshot, _) = try safariStore.readSnapshot()
            let now = Date().timeIntervalSince1970
            let hubNodes = try sqliteStore.loadBaseNodes(forProfile: HubKey.virtualHub)
            let hubOrders = try sqliteStore.loadFolderOrders(forProfile: HubKey.virtualHub)

            // First initialization of Virtual Hub: seed directly from Safari so existing Safari UUIDs stay 1:1.
            if hubNodes.isEmpty {
                let (seededNodes, seededOrders) = InMemoryBookmarkTree.canonicalState(from: safariSnapshot, timestamp: now)
                let safariBaseNodes = seededNodes.map { node -> CanonicalNode in
                    var copy = node
                    copy.chromeId = node.syncId // In __SAFARI__ base, `chromeId` holds the Hub node ID.
                    copy.safariUUID = node.syncId
                    return copy
                }
                try sqliteStore.saveSyncState(forProfile: HubKey.virtualHub, nodes: seededNodes, folderOrders: seededOrders, timestamp: now)
                try sqliteStore.saveSyncState(forProfile: HubKey.safariBase, nodes: safariBaseNodes, folderOrders: seededOrders, timestamp: now)
                return true
            }

            let hubSnapshot = InMemoryBookmarkTree.snapshot(from: hubNodes, folderOrders: hubOrders, observedAt: now)
            let safariBaseNodes = try sqliteStore.loadBaseNodes(forProfile: HubKey.safariBase)
            let safariBaseOrders = try sqliteStore.loadFolderOrders(forProfile: HubKey.safariBase)

            // In this merge, `chrome` slot = Virtual Hub, `safari` slot = Read-Only Safari Bookmarks.plist.
            // Safari is authoritative on ties because Safari/iCloud is the primary master in iCloud-safe mode.
            let plan = mergeEngine.computePlan(
                baseNodes: safariBaseNodes,
                baseFolderOrders: safariBaseOrders,
                chrome: hubSnapshot,
                safari: safariSnapshot,
                conflictPreference: .safari,
                now: now
            )

            // Only apply `plan.chromeOperations` (changes flowing Safari -> Virtual Hub).
            // Intentionally ignore `plan.safariOperations` (Hub/Chrome-only items) so Bookmarks.plist is NEVER modified!
            var syncIdToHubId: [String: String] = [:]
            for n in safariBaseNodes {
                if let h = n.chromeId { syncIdToHubId[n.syncId] = h }
            }
            for n in plan.nextBaseNodes {
                if let h = n.chromeId { syncIdToHubId[n.syncId] = h }
            }
            for (sid, hid) in plan.ephemeralChromeIdBySyncId {
                syncIdToHubId[sid] = hid
            }

            let updatedHubSnapshot: BrowserSnapshot
            if !plan.chromeOperations.isEmpty {
                let hubPatch = InMemoryBookmarkTree.apply(
                    plan.chromeOperations,
                    to: hubSnapshot,
                    syncIdToNodeId: syncIdToHubId,
                    now: now
                )
                updatedHubSnapshot = hubPatch.snapshot
                for (sid, hid) in hubPatch.createdIdBySyncId {
                    syncIdToHubId[sid] = hid
                }
                let (nextHubNodes, nextHubOrders) = InMemoryBookmarkTree.canonicalState(from: updatedHubSnapshot, timestamp: now)
                try sqliteStore.saveSyncState(forProfile: HubKey.virtualHub, nodes: nextHubNodes, folderOrders: nextHubOrders, timestamp: now)
                log(.info, action: "safari_ingest", source: .safari, summary: "已从 Safari/iCloud 读取变更并更新中枢 (+\(plan.summary.chromeCreates) ~\(plan.summary.chromeUpdates) ⇄\(plan.summary.chromeReorders) -\(plan.summary.chromeDeletes))")
            } else {
                updatedHubSnapshot = hubSnapshot
            }

            // Persist ONLY Safari-backed nodes (`safariUUID != nil`) in `__SAFARI__` base so Chrome-only items
            // in `__HUB__` are never mistaken for Safari deletions on subsequent syncs!
            let safariBackedNodes = plan.nextBaseNodes.compactMap { node -> CanonicalNode? in
                guard let sUUID = node.safariUUID else { return nil }
                guard let hubId = node.chromeId ?? syncIdToHubId[node.syncId] else { return nil }
                var copy = node
                copy.chromeId = hubId
                copy.safariUUID = sUUID
                return copy
            }
            let safariBackedIds = Set(safariBackedNodes.map(\.syncId))
            var safariBackedOrders: [String: [String]] = [:]
            for (pid, order) in plan.nextFolderOrders {
                safariBackedOrders[pid] = order.filter { safariBackedIds.contains($0) }
            }
            try sqliteStore.saveSyncState(forProfile: HubKey.safariBase, nodes: safariBackedNodes, folderOrders: safariBackedOrders, timestamp: now)
            return true
        } catch {
            status = .error("读取 Safari 书签失败: \(error.localizedDescription)")
            log(.error, action: "safari_ingest", source: triggerSource, summary: error.localizedDescription)
            return false
        }
    }

    private func performSyncProfileAgainstVirtualHubUnlocked(
        profileKey: String,
        chromeSnapshot: BrowserSnapshot,
        triggerSource: SyncSource,
        applyChromePatch: @escaping ([WirePatchOperation]) throws -> PatchAckPayload
    ) -> SingleSyncOutcome {
        guard pendingApproval == nil else {
            status = .pendingDeletionApproval
            return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: true)
        }

        status = .syncing
        publishStateUnlocked()

        do {
            let now = Date().timeIntervalSince1970
            let hubNodes = try sqliteStore.loadBaseNodes(forProfile: HubKey.virtualHub)
            let hubOrders = try sqliteStore.loadFolderOrders(forProfile: HubKey.virtualHub)
            let hubSnapshot = InMemoryBookmarkTree.snapshot(from: hubNodes, folderOrders: hubOrders, observedAt: now)

            let baseNodes = try sqliteStore.loadBaseNodes(forProfile: profileKey)
            let baseOrders = try sqliteStore.loadFolderOrders(forProfile: profileKey)

            let plan = mergeEngine.computePlan(
                baseNodes: baseNodes,
                baseFolderOrders: baseOrders,
                chrome: chromeSnapshot,
                safari: hubSnapshot,
                conflictPreference: conflictPreference,
                now: now
            )

            if plan.isNoOp {
                if (baseNodes.isEmpty && !plan.nextBaseNodes.isEmpty) || (!baseNodes.isEmpty && plan.nextBaseNodes.isEmpty) {
                    try sqliteStore.saveSyncState(forProfile: profileKey, nodes: plan.nextBaseNodes, folderOrders: plan.nextFolderOrders, timestamp: now)
                }
                lastSyncedAt = now
                try? sqliteStore.setMeta(MetaKey.lastSyncedAt, value: String(now))
                status = .idle
                return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: false)
            }

            let assessment = circuitBreaker.evaluate(
                chromeDeletePreviews: plan.chromeDeletionPreviews,
                existingChromeCount: chromeSnapshot.totalNodeCount,
                safariDeletePreviews: plan.safariDeletionPreviews,
                existingSafariCount: hubSnapshot.totalNodeCount
            )
            if case .tripped(let trips) = assessment {
                let approval = PendingDeletionApproval(trips: trips, triggerSource: triggerSource, profileKey: profileKey)
                pendingApproval = PendingApprovalState(
                    approval: approval,
                    profileKey: profileKey,
                    plan: plan,
                    chromeSnapshot: chromeSnapshot,
                    baseNodes: baseNodes,
                    baseOrders: baseOrders,
                    applyChromePatch: applyChromePatch
                )
                status = .pendingDeletionApproval
                log(.warning, action: "circuit_break", source: triggerSource, summary: "[\(displayName(for: profileKey))] 触发批量删除熔断保护，等待用户确认")
                return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: true)
            }

            return executeVirtualHubMergePlanUnlocked(
                profileKey: profileKey,
                plan: plan,
                chromeSnapshot: chromeSnapshot,
                hubSnapshot: hubSnapshot,
                baseNodes: baseNodes,
                triggerSource: triggerSource,
                applyChromePatch: applyChromePatch
            )
        } catch {
            status = .error(error.localizedDescription)
            log(.error, action: "sync", source: triggerSource, summary: "[\(displayName(for: profileKey))] 同步失败: \(error.localizedDescription)")
            return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: false)
        }
    }

    @discardableResult
    private func executeVirtualHubMergePlanUnlocked(
        profileKey: String,
        plan: MergePlan,
        chromeSnapshot: BrowserSnapshot,
        hubSnapshot: BrowserSnapshot,
        baseNodes: [CanonicalNode],
        triggerSource: SyncSource,
        applyChromePatch: ([WirePatchOperation]) throws -> PatchAckPayload
    ) -> SingleSyncOutcome {
        do {
            _ = try backupManager.createBackup(
                safariPlistURL: safariStore.plistURL,
                chromeSnapshot: chromeSnapshot,
                reason: "sync-icloud-safe-\(triggerSource.rawValue)-\(profileKey)",
                chromeOpCount: plan.chromeOperations.count,
                safariOpCount: 0
            )

            var syncIdToChromeId: [String: String] = [:]
            var syncIdToHubId: [String: String] = [:]
            for n in baseNodes {
                if let c = n.chromeId { syncIdToChromeId[n.syncId] = c }
                if let h = n.safariUUID { syncIdToHubId[n.syncId] = h }
            }
            for n in plan.nextBaseNodes {
                if let c = n.chromeId { syncIdToChromeId[n.syncId] = c }
                if let h = n.safariUUID { syncIdToHubId[n.syncId] = h }
            }
            for (sid, cid) in plan.ephemeralChromeIdBySyncId {
                syncIdToChromeId[sid] = cid
            }

            // 1. Apply changes to Chrome profile.
            if !plan.chromeOperations.isEmpty {
                let wireOps = plan.chromeOperations.map { WirePatchOperation.from($0, syncIdToChromeId: syncIdToChromeId) }
                let ack = try applyChromePatch(wireOps)
                guard ack.ok else {
                    throw NSError(domain: "BookmarkBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: ack.error ?? "Chrome apply_patch failed"])
                }
                for (sid, cid) in ack.createdChromeIdBySyncId {
                    syncIdToChromeId[sid] = cid
                }
                lastChromePatchCompletedAtByProfile[profileKey] = Date().timeIntervalSince1970
            }

            // 2. Apply Chrome-originated changes to the in-memory Virtual Hub (NEVER writes Bookmarks.plist!).
            var hubMutated = false
            let now = Date().timeIntervalSince1970
            if !plan.safariOperations.isEmpty {
                let hubResult = InMemoryBookmarkTree.apply(
                    plan.safariOperations,
                    to: hubSnapshot,
                    syncIdToNodeId: syncIdToHubId,
                    now: now
                )
                for (sid, hid) in hubResult.createdIdBySyncId {
                    syncIdToHubId[sid] = hid
                }
                let (nextHubNodes, nextHubOrders) = InMemoryBookmarkTree.canonicalState(from: hubResult.snapshot, timestamp: now)
                try sqliteStore.saveSyncState(forProfile: HubKey.virtualHub, nodes: nextHubNodes, folderOrders: nextHubOrders, timestamp: now)
                hubMutated = true
            }

            let finalizedNodes = fillNativeIds(plan.nextBaseNodes, chromeMap: syncIdToChromeId, safariMap: syncIdToHubId)
            try sqliteStore.saveSyncState(forProfile: profileKey, nodes: finalizedNodes, folderOrders: plan.nextFolderOrders, timestamp: now)
            lastSyncedAt = now
            try? sqliteStore.setMeta(MetaKey.lastSyncedAt, value: String(now))
            status = .idle

            let s = plan.summary
            let detail = "[\(displayName(for: profileKey))] Chrome(+\(s.chromeCreates) ~\(s.chromeUpdates) ⇄\(s.chromeReorders) -\(s.chromeDeletes)), 中枢(+\(s.safariCreates) ~\(s.safariUpdates) ⇄\(s.safariReorders) -\(s.safariDeletes))"
            log(.info, action: s.isFirstSync ? "first_merge" : "merge", source: triggerSource, summary: "iCloud 安全同步完成: \(detail)")
            return SingleSyncOutcome(safariDiskMutated: hubMutated, deferred: false, trippedCircuitBreaker: false)
        } catch {
            status = .error(error.localizedDescription)
            log(.error, action: "apply", source: triggerSource, summary: "[\(displayName(for: profileKey))] 写入失败: \(error.localizedDescription)")
            return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: false)
        }
    }

    private func performSyncForProfileUnlocked(
        profileKey: String,
        chromeSnapshot: BrowserSnapshot,
        triggerSource: SyncSource,
        applyChromePatch: @escaping ([WirePatchOperation]) throws -> PatchAckPayload
    ) -> SingleSyncOutcome {
        guard pendingApproval == nil else {
            status = .pendingDeletionApproval
            return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: true)
        }

        status = .syncing
        publishStateUnlocked()

        do {
            let (safariSnapshot, _) = try safariStore.readSnapshot()
            let baseNodes = try sqliteStore.loadBaseNodes(forProfile: profileKey)
            let baseOrders = try sqliteStore.loadFolderOrders(forProfile: profileKey)

            let plan = mergeEngine.computePlan(
                baseNodes: baseNodes,
                baseFolderOrders: baseOrders,
                chrome: chromeSnapshot,
                safari: safariSnapshot,
                conflictPreference: conflictPreference
            )

            if plan.isNoOp {
                if baseNodes.isEmpty && !plan.nextBaseNodes.isEmpty {
                    try sqliteStore.saveSyncState(forProfile: profileKey, nodes: plan.nextBaseNodes, folderOrders: plan.nextFolderOrders)
                }
                deferredSafariQueues.removeValue(forKey: profileKey)
                let now = Date().timeIntervalSince1970
                lastSyncedAt = now
                try? sqliteStore.setMeta(MetaKey.lastSyncedAt, value: String(now))
                status = deferredStatusOrIdleUnlocked()
                return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: false)
            }

            let assessment = circuitBreaker.evaluate(
                chromeDeletePreviews: plan.chromeDeletionPreviews,
                existingChromeCount: chromeSnapshot.totalNodeCount,
                safariDeletePreviews: plan.safariDeletionPreviews,
                existingSafariCount: safariSnapshot.totalNodeCount
            )

            if case .tripped(let trips) = assessment {
                let approval = PendingDeletionApproval(trips: trips, triggerSource: triggerSource, profileKey: profileKey)
                pendingApproval = PendingApprovalState(
                    approval: approval,
                    profileKey: profileKey,
                    plan: plan,
                    chromeSnapshot: chromeSnapshot,
                    baseNodes: baseNodes,
                    baseOrders: baseOrders,
                    applyChromePatch: applyChromePatch
                )
                status = .pendingDeletionApproval
                log(.warning, action: "circuit_break", source: triggerSource, summary: "[\(displayName(for: profileKey))] 触发批量删除熔断保护，等待用户确认")
                return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: true)
            }

            return executeMergePlanUnlocked(
                profileKey: profileKey,
                plan: plan,
                chromeSnapshot: chromeSnapshot,
                baseNodes: baseNodes,
                baseOrders: baseOrders,
                triggerSource: triggerSource,
                applyChromePatch: applyChromePatch
            )
        } catch {
            status = .error(error.localizedDescription)
            log(.error, action: "sync", source: triggerSource, summary: "[\(displayName(for: profileKey))] 同步失败: \(error.localizedDescription)")
            return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: false)
        }
    }

    @discardableResult
    private func executeMergePlanUnlocked(
        profileKey: String,
        plan: MergePlan,
        chromeSnapshot: BrowserSnapshot,
        baseNodes: [CanonicalNode],
        baseOrders: [String: [String]],
        triggerSource: SyncSource,
        applyChromePatch: ([WirePatchOperation]) throws -> PatchAckPayload
    ) -> SingleSyncOutcome {
        do {
            let safariWillDefer = !plan.safariOperations.isEmpty
                && safariWritePolicy == .deferWhileSafariRunning
                && isSafariRunningProvider()

            let deferredSig = safariWillDefer
                ? computeDeferredSignature(operations: plan.safariOperations, nodes: plan.nextBaseNodes, baseNodes: baseNodes)
                : ""

            if plan.chromeOperations.isEmpty,
               safariWillDefer,
               let existingQueue = deferredSafariQueues[profileKey],
               existingQueue.signature == deferredSig {
                status = deferredStatusOrIdleUnlocked()
                return SingleSyncOutcome(safariDiskMutated: false, deferred: true, trippedCircuitBreaker: false)
            }

            _ = try backupManager.createBackup(
                safariPlistURL: safariStore.plistURL,
                chromeSnapshot: chromeSnapshot,
                reason: "sync-\(triggerSource.rawValue)-\(profileKey)",
                chromeOpCount: plan.chromeOperations.count,
                safariOpCount: plan.safariOperations.count
            )

            var updatedNodes = plan.nextBaseNodes
            var syncIdToChromeId: [String: String] = [:]
            var syncIdToSafariUUID: [String: String] = [:]

            for n in baseNodes {
                if let c = n.chromeId { syncIdToChromeId[n.syncId] = c }
                if let s = n.safariUUID { syncIdToSafariUUID[n.syncId] = s }
            }
            for n in updatedNodes {
                if let c = n.chromeId { syncIdToChromeId[n.syncId] = c }
                if let s = n.safariUUID { syncIdToSafariUUID[n.syncId] = s }
            }
            for (sid, cid) in plan.ephemeralChromeIdBySyncId {
                syncIdToChromeId[sid] = cid
            }

            // 1. Apply Chrome operations (always real-time!).
            if !plan.chromeOperations.isEmpty {
                let wireOps = plan.chromeOperations.map { WirePatchOperation.from($0, syncIdToChromeId: syncIdToChromeId) }
                let ack = try applyChromePatch(wireOps)
                guard ack.ok else {
                    throw NSError(domain: "BookmarkBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: ack.error ?? "Chrome apply_patch failed"])
                }
                for (sid, cid) in ack.createdChromeIdBySyncId {
                    syncIdToChromeId[sid] = cid
                }
                lastChromePatchCompletedAtByProfile[profileKey] = Date().timeIntervalSince1970
            }

            // 2. Apply Safari operations (honoring SafariWritePolicy!).
            var safariDeferred = false
            var safariDiskMutated = false
            if !plan.safariOperations.isEmpty {
                if safariWillDefer {
                    safariDeferred = true
                    updatedNodes = fillNativeIds(updatedNodes, chromeMap: syncIdToChromeId, safariMap: syncIdToSafariUUID)

                    let (partialNodes, partialOrders) = buildPartialBaseForDeferredSafari(
                        previousBaseNodes: baseNodes,
                        previousBaseOrders: baseOrders,
                        resolvedNodes: updatedNodes,
                        resolvedOrders: plan.nextFolderOrders,
                        pendingSafariOps: plan.safariOperations
                    )
                    try sqliteStore.saveSyncState(
                        forProfile: profileKey,
                        nodes: partialNodes,
                        folderOrders: partialOrders,
                        timestamp: Date().timeIntervalSince1970
                    )

                    let finalDeferredSig = computeDeferredSignature(
                        operations: plan.safariOperations,
                        nodes: updatedNodes,
                        baseNodes: partialNodes
                    )
                    deferredSafariQueues[profileKey] = DeferredSafariQueue(
                        profileKey: profileKey,
                        signature: finalDeferredSig,
                        operations: plan.safariOperations,
                        syncIdToSafariUUID: syncIdToSafariUUID,
                        pendingBaseNodes: updatedNodes,
                        pendingFolderOrders: plan.nextFolderOrders,
                        chromeSnapshot: chromeSnapshot
                    )
                    status = deferredStatusOrIdleUnlocked()
                    log(.info, action: "defer", source: triggerSource, summary: "[\(displayName(for: profileKey))] Safari 运行中，已暂存 \(plan.safariOperations.count) 项变更")
                } else {
                    let safariResult = try safariStore.applyInPlacePatches(
                        plan.safariOperations,
                        syncIdToSafariUUID: syncIdToSafariUUID
                    )
                    safariWatcher.recordSelfWrite(sha256: safariResult.writtenDataSHA256, cooldownSeconds: 2.5)
                    for (sid, uuid) in safariResult.createdUUIDBySyncId {
                        syncIdToSafariUUID[sid] = uuid
                    }
                    deferredSafariQueues.removeValue(forKey: profileKey)
                    safariDiskMutated = true
                }
            }

            if !safariDeferred {
                updatedNodes = fillNativeIds(updatedNodes, chromeMap: syncIdToChromeId, safariMap: syncIdToSafariUUID)
                let now = Date().timeIntervalSince1970
                try sqliteStore.saveSyncState(forProfile: profileKey, nodes: updatedNodes, folderOrders: plan.nextFolderOrders, timestamp: now)
                lastSyncedAt = now
                try? sqliteStore.setMeta(MetaKey.lastSyncedAt, value: String(now))
                status = deferredStatusOrIdleUnlocked()

                let s = plan.summary
                let detail = "[\(displayName(for: profileKey))] Chrome(+\(s.chromeCreates) ~\(s.chromeUpdates) ⇄\(s.chromeReorders) -\(s.chromeDeletes)), Safari(+\(s.safariCreates) ~\(s.safariUpdates) ⇄\(s.safariReorders) -\(s.safariDeletes))"
                log(.info, action: s.isFirstSync ? "first_merge" : "merge", source: triggerSource, summary: "同步完成: \(detail)")
            }
            return SingleSyncOutcome(safariDiskMutated: safariDiskMutated, deferred: safariDeferred, trippedCircuitBreaker: false)
        } catch {
            status = .error(error.localizedDescription)
            log(.error, action: "apply", source: triggerSource, summary: "[\(displayName(for: profileKey))] 写入失败: \(error.localizedDescription)")
            return SingleSyncOutcome(safariDiskMutated: false, deferred: false, trippedCircuitBreaker: false)
        }
    }

    private func computeDeferredSignature(
        operations: [PatchOperation],
        nodes: [CanonicalNode],
        baseNodes: [CanonicalNode]
    ) -> String {
        let allNodes = Dictionary((nodes + baseNodes).map { ($0.syncId, $0) }, uniquingKeysWith: { a, _ in a })
        func stableKey(_ syncId: String) -> String {
            if syncId == LogicalRoot.bar.rawValue || syncId == LogicalRoot.menu.rawValue { return syncId }
            guard let n = allNodes[syncId] else { return syncId }
            return "c:\(n.chromeId ?? "")|s:\(n.safariUUID ?? "")|t:\(n.title)|u:\(URLNormalizer.normalize(n.url) ?? "")"
        }

        let parts = operations.map { op -> String in
            switch op {
            case .createFolder(let sid, let pid, let title, _):
                return "CF|\(stableKey(sid))|\(stableKey(pid))|\(title)"
            case .createBookmark(let sid, let pid, let title, let url, _):
                return "CB|\(stableKey(sid))|\(stableKey(pid))|\(title)|\(URLNormalizer.normalize(url) ?? url)"
            case .update(let sid, let title, let url):
                return "UP|\(stableKey(sid))|\(title)|\(URLNormalizer.normalize(url) ?? "")"
            case .move(let sid, let pid, _):
                return "MV|\(stableKey(sid))|\(stableKey(pid))"
            case .reorder(let pid, let ordered):
                return "RO|\(stableKey(pid))|\(ordered.map(stableKey).joined(separator: ","))"
            case .delete(let sid):
                return "DL|\(stableKey(sid))"
            }
        }
        return URLNormalizer.sha256Hex(parts.joined(separator: "\n"))
    }

    private func buildPartialBaseForDeferredSafari(
        previousBaseNodes: [CanonicalNode],
        previousBaseOrders: [String: [String]],
        resolvedNodes: [CanonicalNode],
        resolvedOrders: [String: [String]],
        pendingSafariOps: [PatchOperation]
    ) -> ([CanonicalNode], [String: [String]]) {
        var safariPendingNodeIds = Set<String>()
        var safariPendingDeleteIds = Set<String>()
        var safariPendingReorderParents = Set<String>()

        for op in pendingSafariOps {
            switch op {
            case .createFolder(let sid, _, _, _),
                 .createBookmark(let sid, _, _, _, _),
                 .update(let sid, _, _),
                 .move(let sid, _, _):
                safariPendingNodeIds.insert(sid)
            case .delete(let sid):
                safariPendingDeleteIds.insert(sid)
            case .reorder(let pid, _):
                safariPendingReorderParents.insert(pid)
            }
        }

        let prevById = Dictionary(uniqueKeysWithValues: previousBaseNodes.map { ($0.syncId, $0) })
        var partialById: [String: CanonicalNode] = [:]

        for node in resolvedNodes {
            if safariPendingNodeIds.contains(node.syncId) {
                if let prev = prevById[node.syncId] {
                    partialById[prev.syncId] = prev
                }
            } else if node.chromeId != nil && node.safariUUID != nil {
                partialById[node.syncId] = node
            }
        }

        for delId in safariPendingDeleteIds {
            if let prev = prevById[delId] {
                partialById[delId] = prev
            }
        }

        let validIds = Set(partialById.keys)
        var partialOrders: [String: [String]] = [:]
        let allParents = Set(previousBaseOrders.keys).union(resolvedOrders.keys)
        for pid in allParents {
            let sourceOrder = safariPendingReorderParents.contains(pid)
                ? (previousBaseOrders[pid] ?? resolvedOrders[pid] ?? [])
                : (resolvedOrders[pid] ?? previousBaseOrders[pid] ?? [])
            partialOrders[pid] = sourceOrder.filter { validIds.contains($0) }
        }

        let sortedNodes = partialById.values.sorted { ($0.parentSyncId, $0.orderIndex, $0.syncId) < ($1.parentSyncId, $1.orderIndex, $1.syncId) }
        return (sortedNodes, partialOrders)
    }

    private func flushDeferredSafariWritesUnlocked(force: Bool) {
        guard !deferredSafariQueues.isEmpty else { return }
        if !force && isSafariRunningProvider() { return }

        let queuedEntries = deferredSafariQueues.values.sorted { $0.profileKey < $1.profileKey }
        var anyFlushed = false

        for queued in queuedEntries {
            do {
                _ = try backupManager.createBackup(
                    safariPlistURL: safariStore.plistURL,
                    chromeSnapshot: queued.chromeSnapshot,
                    reason: "flush-deferred-safari-\(queued.profileKey)",
                    chromeOpCount: 0,
                    safariOpCount: queued.operations.count
                )

                let result = try safariStore.applyInPlacePatches(
                    queued.operations,
                    syncIdToSafariUUID: queued.syncIdToSafariUUID
                )
                safariWatcher.recordSelfWrite(sha256: result.writtenDataSHA256, cooldownSeconds: 2.5)

                var safariMap = queued.syncIdToSafariUUID
                for (sid, uuid) in result.createdUUIDBySyncId {
                    safariMap[sid] = uuid
                }
                let chromeMap = Dictionary(
                    queued.pendingBaseNodes.compactMap { n in n.chromeId.map { (n.syncId, $0) } },
                    uniquingKeysWith: { a, _ in a }
                )
                let finalizedNodes = fillNativeIds(queued.pendingBaseNodes, chromeMap: chromeMap, safariMap: safariMap)

                let now = Date().timeIntervalSince1970
                try sqliteStore.saveSyncState(
                    forProfile: queued.profileKey,
                    nodes: finalizedNodes,
                    folderOrders: queued.pendingFolderOrders,
                    timestamp: now
                )
                deferredSafariQueues.removeValue(forKey: queued.profileKey)
                lastSyncedAt = now
                try? sqliteStore.setMeta(MetaKey.lastSyncedAt, value: String(now))
                anyFlushed = true
                log(.info, action: "flush", source: .safari, summary: "[\(displayName(for: queued.profileKey))] 已将暂存的 \(queued.operations.count) 项变更落盘至 Safari")
            } catch {
                status = .error("Safari 暂存写入失败: \(error.localizedDescription)")
                log(.error, action: "flush", source: .safari, summary: "[\(displayName(for: queued.profileKey))] \(error.localizedDescription)")
            }
        }

        status = deferredStatusOrIdleUnlocked()

        // After flushing deferred Safari writes, immediately propagate the updated Safari hub to all online sibling profiles!
        if anyFlushed && udsServer.activeClients().count > 1 {
            performLiveSyncAllUnlocked(triggerSource: .safari, priorityClientId: nil)
        }
    }

    private func fillNativeIds(
        _ nodes: [CanonicalNode],
        chromeMap: [String: String],
        safariMap: [String: String]
    ) -> [CanonicalNode] {
        nodes.map { node in
            var copy = node
            if copy.chromeId == nil { copy.chromeId = chromeMap[node.syncId] }
            if copy.safariUUID == nil { copy.safariUUID = safariMap[node.syncId] }
            return copy
        }
    }

    private func log(_ level: SyncLogLevel, action: String, source: SyncSource, summary: String) {
        try? sqliteStore.appendLog(level: level, action: action, source: source, summary: summary)
    }

    private func buildStateSnapshotUnlocked() -> CoordinatorStateSnapshot {
        let logs = (try? sqliteStore.fetchRecentLogs(limit: 50)) ?? []
        return CoordinatorStateSnapshot(
            status: status,
            lastSyncedAt: lastSyncedAt,
            autoSyncEnabled: autoSyncEnabled,
            safariWritePolicy: safariWritePolicy,
            conflictPreference: conflictPreference,
            hasFullDiskAccess: safariStore.checkReadAccess(),
            availableProfiles: availableProfiles,
            boundProfileDirs: boundProfileDirs,
            boundProfileDir: boundProfileDirs.first,
            connectedClients: connectedClients,
            deferredSafariOperationCount: totalDeferredCountUnlocked(),
            pendingDeletionApproval: pendingApproval?.approval,
            recentLogs: logs
        )
    }

    private func publishStateUnlocked() {
        let snap = buildStateSnapshotUnlocked()
        onStateChanged?(snap)
    }
}
