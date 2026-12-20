import BookmarkBridgeCore
import Darwin
import Foundation

// Ignore SIGPIPE so socket disconnects never terminate the bridge process.
signal(SIGPIPE, SIG_IGN)

// Mode 1: Safe real-machine Safari+iCloud probe CLI
if let probeIdx = CommandLine.arguments.firstIndex(of: "--safari-probe") {
    let nextIdx = probeIdx + 1
    let stepRaw = nextIdx < CommandLine.arguments.count ? CommandLine.arguments[nextIdx] : "all"
    let step = SafariProbeRunner.Step(rawValue: stepRaw) ?? .all
    exit(SafariProbeRunner.run(step: step))
}

// Mode 2: Stateless Native Messaging Host (stdin/stdout <-> UDS 4-byte framed forwarder)
final class NativeMessagingBridge {
    private let socketPath: String
    private let lock = NSLock()
    private var currentSocketFD: Int32 = -1
    private var lastHelloFrame: Data?
    private var shouldStop = false
    private let stdoutLock = NSLock()
    private let connectedSemaphore = DispatchSemaphore(value: 0)

    init(socketPath: String = UDSServer.defaultSocketPath) {
        self.socketPath = socketPath
    }

    func run() {
        // Background thread maintains UDS connection with calm exponential backoff & forwards UDS -> stdout.
        let udsThread = Thread { [weak self] in
            self?.udsConnectionLoop()
        }
        udsThread.name = "BookmarkBridgeHost.UDS"
        udsThread.start()

        // Main thread blocks on stdin (0% idle CPU) and forwards Chrome -> UDS.
        while let frame = FramedJSONChannel.readFrame(from: STDIN_FILENO) {
            if let header = try? JSONDecoder().decode(BridgeEnvelopeHeader.self, from: frame),
               header.type == .hello {
                lock.lock()
                lastHelloFrame = frame
                lock.unlock()
            }

            let fd = currentFD()
            if fd >= 0 {
                if !FramedJSONChannel.writeFrame(frame, to: fd) {
                    closeCurrentSocket(expectedFD: fd)
                }
            }
        }

        // Chrome closed stdin -> terminate cleanly.
        lock.lock()
        shouldStop = true
        let fd = currentSocketFD
        currentSocketFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private func udsConnectionLoop() {
        var backoffSeconds: Double = 0.5

        while !isStopped() {
            if let fd = connectUDS() {
                backoffSeconds = 0.5
                lock.lock()
                currentSocketFD = fd
                let replayHello = lastHelloFrame
                lock.unlock()

                // Replay last hello automatically after BookmarkBridge.app restarts.
                if let replayHello {
                    _ = FramedJSONChannel.writeFrame(replayHello, to: fd)
                }

                // Block reading UDS -> stdout until app disconnects.
                while let frame = FramedJSONChannel.readFrame(from: fd) {
                    stdoutLock.lock()
                    let ok = FramedJSONChannel.writeFrame(frame, to: STDOUT_FILENO)
                    stdoutLock.unlock()
                    if !ok {
                        lock.lock()
                        shouldStop = true
                        lock.unlock()
                        break
                    }
                }

                closeCurrentSocket(expectedFD: fd)
            }

            if isStopped() { break }
            Thread.sleep(forTimeInterval: backoffSeconds)
            backoffSeconds = min(backoffSeconds * 2.0, 10.0)
        }
    }

    private func connectUDS() -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < maxLen else {
            Darwin.close(fd)
            return nil
        }
        _ = socketPath.withCString { cStr in
            strncpy(&addr.sun_path.0, cStr, maxLen - 1)
        }

        let res = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func currentFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return currentSocketFD
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return shouldStop
    }

    private func closeCurrentSocket(expectedFD: Int32) {
        lock.lock()
        if currentSocketFD == expectedFD {
            currentSocketFD = -1
        }
        lock.unlock()
        Darwin.shutdown(expectedFD, SHUT_RDWR)
        Darwin.close(expectedFD)
    }
}

let bridge = NativeMessagingBridge()
bridge.run()
