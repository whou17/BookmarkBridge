import Foundation

public struct TestFailure: Error, CustomStringConvertible {
    public let message: String
    public let file: String
    public let line: UInt

    public var description: String {
        "\(URL(fileURLWithPath: file).lastPathComponent):\(line): \(message)"
    }
}

public func assertEqual<T: Equatable>(
    _ lhs: T,
    _ rhs: T,
    _ message: String = "",
    file: String = #file,
    line: UInt = #line
) throws {
    if lhs != rhs {
        let detail = message.isEmpty ? "Expected \(rhs), got \(lhs)" : "\(message) (expected \(rhs), got \(lhs))"
        throw TestFailure(message: detail, file: file, line: line)
    }
}

public func assertTrue(
    _ condition: Bool,
    _ message: String = "Expected true",
    file: String = #file,
    line: UInt = #line
) throws {
    if !condition {
        throw TestFailure(message: message, file: file, line: line)
    }
}

public func assertFalse(
    _ condition: Bool,
    _ message: String = "Expected false",
    file: String = #file,
    line: UInt = #line
) throws {
    if condition {
        throw TestFailure(message: message, file: file, line: line)
    }
}

public func assertNil<T>(
    _ value: T?,
    _ message: String = "Expected nil",
    file: String = #file,
    line: UInt = #line
) throws {
    if let value {
        throw TestFailure(message: "\(message) (got \(value))", file: file, line: line)
    }
}

public func assertNotNil<T>(
    _ value: T?,
    _ message: String = "Expected non-nil",
    file: String = #file,
    line: UInt = #line
) throws {
    if value == nil {
        throw TestFailure(message: message, file: file, line: line)
    }
}

public struct TestCaseEntry {
    public let name: String
    public let run: () throws -> Void
}

public func runSuites(_ suites: [(String, [TestCaseEntry])]) -> Int32 {
    var passed = 0
    var failed = 0

    for (suiteName, cases) in suites {
        print("=== Suite: \(suiteName) ===")
        for entry in cases {
            do {
                try entry.run()
                print("  [PASS] \(entry.name)")
                passed += 1
            } catch {
                fputs("  [FAIL] \(entry.name): \(error)\n", stderr)
                failed += 1
            }
        }
    }

    print("\nSummary: \(passed) passed, \(failed) failed")
    return failed == 0 ? 0 : 1
}
