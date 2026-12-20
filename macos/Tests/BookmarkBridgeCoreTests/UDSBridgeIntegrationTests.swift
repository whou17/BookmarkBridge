import Foundation
import BookmarkBridgeCore

public enum UDSBridgeIntegrationSuite {
    public static func allTests() -> [TestCaseEntry] {
        [
            TestCaseEntry(name: "testChromeProfileDiscoveryMatchesSignedInAndLocalProfiles", run: testChromeProfileDiscoveryMatchesSignedInAndLocalProfiles),
            TestCaseEntry(name: "testHostProcessToUDSServerBidirectionalAndReconnect", run: testHostProcessToUDSServerBidirectionalAndReconnect)
        ]
    }

    static func testChromeProfileDiscoveryMatchesSignedInAndLocalProfiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkBridge-ChromeDiscovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Write Local State with 1 signed-in profile and 1 unsigned-in local profile
        let localState: [String: Any] = [
            "profile": [
                "info_cache": [
                    "Default": [
                        "name": "Work",
                        "user_name": "work@example.com",
                        "gaia_id": "gaia-12345"
                    ],
                    "Profile 1": [
                        "name": "Local Personal",
                        "user_name": "",
                        "gaia_id": ""
                    ]
                ]
            ]
        ]
        let lsData = try JSONSerialization.data(withJSONObject: localState)
        try lsData.write(to: tempDir.appendingPathComponent("Local State"))

        // Write Profile 1's on-disk Bookmarks JSON
        let p1Dir = tempDir.appendingPathComponent("Profile 1")
        try FileManager.default.createDirectory(at: p1Dir, withIntermediateDirectories: true)
        let p1Bookmarks: [String: Any] = [
            "roots": [
                "bookmark_bar": [
                    "date_added": "13350000000000000",
                    "children": [
                        ["id": "10", "type": "url", "name": "Rust", "url": "https://rust-lang.org"]
                    ]
                ],
                "other": [
                    "date_added": "13350000000000000",
                    "children": []
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: p1Bookmarks)
            .write(to: p1Dir.appendingPathComponent("Bookmarks"))

        let discovery = ChromeProfileDiscovery(chromeUserDataURL: tempDir)
        let profiles = discovery.listProfiles()
        try assertEqual(profiles.count, 2)
        try assertEqual(profiles[0].directoryName, "Default")
        try assertEqual(profiles[1].directoryName, "Profile 1")

        // 1. Match signed-in profile by email
        let matchedSignedIn = discovery.matchProfileDirectory(
            instanceId: "inst-work",
            email: "work@example.com",
            gaiaId: nil,
            fingerprint: BookmarkFingerprint(totalCount: 0, sampleDigest: "empty"),
            savedInstanceBindings: [:]
        )
        try assertEqual(matchedSignedIn, "Default")

        // 2. Match unsigned-in local profile by on-disk bookmark fingerprint!
        let expectedDigest = URLNormalizer.sha256Hex("10|bookmark|https://rust-lang.org")
        let matchedLocal = discovery.matchProfileDirectory(
            instanceId: "inst-local",
            email: nil,
            gaiaId: nil,
            fingerprint: BookmarkFingerprint(totalCount: 1, sampleDigest: expectedDigest),
            savedInstanceBindings: [:]
        )
        try assertEqual(matchedLocal, "Profile 1")
    }

    static func testHostProcessToUDSServerBidirectionalAndReconnect() throws {
        guard let hostBinPath = ProcessInfo.processInfo.environment["BOOKMARK_BRIDGE_HOST_BIN"],
              FileManager.default.isExecutableFile(atPath: hostBinPath) else {
            // Skip subprocess test only if invoked outside test-macos.sh without host binary path
            return
        }

        let socketPath = "/tmp/bb-test-\(UUID().uuidString.prefix(8)).sock"
        let server = UDSServer(socketPath: socketPath)

        var boundInstanceId = "inst-1"
        let reconnectSem = DispatchSemaphore(value: 0)
        var awaitingReconnect = false
        var helloCount = 0

        server.onHello = { _, payload in
            helloCount += 1
            if awaitingReconnect {
                reconnectSem.signal()
            }
            let isActive = (payload.instanceId == boundInstanceId)
            return WelcomePayload(
                role: isActive ? .active : .standby,
                matchedProfileDir: payload.instanceId == "inst-1" ? "Default" : "Profile 1",
                boundProfileDir: boundInstanceId == "inst-1" ? "Default" : "Profile 1"
            )
        }

        server.onBindProfile = { _, payload in
            boundInstanceId = payload.instanceId
            server.broadcastRoles { info in
                let isActive = (info.instanceId == boundInstanceId)
                return WelcomePayload(
                    role: isActive ? .active : .standby,
                    matchedProfileDir: info.matchedProfileDir,
                    boundProfileDir: boundInstanceId == "inst-1" ? "Default" : "Profile 1"
                )
            }
        }

        try server.start()
        defer { server.stop() }

        func spawnHost() throws -> (Process, Pipe, Pipe) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: hostBinPath)
            var env = ProcessInfo.processInfo.environment
            env["BOOKMARK_BRIDGE_SOCKET"] = socketPath
            proc.environment = env
            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            proc.standardInput = stdinPipe
            proc.standardOutput = stdoutPipe
            try proc.run()
            return (proc, stdinPipe, stdoutPipe)
        }

        let (host1, in1, out1) = try spawnHost()
        let (host2, in2, out2) = try spawnHost()
        defer {
            in1.fileHandleForWriting.closeFile()
            in2.fileHandleForWriting.closeFile()
            host1.terminate()
            host2.terminate()
        }

        // Client 1 hello -> active
        let hello1 = try FramedJSONChannel.encodeEnvelope(BridgeEnvelope(
            type: .hello,
            payload: HelloPayload(extensionId: "ext-1", instanceId: "inst-1", fingerprint: BookmarkFingerprint(totalCount: 1, sampleDigest: "d1"))
        ))
        try assertTrue(FramedJSONChannel.writeFrame(hello1, to: in1.fileHandleForWriting.fileDescriptor))

        guard let welcome1Raw = FramedJSONChannel.readFrame(from: out1.fileHandleForReading.fileDescriptor) else {
            throw TestFailure(message: "Failed to read welcome1 from host1", file: #file, line: #line)
        }
        let welcome1 = try JSONDecoder().decode(BridgeEnvelope<WelcomePayload>.self, from: welcome1Raw)
        try assertEqual(welcome1.type, .welcome)
        try assertEqual(welcome1.payload.role, .active)

        // Client 2 hello -> standby
        let hello2 = try FramedJSONChannel.encodeEnvelope(BridgeEnvelope(
            type: .hello,
            payload: HelloPayload(extensionId: "ext-1", instanceId: "inst-2", fingerprint: BookmarkFingerprint(totalCount: 0, sampleDigest: "d2"))
        ))
        try assertTrue(FramedJSONChannel.writeFrame(hello2, to: in2.fileHandleForWriting.fileDescriptor))

        guard let welcome2Raw = FramedJSONChannel.readFrame(from: out2.fileHandleForReading.fileDescriptor) else {
            throw TestFailure(message: "Failed to read welcome2 from host2", file: #file, line: #line)
        }
        let welcome2 = try JSONDecoder().decode(BridgeEnvelope<WelcomePayload>.self, from: welcome2Raw)
        try assertEqual(welcome2.payload.role, .standby)

        // Server -> Host1 request_snapshot round-trip
        let snapDone = DispatchSemaphore(value: 0)
        var fetchedSnap: BrowserSnapshot?
        DispatchQueue.global().async {
            fetchedSnap = try? server.requestActiveSnapshot(timeout: 5.0)
            snapDone.signal()
        }

        guard let reqRaw = FramedJSONChannel.readFrame(from: out1.fileHandleForReading.fileDescriptor) else {
            throw TestFailure(message: "Host1 did not receive request_snapshot", file: #file, line: #line)
        }
        let reqHeader = try JSONDecoder().decode(BridgeEnvelopeHeader.self, from: reqRaw)
        try assertEqual(reqHeader.type, .requestSnapshot)

        let mockSnap = BrowserSnapshot(rootBarChildren: [
            BrowserBookmarkNode(nativeId: "101", nodeType: .bookmark, title: "HelloBridge", url: "https://bridge.test")
        ])
        let respData = try FramedJSONChannel.encodeEnvelope(BridgeEnvelope(type: .treeSnapshot, requestId: reqHeader.requestId, payload: mockSnap))
        try assertTrue(FramedJSONChannel.writeFrame(respData, to: in1.fileHandleForWriting.fileDescriptor))

        try assertEqual(snapDone.wait(timeout: .now() + 5.0), .success)
        try assertEqual(fetchedSnap?.rootBarChildren.first?.title, "HelloBridge")

        // Host2 triggers bind_profile -> roles swap cleanly!
        let bindData = try FramedJSONChannel.encodeEnvelope(BridgeEnvelope(
            type: .bindProfile,
            payload: BindProfilePayload(instanceId: "inst-2", fingerprint: BookmarkFingerprint(totalCount: 0, sampleDigest: "d2"))
        ))
        try assertTrue(FramedJSONChannel.writeFrame(bindData, to: in2.fileHandleForWriting.fileDescriptor))

        guard let updated1Raw = FramedJSONChannel.readFrame(from: out1.fileHandleForReading.fileDescriptor),
              let updated2Raw = FramedJSONChannel.readFrame(from: out2.fileHandleForReading.fileDescriptor) else {
            throw TestFailure(message: "Missing updated welcome after bind_profile", file: #file, line: #line)
        }
        let updated1 = try JSONDecoder().decode(BridgeEnvelope<WelcomePayload>.self, from: updated1Raw)
        let updated2 = try JSONDecoder().decode(BridgeEnvelope<WelcomePayload>.self, from: updated2Raw)
        try assertEqual(updated1.payload.role, .standby)
        try assertEqual(updated2.payload.role, .active)

        // Verify reconnect + automatic hello replay after UDSServer restarts!
        let priorHellos = helloCount
        awaitingReconnect = true
        server.stop()
        try server.start()
        try assertEqual(reconnectSem.wait(timeout: .now() + 5.0), .success)
        try assertTrue(helloCount > priorHellos)
    }
}

#if canImport(XCTest)
import XCTest

final class UDSBridgeIntegrationXCTests: XCTestCase {
    func testAll() throws {
        for entry in UDSBridgeIntegrationSuite.allTests() {
            try entry.run()
        }
    }
}
#endif
