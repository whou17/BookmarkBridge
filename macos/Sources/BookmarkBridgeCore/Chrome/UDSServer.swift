import Darwin
import Foundation

public enum UDSServerError: Error, LocalizedError {
    case socketPathTooLong(String)
    case socketCreateFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case noActiveClient
    case requestTimedOut(String)
    case writeFailed

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let p): return "Socket path exceeds sun_path limit: \(p)"
        case .socketCreateFailed(let e): return "socket() failed: errno \(e)"
        case .bindFailed(let e): return "bind() failed: errno \(e)"
        case .listenFailed(let e): return "listen() failed: errno \(e)"
        case .noActiveClient: return "No active Chrome extension client connected"
        case .requestTimedOut(let id): return "Timed out waiting for Chrome response (\(id))"
        case .writeFailed: return "Failed to write frame to Chrome client"
        }
    }
}

public struct ConnectedClientInfo: Equatable, Sendable {
    public let clientId: String
    public var instanceId: String?
    public var matchedProfileDir: String?
    public var role: ClientRole
}

/// Event-driven multi-client Unix Domain Socket server (`AF_UNIX` / `SOCK_STREAM`).
/// Uses blocking `accept()` and per-client blocking `read()` on background queues -> 0% idle CPU.
public final class UDSServer {
    public static var defaultSocketPath: String {
        ProcessInfo.processInfo.environment["BOOKMARK_BRIDGE_SOCKET"] ?? "/tmp/bookmark_bridge.sock"
    }

    public let socketPath: String

    private final class ClientConnection {
        let id: String
        let fd: Int32
        let writeLock = NSLock()
        var instanceId: String?
        var matchedProfileDir: String?
        var role: ClientRole = .standby

        init(id: String, fd: Int32) {
            self.id = id
            self.fd = fd
        }

        @discardableResult
        func send(_ data: Data) -> Bool {
            writeLock.lock()
            defer { writeLock.unlock() }
            return FramedJSONChannel.writeFrame(data, to: fd)
        }

        func close() {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var isRunning = false
    private var clients: [String: ClientConnection] = [:]
    private var pendingWaiters: [String: (Data) -> Void] = [:]

    private let acceptQueue = DispatchQueue(label: "com.bookmarkbridge.uds.accept", qos: .utility)

    public var onHello: ((_ clientId: String, _ payload: HelloPayload) -> WelcomePayload)?
    public var onBindProfile: ((_ clientId: String, _ payload: BindProfilePayload) -> Void)?
    public var onBookmarkEvents: ((_ clientId: String, _ payload: BookmarkEventsPayload) -> Void)?
    public var onClientsChanged: ((_ clients: [ConnectedClientInfo]) -> Void)?

    public init(socketPath: String = UDSServer.defaultSocketPath) {
        self.socketPath = socketPath
    }

    deinit {
        stop()
    }

    public func start() throws {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return
        }

        // Remove stale socket file if present.
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let err = errno
            stateLock.unlock()
            throw UDSServerError.socketCreateFailed(err)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < maxLen else {
            Darwin.close(fd)
            stateLock.unlock()
            throw UDSServerError.socketPathTooLong(socketPath)
        }

        _ = socketPath.withCString { cStr in
            strncpy(&addr.sun_path.0, cStr, maxLen - 1)
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            stateLock.unlock()
            throw UDSServerError.bindFailed(err)
        }

        // Restrict socket permissions strictly to the current user (rw-------).
        chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(socketPath)
            stateLock.unlock()
            throw UDSServerError.listenFailed(err)
        }

        listenFD = fd
        isRunning = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    public func stop() {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        isRunning = false
        let fd = listenFD
        listenFD = -1
        let activeClients = Array(clients.values)
        clients.removeAll()
        pendingWaiters.removeAll()
        stateLock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        unlink(socketPath)
        for c in activeClients {
            c.close()
        }
        notifyClientsChanged()
    }

    public func connectedClients() -> [ConnectedClientInfo] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return clients.values.map {
            ConnectedClientInfo(
                clientId: $0.id,
                instanceId: $0.instanceId,
                matchedProfileDir: $0.matchedProfileDir,
                role: $0.role
            )
        }
    }

    public var hasActiveClient: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return clients.values.contains { $0.role == .active }
    }

    public func activeClients() -> [ConnectedClientInfo] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return clients.values
            .filter { $0.role == .active }
            .map {
                ConnectedClientInfo(
                    clientId: $0.id,
                    instanceId: $0.instanceId,
                    matchedProfileDir: $0.matchedProfileDir,
                    role: $0.role
                )
            }
            .sorted { ($0.matchedProfileDir ?? $0.clientId) < ($1.matchedProfileDir ?? $1.clientId) }
    }

    public func clientInfo(for clientId: String) -> ConnectedClientInfo? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let c = clients[clientId] else { return nil }
        return ConnectedClientInfo(
            clientId: c.id,
            instanceId: c.instanceId,
            matchedProfileDir: c.matchedProfileDir,
            role: c.role
        )
    }

    /// Updates a client's role/metadata and pushes a fresh `welcome` envelope to notify Chrome UI.
    public func sendWelcome(to clientId: String, welcome: WelcomePayload) {
        stateLock.lock()
        guard let client = clients[clientId] else {
            stateLock.unlock()
            return
        }
        client.role = welcome.role
        client.matchedProfileDir = welcome.matchedProfileDir
        stateLock.unlock()

        if let data = try? FramedJSONChannel.encodeEnvelope(BridgeEnvelope(type: .welcome, payload: welcome)) {
            _ = client.send(data)
        }
        notifyClientsChanged()
    }

    /// Re-evaluates all connected clients when bound profile set changes.
    public func broadcastRoles(using evaluator: (ConnectedClientInfo) -> WelcomePayload) {
        let snapshot = connectedClients()
        for info in snapshot {
            let welcome = evaluator(info)
            sendWelcome(to: info.clientId, welcome: welcome)
        }
    }

    /// Sends `request_snapshot` to a specific active Chrome client and awaits `tree_snapshot`.
    public func requestSnapshot(from clientId: String, timeout: TimeInterval = 10.0) throws -> BrowserSnapshot {
        let client = try clientOrThrow(clientId)
        let requestId = UUID().uuidString
        let env = BridgeEnvelope(type: .requestSnapshot, requestId: requestId, payload: EmptyPayload())
        let data = try FramedJSONChannel.encodeEnvelope(env)

        let rawResponse = try sendAndAwait(client: client, requestId: requestId, data: data, timeout: timeout)
        let decoded = try JSONDecoder().decode(BridgeEnvelope<BrowserSnapshot>.self, from: rawResponse)
        return decoded.payload
    }

    /// Sends `apply_patch` to a specific active Chrome client and awaits `patch_ack`.
    public func applyPatch(
        _ operations: [WirePatchOperation],
        to clientId: String,
        timeout: TimeInterval = 15.0
    ) throws -> PatchAckPayload {
        let client = try clientOrThrow(clientId)
        let requestId = UUID().uuidString
        let env = BridgeEnvelope(type: .applyPatch, requestId: requestId, payload: ApplyPatchPayload(operations: operations))
        let data = try FramedJSONChannel.encodeEnvelope(env)

        let rawResponse = try sendAndAwait(client: client, requestId: requestId, data: data, timeout: timeout)
        let decoded = try JSONDecoder().decode(BridgeEnvelope<PatchAckPayload>.self, from: rawResponse)
        return decoded.payload
    }

    /// Sends `request_snapshot` to the first active Chrome client and awaits `tree_snapshot`.
    public func requestActiveSnapshot(timeout: TimeInterval = 10.0) throws -> BrowserSnapshot {
        let client = try activeClientOrThrow()
        return try requestSnapshot(from: client.id, timeout: timeout)
    }

    /// Sends `apply_patch` to the first active Chrome client and awaits `patch_ack`.
    public func applyPatchToActiveClient(
        _ operations: [WirePatchOperation],
        timeout: TimeInterval = 15.0
    ) throws -> PatchAckPayload {
        let client = try activeClientOrThrow()
        return try applyPatch(operations, to: client.id, timeout: timeout)
    }

    // MARK: - Private Internals

    private func clientOrThrow(_ clientId: String) throws -> ClientConnection {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let client = clients[clientId] else {
            throw UDSServerError.noActiveClient
        }
        return client
    }

    private func activeClientOrThrow() throws -> ClientConnection {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let client = clients.values.first(where: { $0.role == .active }) else {
            throw UDSServerError.noActiveClient
        }
        return client
    }

    private func sendAndAwait(
        client: ClientConnection,
        requestId: String,
        data: Data,
        timeout: TimeInterval
    ) throws -> Data {
        let sem = DispatchSemaphore(value: 0)
        var receivedData: Data?

        stateLock.lock()
        pendingWaiters[requestId] = { payloadData in
            receivedData = payloadData
            sem.signal()
        }
        stateLock.unlock()

        guard client.send(data) else {
            stateLock.lock()
            pendingWaiters.removeValue(forKey: requestId)
            stateLock.unlock()
            throw UDSServerError.writeFailed
        }

        let waitResult = sem.wait(timeout: .now() + timeout)
        stateLock.lock()
        pendingWaiters.removeValue(forKey: requestId)
        stateLock.unlock()

        if waitResult == .timedOut || receivedData == nil {
            throw UDSServerError.requestTimedOut(requestId)
        }
        return receivedData!
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &len)
                }
            }

            if clientFD < 0 {
                if errno == EINTR { continue }
                break // listenFD closed on stop()
            }

            // Prevent SIGPIPE on broken client writes.
            var one: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            let clientId = UUID().uuidString
            let conn = ClientConnection(id: clientId, fd: clientFD)

            stateLock.lock()
            clients[clientId] = conn
            stateLock.unlock()
            notifyClientsChanged()

            let clientQueue = DispatchQueue(label: "com.bookmarkbridge.uds.client.\(clientId.prefix(8))", qos: .utility)
            clientQueue.async { [weak self] in
                self?.clientReadLoop(conn: conn)
            }
        }
    }

    private func clientReadLoop(conn: ClientConnection) {
        while let frame = FramedJSONChannel.readFrame(from: conn.fd) {
            handleFrame(frame, from: conn)
        }

        conn.close()
        stateLock.lock()
        clients.removeValue(forKey: conn.id)
        stateLock.unlock()
        notifyClientsChanged()
    }

    private func handleFrame(_ frame: Data, from conn: ClientConnection) {
        guard let header = try? JSONDecoder().decode(BridgeEnvelopeHeader.self, from: frame) else {
            return
        }

        // Check if this frame resolves an in-flight RPC waiter (tree_snapshot / patch_ack).
        stateLock.lock()
        let waiter = pendingWaiters.removeValue(forKey: header.requestId)
        stateLock.unlock()
        if let waiter {
            waiter(frame)
            return
        }

        switch header.type {
        case .hello:
            guard let env = try? JSONDecoder().decode(BridgeEnvelope<HelloPayload>.self, from: frame) else { return }
            stateLock.lock()
            conn.instanceId = env.payload.instanceId
            stateLock.unlock()
            if let welcome = onHello?(conn.id, env.payload) {
                sendWelcome(to: conn.id, welcome: welcome)
            }

        case .bindProfile:
            guard let env = try? JSONDecoder().decode(BridgeEnvelope<BindProfilePayload>.self, from: frame) else { return }
            stateLock.lock()
            conn.instanceId = env.payload.instanceId
            stateLock.unlock()
            onBindProfile?(conn.id, env.payload)

        case .bookmarkEvents:
            guard let env = try? JSONDecoder().decode(BridgeEnvelope<BookmarkEventsPayload>.self, from: frame) else { return }
            stateLock.lock()
            let isActive = (conn.role == .active)
            stateLock.unlock()
            if isActive {
                onBookmarkEvents?(conn.id, env.payload)
            }

        default:
            break
        }
    }

    private func notifyClientsChanged() {
        let snapshot = connectedClients()
        onClientsChanged?(snapshot)
    }
}
