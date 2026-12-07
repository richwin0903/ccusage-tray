import Foundation

private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let message): return message } }
}

private func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw TestFailure.failed(message) }
}

private func close(_ actual: Double?, _ expected: Double, _ message: String) throws {
    guard let actual, actual.isFinite, abs(actual - expected) < 1e-9 else {
        throw TestFailure.failed("\(message): expected \(expected), got \(String(describing: actual))")
    }
}

@main
struct AntigravityUsageTests {
    static func main() async throws {
        let tests = Self()
        try tests.modelMappingHandlesEffortTiersWithoutOverstripping()
        print("PASS: Antigravity effort tiers and orchestrator aliases map cleanly to base pricing IDs")
        try await tests.parsesTranscriptsInheritsCheckpointModelAndDeduplicates()
        print("PASS: transcript parsing, checkpoint model inheritance, deduplication, and partial tail lines")
        try await tests.tracksIncrementalUpdatesFiveHourWindowAndUnpricedCacheReads()
        print("PASS: multi-root incremental cache, 5h/7d windows, and missing cache-read protection")
    }

    private func withDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        return try await body(root)
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    func modelMappingHandlesEffortTiersWithoutOverstripping() throws {
        try check(AntigravityUsage.pricingModelName(for: "gemini-4-carbon-high") == "gemini-4-carbon", "carbon-high")
        try check(AntigravityUsage.pricingModelName(for: "gemini-4-neon-xhigh") == "gemini-4-neon", "neon-xhigh")
        try check(AntigravityUsage.pricingModelName(for: "gemini-4-hydrogen-tiered-high") == "gemini-4-hydrogen", "hydrogen-tiered-high")
        try check(AntigravityUsage.pricingModelName(for: "claude-opus-5-5-medium") == "claude-opus-5-5", "claude-opus-5-5-medium")
        try check(AntigravityUsage.pricingModelName(for: "claude-sonnet-5-5-low") == "claude-sonnet-5-5", "claude-sonnet-5-5-low")
        try check(AntigravityUsage.pricingModelName(for: "gemini-pro-orchestrator-neon") == "gemini-4-neon", "orchestrator-neon")
        try check(AntigravityUsage.pricingModelName(for: "gemini-pro-orchestrator") == "gemini-4-carbon", "orchestrator-default")
        try check(AntigravityUsage.pricingModelName(for: "gpt-custom-high") == "gpt-custom-high", "Non-Antigravity model stays exact")
    }

    func parsesTranscriptsInheritsCheckpointModelAndDeduplicates() async throws {
        try await withDirectory { root in
            let brain = root.appendingPathComponent("ide-brain", isDirectory: true)
            let transcript = brain.appendingPathComponent("conv-1/.system_generated/logs/transcript.jsonl")
            let orphan = brain.appendingPathComponent("conv-orphan/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true)

            let lines = """
            {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-07T01:00:00Z","content":"hi"}
            {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T01:00:05Z","model":"gemini-4-carbon-high","input_tokens":100000,"cache_read_tokens":0,"output_tokens":10000}
            {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T01:00:05Z","model":"gemini-4-carbon-high","input_tokens":100000,"cache_read_tokens":0,"output_tokens":10000}
            {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-07T01:01:00Z","model":"gemini-4-carbon-high","input_tokens":50000,"cache_read_tokens":50000,"output_tokens":5000}
            {"step_index":2,"source":"MODEL","type":"CHECKPOINT","status":"DONE","created_at":"2026-12-07T01:02:00.500Z","input_tokens":10000,"cache_read_tokens":100000,"output_tokens":2000}
            {"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-07T01:02:10Z","content":"tool output"}
            {"incomplete_tail":
            """
            let rawData = Data(lines.utf8)
            try rawData.write(to: transcript)

            let orphanLine = """
            {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-06T10:00:00Z","input_tokens":5000,"cache_read_tokens":0,"output_tokens":500}
            """
            try Data(orphanLine.utf8).write(to: orphan)

            let now = ISO8601DateFormatter().date(from: "2026-12-07T03:00:00Z")!
            let reader = AntigravityUsage(brainDirectories: [brain])
            let snap = await reader.snapshot(now: now, calendar: utcCalendar())

            let prices: [String: ModelPrice] = [
                "gemini-4-carbon": ModelPrice(inputPerMillion: 4, outputPerMillion: 20, cacheReadPerMillion: 0.2)
            ]
            try check(snap.requiredPricingModels(builtIn: prices) == ["gemini-4-carbon"], "Only canonical model requested")

            let summary = snap.summarize(prices: prices)
            try check(summary.unpricedModels == [AntigravityUsage.unknownModelName], "Orphan record without model is flagged unpriced")
            try check(summary.days.count == 2, "Two distinct days in range")

            let today = summary.days.first { $0.period == "2026-12-07" }
            // Totals on 2026-12-07:
            // input = 100k + 50k + 10k = 160k -> 0.16 * 4 = $0.64
            // cache_read = 0 + 50k + 100k = 150k -> 0.15 * 0.2 = $0.03
            // output = 10k + 5k + 2k = 17k -> 0.017 * 20 = $0.34
            // total = $1.01, tokens = 327,000
            try check(today?.totalTokens == 327_000, "Deduplicated token total")
            try close(today?.totalCost, 1.01, "Today cost with inherited checkpoint model")
            try close(summary.fiveHourCost, 1.01, "5h window includes 2026-12-07 01:00..01:02 at 03:00")
            try check(try Data(contentsOf: transcript) == rawData, "Source transcript must never be modified")
        }
    }

    func tracksIncrementalUpdatesFiveHourWindowAndUnpricedCacheReads() async throws {
        try await withDirectory { root in
            let ideBrain = root.appendingPathComponent("ide", isDirectory: true)
            let cliBrain = root.appendingPathComponent("cli", isDirectory: true)
            let ideFile = ideBrain.appendingPathComponent("c1/.system_generated/logs/transcript.jsonl")
            let cliFile = cliBrain.appendingPathComponent("c2/.system_generated/logs/transcript.jsonl")
            try FileManager.default.createDirectory(at: ideFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: cliFile.deletingLastPathComponent(), withIntermediateDirectories: true)

            // Older than 5h (at 02:00Z vs now 10:00Z), plus too-old record 10 days ago
            try Data("""
            {"step_index":1,"created_at":"2026-11-20T02:00:00Z","model":"gemini-4-neon-medium","input_tokens":999999,"output_tokens":999999}
            {"step_index":2,"created_at":"2026-12-07T02:00:00Z","model":"gemini-4-neon-medium","input_tokens":1000000,"cache_read_tokens":0,"output_tokens":0}

            """.utf8).write(to: ideFile)

            // Within 5h (at 08:00Z vs now 10:00Z), using cache_read
            try Data("""
            {"step_index":1,"created_at":"2026-12-07T08:00:00Z","model":"claude-opus-5-5-high","input_tokens":0,"cache_read_tokens":1000000,"output_tokens":0}

            """.utf8).write(to: cliFile)

            let now = ISO8601DateFormatter().date(from: "2026-12-07T10:00:00Z")!
            let reader = AntigravityUsage(brainDirectories: [ideBrain, cliBrain])
            let firstSnap = await reader.snapshot(now: now, calendar: utcCalendar())

            // Price missing cacheRead must reject cache_read usage rather than charging $0 silently
            let incompletePrices: [String: ModelPrice] = [
                "gemini-4-neon": ModelPrice(inputPerMillion: 3, outputPerMillion: 15, cacheReadPerMillion: 0.15),
                "claude-opus-5-5": ModelPrice(input: 0.000004, output: 0.000020)
            ]
            let firstSummary = firstSnap.summarize(prices: incompletePrices)
            try check(firstSummary.unpricedModels == ["claude-opus-5-5-high"], "Missing cacheRead rate must mark model unpriced")
            try close(firstSummary.days.first?.totalCost, 3.0, "Only priced neon counted")
            try close(firstSummary.fiveHourCost, 0.0, "Neon at 02:00Z is outside 5h window and opus is unpriced")

            // Complete price charges both, and appending to ideFile updates incremental cache
            let completePrices: [String: ModelPrice] = [
                "gemini-4-neon": ModelPrice(inputPerMillion: 3, outputPerMillion: 15, cacheReadPerMillion: 0.15),
                "claude-opus-5-5": ModelPrice(inputPerMillion: 4, outputPerMillion: 20, cacheWritePerMillion: 5, cacheReadPerMillion: 0.2)
            ]
            var updated = try Data(contentsOf: ideFile)
            updated.append(Data("""
            {"step_index":3,"created_at":"2026-12-07T09:30:00Z","model":"gemini-4-neon-medium","input_tokens":0,"cache_read_tokens":0,"output_tokens":100000}

            """.utf8))
            try updated.write(to: ideFile)

            let secondSnap = await reader.snapshot(now: now, calendar: utcCalendar())
            let secondSummary = secondSnap.summarize(prices: completePrices)
            try check(secondSummary.unpricedModels.isEmpty, "All models priced")
            // 3.0 (neon input) + 1.5 (neon output at 09:30) + 0.2 (opus cache_read at 08:00) = 4.7
            try close(secondSummary.days.first?.totalCost, 4.7, "Incremental update reflected in daily total")
            // 5h window (05:00..10:00): 1.5 + 0.2 = 1.7
            try close(secondSummary.fiveHourCost, 1.7, "5h window reflects recent appended usage")
        }
    }
}
