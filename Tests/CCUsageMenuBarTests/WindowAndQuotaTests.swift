import Foundation

private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let message): return message } }
}

private func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw TestFailure.failed(message) }
}

private actor MockAgyCounter {
    private var calls = 0
    private var shouldFail = false
    private let payload: Data

    init(payload: Data) { self.payload = payload }
    func fetch() async throws -> Data {
        calls += 1
        if shouldFail { throw URLError(.timedOut) }
        return payload
    }
    func count() -> Int { calls }
    func setFail(_ value: Bool) { shouldFail = value }
}

@main
struct WindowAndQuotaTests {
    static func main() async throws {
        let tests = Self()
        try await tests.codexOfflineQuotaIgnoresCustomProviderAndResetsWhenExpired()
        print("PASS: Codex offline quota reads latest rate_limits, ignores custom gateways, and resets expired windows")
        try await tests.antigravityOfficialQuotaParsesAndThrottles()
        print("PASS: Antigravity official agy usage JSON parses 5h/7d buckets and respects 10m throttle")
        try await tests.recentFiveHourWindowDeduplicatesClaudeAndSubtractsCodexCache()
        print("PASS: Local 5h window deduplicates Claude streams and deducts Codex cached_input_tokens offline")
    }

    private func withDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("window-quota-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        return try await body(root)
    }

    func codexOfflineQuotaIgnoresCustomProviderAndResetsWhenExpired() async throws {
        try await withDirectory { root in
            let sessions = root.appendingPathComponent("sessions/2026/12/07", isDirectory: true)
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

            let now = ISO8601DateFormatter().date(from: "2026-12-07T06:00:00Z")!
            let futureReset = Int(now.addingTimeInterval(3600).timeIntervalSince1970)
            let pastReset = Int(now.addingTimeInterval(-60).timeIntervalSince1970)

            let openaiLog = """
            {"timestamp":"2026-12-07T05:00:00.000Z","type":"session_meta","payload":{"model_provider":"openai-http"}}
            {"timestamp":"2026-12-07T05:10:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":63.0,"window_minutes":10080,"resets_at":\(futureReset)},"secondary":{"used_percent":80.0,"window_minutes":300,"resets_at":\(pastReset)}}}}
            """
            try Data(openaiLog.utf8).write(to: sessions.appendingPathComponent("rollout-a.jsonl"))

            // Later timestamp, but custom gateway provider must not overwrite personal quota.
            let customGatewayLog = """
            {"timestamp":"2026-12-07T05:50:00.000Z","type":"session_meta","payload":{"model_provider":"custom-gateway"}}
            {"timestamp":"2026-12-07T05:55:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":99.0,"window_minutes":10080,"resets_at":\(futureReset)}}}}
            """
            try Data(customGatewayLog.utf8).write(to: sessions.appendingPathComponent("rollout-b.jsonl"))

            let store = QuotaUsage(codexSessionsDirectory: root.appendingPathComponent("sessions"), agyFetcher: { Data("{}".utf8) })
            let groups = await store.load(now: now)
            guard let codex = groups.first(where: { $0.id == "codex" }) else {
                throw TestFailure.failed("Missing codex quota group")
            }
            try check(codex.buckets.count == 2, "Expected 5h and 7d buckets")
            try check(codex.buckets[0].windowLabel == "5h" && codex.buckets[0].remainingPercent == 100 && codex.buckets[0].resetAt == nil,
                      "Expired 5h window should reset to 100%")
            try check(codex.buckets[1].windowLabel == "7d" && codex.buckets[1].remainingPercent == 37 && codex.buckets[1].resetAt != nil,
                      "Active 7d window should report 37% remaining")
        }
    }

    func antigravityOfficialQuotaParsesAndThrottles() async throws {
        try await withDirectory { root in
            let now = ISO8601DateFormatter().date(from: "2026-12-07T06:00:00Z")!
            let agyJSON = Data("""
            {
              "status":"SUCCESS",
              "command":{
                "name":"usage",
                "data":{
                  "groups":[
                    {
                      "name":"Gemini Models",
                      "buckets":[
                        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8516,"reset_time":"2026-12-13T13:14:58Z"},
                        {"id":"gemini-5h","window":"5h","remaining_fraction":0.9198,"reset_time":"2026-12-07T11:31:34Z"}
                      ]
                    },
                    {
                      "name":"Claude and GPT models",
                      "buckets":[
                        {"id":"3p-weekly","window":"weekly","remaining_fraction":1.0,"reset_time":"2026-12-13T13:15:03Z"},
                        {"id":"3p-5h","window":"5h","remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"}
                      ]
                    }
                  ]
                }
              }
            }
            """.utf8)

            let counter = MockAgyCounter(payload: agyJSON)
            let store = QuotaUsage(codexSessionsDirectory: root.appendingPathComponent("empty"), agyFetcher: { try await counter.fetch() })

            let first = await store.load(now: now)
            try check(first.count == 2, "Two Antigravity quota groups expected")
            try check(first[0].title == "Antigravity · Gemini", "Gemini title")
            try check(first[0].buckets.map(\.windowLabel) == ["5h", "7d"], "5h ordered before 7d")
            try check(first[0].buckets[0].remainingPercent == 92 && first[0].buckets[1].remainingPercent == 85, "Rounded remaining percentages")
            try check(first[1].buckets[0].resetAt == nil, "Epoch 1970 sentinel treated as idle reset time")
            try check(await counter.count() == 1, "Initial agy fetch")

            _ = await store.load(now: now.addingTimeInterval(120))
            try check(await counter.count() == 1, "Regular polling within 10m must use cached agy quota")

            _ = await store.load(forceAgyRefresh: true, now: now.addingTimeInterval(120))
            try check(await counter.count() == 2, "Manual force refresh updates agy quota")

            await counter.setFail(true)
            let afterFailure = await store.load(now: now.addingTimeInterval(1_000))
            try check(afterFailure.count == 2 && afterFailure[0].buckets[0].remainingPercent == 92,
                      "Failed agy refresh retains last valid quota")
        }
    }

    func recentFiveHourWindowDeduplicatesClaudeAndSubtractsCodexCache() async throws {
        try await withDirectory { root in
            let claudeDir = root.appendingPathComponent("claude/projects/proj-1", isDirectory: true)
            let codexDir = root.appendingPathComponent("codex/sessions/2026/12/07", isDirectory: true)
            try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)

            let now = ISO8601DateFormatter().date(from: "2026-12-07T06:00:00Z")!

            // Claude: 1 record outside 5h window (00:30Z), 2 streaming duplicates inside 5h window (04:00Z), 1 synthetic ignored
            let claudeLog = """
            {"timestamp":"2026-12-07T00:30:00.000Z","requestId":"req-old","message":{"id":"msg-old","model":"claude-opus-5-5","usage":{"input_tokens":999,"output_tokens":999,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
            {"timestamp":"2026-12-07T04:00:00.000Z","requestId":"req-1","message":{"id":"msg-1","model":"claude-opus-5-5","usage":{"input_tokens":100,"output_tokens":10,"cache_creation_input_tokens":200,"cache_read_input_tokens":300}}}
            {"timestamp":"2026-12-07T04:00:02.000Z","requestId":"req-1","message":{"id":"msg-1","model":"claude-opus-5-5","usage":{"input_tokens":100,"output_tokens":50,"cache_creation_input_tokens":200,"cache_read_input_tokens":300}}}
            {"timestamp":"2026-12-07T04:01:00.000Z","requestId":"req-syn","message":{"id":"msg-syn","model":"<synthetic>","usage":{"input_tokens":500,"output_tokens":500}}}
            """
            try Data(claudeLog.utf8).write(to: claudeDir.appendingPathComponent("session.jsonl"))

            // Codex: step 1 outside 5h (00:10Z), step 2 inside 5h (05:00Z) + duplicate rate_limit ping with unchanged cumulative tokens
            let codexLog = """
            {"timestamp":"2026-12-07T00:10:00.000Z","type":"turn_context","payload":{"model":"gpt-6.2-sol"}}
            {"timestamp":"2026-12-07T00:10:05.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10000,"cached_input_tokens":8000,"cache_write_input_tokens":0,"output_tokens":500},"last_token_usage":{"input_tokens":10000,"cached_input_tokens":8000,"cache_write_input_tokens":0,"output_tokens":500}}}}
            {"timestamp":"2026-12-07T05:00:00.000Z","type":"turn_context","payload":{"model":"gpt-6.2-sol"}}
            {"timestamp":"2026-12-07T05:00:05.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30000,"cached_input_tokens":23000,"cache_write_input_tokens":0,"output_tokens":1500},"last_token_usage":{"input_tokens":20000,"cached_input_tokens":15000,"cache_write_input_tokens":0,"output_tokens":1000}}}}
            {"timestamp":"2026-12-07T05:00:06.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30000,"cached_input_tokens":23000,"cache_write_input_tokens":0,"output_tokens":1500},"last_token_usage":{"input_tokens":20000,"cached_input_tokens":15000,"cache_write_input_tokens":0,"output_tokens":1000}}}}
            """
            try Data(codexLog.utf8).write(to: codexDir.appendingPathComponent("rollout.jsonl"))

            let reader = RecentWindowUsage(claudeProjectRoots: [claudeDir], codexSessionsRoot: codexDir)
            let totals = await reader.fiveHourTokens(now: now, environment: [:])

            try check(totals["<synthetic>"] == nil, "Synthetic records ignored")
            try check(totals["claude-opus-5-5"] == AntigravityTokenTotals(
                inputTokens: 100, outputTokens: 50, cacheCreationTokens: 200, cacheReadTokens: 300
            ), "Claude 5h tokens deduplicated and time-filtered")
            try check(totals["gpt-6.2-sol"] == AntigravityTokenTotals(
                inputTokens: 5_000, outputTokens: 1_000, cacheCreationTokens: 0, cacheReadTokens: 15_000
            ), "Codex 5h tokens subtract cached_input_tokens from cumulative delta")
        }
    }
}
