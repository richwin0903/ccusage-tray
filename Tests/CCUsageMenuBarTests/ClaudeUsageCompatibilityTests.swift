import Foundation

private func unwrap<T>(_ value: T?) throws -> T {
    guard let value else { throw TestFailure.failed("Expected a value") }
    return value
}
private enum TestFailure: Error { case failed(String) }
private func expectEqual<T: Equatable>(_ actual: T, _ expected: T) throws {
    guard actual == expected else { throw TestFailure.failed("Expected \(expected), got \(actual)") }
}
private func expect(_ condition: Bool) throws {
    guard condition else { throw TestFailure.failed("Assertion failed") }
}

@main
struct ClaudeUsageCompatibilityTests {
    static func main() async throws {
        let tests = Self()
        try tests.testNormalizePreservesUsageAndNamedAdvisor()
        try tests.testUnrelatedNullAndPartialLinesAreUnchanged()
        try await tests.testSnapshotTracksUpdatesDeletionAndMultipleRoots()
        try await tests.testCCUsageCountsPreviouslySkippedRecordAndDeduplicatesIt()
        print("PASS: normalization, partial logs, incremental snapshots, deletion, multiple roots, and ccusage deduplication")
    }
    private func fixture(output: Int = 20) -> Data {
        Data("""
        {"type":"assistant","timestamp":"2026-09-14T02:00:00.000Z","version":"2.1.267","sessionId":"session-a","requestId":"request-a","message":{"id":"message-a","model":"claude-fable-5-1","content":[],"usage":{"input_tokens":10,"output_tokens":\(output),"cache_creation_input_tokens":30,"cache_read_input_tokens":40,"iterations":[{"type":"message","model":null,"input_tokens":10,"output_tokens":\(output)}]}}}

        """.utf8)
    }

    func testNormalizePreservesUsageAndNamedAdvisor() throws {
        var entry = try unwrap(JSONSerialization.jsonObject(with: fixture()) as? [String: Any])
        var message = try unwrap(entry["message"] as? [String: Any])
        var usage = try unwrap(message["usage"] as? [String: Any])
        var iterations = try unwrap(usage["iterations"] as? [[String: Any]])
        iterations.append(["type": "advisor_message", "model": "advisor-model", "input_tokens": 3])
        usage["iterations"] = iterations
        message["usage"] = usage
        entry["message"] = message
        let original = try JSONSerialization.data(withJSONObject: entry)
        let normalized = try ClaudeUsageCompatibility.normalize(original)
        let result = try unwrap(JSONSerialization.jsonObject(with: normalized) as? [String: Any])
        let newMessage = try unwrap(result["message"] as? [String: Any])
        let newUsage = try unwrap(newMessage["usage"] as? [String: Any])
        let newIterations = try unwrap(newUsage["iterations"] as? [[String: Any]])
        try expect(newIterations[0]["model"] == nil)
        try expectEqual(newIterations[1]["model"] as? String, "advisor-model")
        try expectEqual(newUsage["output_tokens"] as? Int, 20)
        try expectEqual(newUsage["cache_creation_input_tokens"] as? Int, 30)
        try expectEqual(newMessage["model"] as? String, "claude-fable-5-1")
        try expectEqual(try ClaudeUsageCompatibility.normalize(normalized), normalized)
    }

    func testUnrelatedNullAndPartialLinesAreUnchanged() throws {
        let original = Data("{\"message\":{\"model\":null,\"usage\":{\"iterations\":[]}}}\n{\"incomplete\":".utf8)
        try expectEqual(try ClaudeUsageCompatibility.normalize(original), original)
    }

    func testSnapshotTracksUpdatesDeletionAndMultipleRoots() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("claude/projects/project-a/session-a.jsonl")
        let second = root.appendingPathComponent("second/projects/project-b/session-b.jsonl")
        for file in [source, second] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fixture().write(to: file)
        }
        let store = ClaudeUsageCompatibility(directory: root.appendingPathComponent("mirror"))
        let environment = ["CLAUDE_CONFIG_DIR": root.appendingPathComponent("claude/projects").path + "," + root.appendingPathComponent("second").path,
                           "CODEX_HOME": "/test/codex"]
        let prepared = try await store.environment(environment)
        try expectEqual(prepared["CODEX_HOME"], "/test/codex")
        let roots = try unwrap(prepared["CLAUDE_CONFIG_DIR"]).split(separator: ",")
        try expectEqual(roots.count, 2)
        let mirrored = URL(fileURLWithPath: String(roots[0])).appendingPathComponent("projects/project-a/session-a.jsonl")
        try expectEqual(try Data(contentsOf: source), fixture())
        try expect(try Data(contentsOf: mirrored).range(of: Data("\"model\":null".utf8)) == nil)
        try fixture(output: 999).write(to: source)
        _ = try await store.environment(environment)
        try expect(try String(contentsOf: mirrored, encoding: .utf8).contains("\"output_tokens\":999"))
        try fm.removeItem(at: source)
        _ = try await store.environment(environment)
        try expect(!fm.fileExists(atPath: mirrored.path))
    }

    func testCCUsageCountsPreviouslySkippedRecordAndDeduplicatesIt() async throws {
        guard let binary = ProcessInfo.processInfo.environment["CCUSAGE_TEST_BIN"] else {
            throw TestFailure.failed("Set CCUSAGE_TEST_BIN to run the ccusage regression test")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("claude/projects/project-a/session-a.jsonl")
        try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = fixture()
        data.append(fixture(output: 5)) // Same request/message; keep the largest usage once.
        try data.write(to: source)
        var environment = ProcessInfo.processInfo.environment
        environment["CLAUDE_CONFIG_DIR"] = root.appendingPathComponent("claude").path
        let prepared = try await ClaudeUsageCompatibility(directory: root.appendingPathComponent("mirror")).environment(environment)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["claude", "daily", "--json", "--offline"]
        process.environment = prepared
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try expectEqual(process.terminationStatus, 0)
        let report = try unwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        let totals = try unwrap(report["totals"] as? [String: Any])
        try expectEqual(totals["totalTokens"] as? Int, 100)
        try expectEqual(totals["outputTokens"] as? Int, 20)
        try expectEqual(try Data(contentsOf: source), data)
    }
}
