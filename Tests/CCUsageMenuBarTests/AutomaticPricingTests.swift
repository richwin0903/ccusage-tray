import Foundation

private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let message): return message } }
}
private func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw TestFailure.failed(message) }
}
private func close(_ actual: Double?, _ expected: Double, _ message: String) throws {
    guard let actual, actual.isFinite, abs(actual - expected) < 1e-12 else {
        throw TestFailure.failed("\(message): expected \(expected), got \(String(describing: actual))")
    }
}
private func data(_ text: String) -> Data { Data(text.utf8) }
private func liteRecord(input: String = "0.000002", output: String = "0.000012", extra: String = "") -> String {
    "{\"litellm_provider\":\"openai\",\"input_cost_per_token\":\(input),\"output_cost_per_token\":\(output)\(extra)}"
}
private func devRecord(input: String = "2", output: String = "12", extra: String = "", extraModel: String = "") -> String {
    "{\"cost\":{\"input\":\(input),\"output\":\(output)\(extra)}\(extraModel)}"
}

private actor SyntheticFeeds {
    private var lite: Data
    private var dev: Data
    private let delay: UInt64
    private var fail = false
    private var failModelsDev = false
    private var requests = 0
    init(lite: Data = data("{}"), dev: Data = data("{}"), delay: UInt64 = 0) {
        self.lite = lite; self.dev = dev; self.delay = delay
    }
    func fetch(_ url: URL) async throws -> Data {
        requests += 1
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        if fail { throw URLError(.notConnectedToInternet) }
        if url.host == "models.dev" {
            if failModelsDev { throw URLError(.notConnectedToInternet) }
            return dev
        }
        guard url.host == "raw.githubusercontent.com" else {
            throw TestFailure.failed("Unexpected pricing source: \(url)")
        }
        return lite
    }
    func count() -> Int { requests }
    func goOffline() { fail = true }
    func replaceLiteAndDisableModelsDev(_ data: Data) { lite = data; failModelsDev = true }
}

@main
struct AutomaticPricingTests {
    private let instant = Date(timeIntervalSince1970: 1_800_000_000)
    static func main() async throws {
        let tests = Self()
        try await tests.builtInPricesNeedNoNetwork()
        print("PASS: built-in prices remain available offline without network")
        try await tests.exactMatchesDoNotGuessAliases()
        print("PASS: exact model names and supported providers only")
        try await tests.modelsDevNormalizesUnits()
        print("PASS: models.dev per-million rates normalize to per-token units")
        try await tests.googleAndGeminiCatalogsAreSupported()
        print("PASS: Google models.dev and LiteLLM gemini catalogs resolve and legacy caches upgrade cleanly")
        try await tests.malformedRatesAreRejected()
        print("PASS: negative, boolean, string, nonfinite, and malformed rates are rejected")
        try await tests.cacheCategoriesMustBeExplicit()
        print("PASS: cache categories are explicit and source records remain coherent")
        try await tests.fastPricesRequireExactConsistentPublishedRates()
        print("PASS: fast pricing requires explicit consistent rates for the exact model")
        try await tests.unknownModelsAndRefreshThrottle()
        print("PASS: unknown models stay missing and successful refreshes are throttled")
        try await tests.networkFailurePreservesCache()
        print("PASS: network failure preserves the last valid prices")
        try await tests.partialRefreshMustNotDowngradeCachedCategories()
        print("PASS: partial refresh retains complete cached prices and published fast pricing")
        try await tests.diskReloadAndFailureBackoff()
        print("PASS: persisted prices and failure backoff survive restart")
        try await tests.concurrentRequestsAreCoalesced()
        print("PASS: simultaneous refresh requests share one source fetch")
        try await tests.corruptCacheIsRecoverable()
        print("PASS: corrupt cache does not block online recovery")
        try await tests.ccusageChargesRecoveredModel()
    }

    private func withDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-pricing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        return try await body(root)
    }
    private func resolver(_ root: URL, _ feeds: SyntheticFeeds) -> AutomaticPricing {
        AutomaticPricing(cacheDirectory: root, fetcher: { url in try await feeds.fetch(url) })
    }

    func builtInPricesNeedNoNetwork() async throws {
        try await withDirectory { root in
            let feeds = SyntheticFeeds()
            await feeds.goOffline()
            let builtIn = ModelPrice(input: 0.000005, output: 0.000025, cacheWrite: 0.00000625, cacheRead: 0.0000005)
            let result = await resolver(root, feeds).resolve(models: ["known"], builtIn: ["known": builtIn], now: instant)
            try close(result.prices["known"]?.input, builtIn.input, "Built-in price")
            try check(await feeds.count() == 0, "Known models must not need a remote refresh")
        }
    }

    func exactMatchesDoNotGuessAliases() async throws {
        try await withDirectory { root in
            let lite = data("{\"gpt-fixture\":\(liteRecord()),\"google-model\":{\"litellm_provider\":\"vertex_ai\",\"input_cost_per_token\":0.1,\"output_cost_per_token\":0.2},\"no-provider\":{\"input_cost_per_token\":0.1,\"output_cost_per_token\":0.2}}")
            let result = await resolver(root, SyntheticFeeds(lite: lite)).resolve(
                models: ["gpt-fixture", "gpt-fixture-2026-10-09", "openai/gpt-fixture", "google-model", "no-provider"], builtIn: [:], now: instant)
            try check(result.prices.count == 1, "Aliases, prefixes, and unsupported providers must remain missing")
            try close(result.prices["gpt-fixture"]?.input, 0.000002, "LiteLLM per-token input")
            try close(result.prices["gpt-fixture"]?.output, 0.000012, "LiteLLM per-token output")
            try check(result.status?.contains("未找到") == true, "Unknown model warning must explain unresolved prices")
        }
    }

    func modelsDevNormalizesUnits() async throws {
        try await withDirectory { root in
            let dev = data("{\"openai\":{\"models\":{\"dev-model\":\(devRecord(extra: ",\"cache_read\":0.2"))}},\"anthropic\":{\"models\":{\"claude-fixture\":\(devRecord(input: "3", output: "15", extra: ",\"cache_write\":3.75,\"cache_read\":0.3"))}}}")
            let result = await resolver(root, SyntheticFeeds(dev: dev)).resolve(models: ["dev-model", "claude-fixture"], builtIn: [:], now: instant)
            try close(result.prices["dev-model"]?.input, 0.000002, "models.dev input")
            try close(result.prices["dev-model"]?.output, 0.000012, "models.dev output")
            try close(result.prices["dev-model"]?.cacheRead, 0.0000002, "models.dev cache read")
            try close(result.prices["claude-fixture"]?.cacheWrite, 0.00000375, "models.dev cache write")
            try close(result.prices["claude-fixture"]?.cacheRead, 0.0000003, "models.dev Claude cache read")
        }
    }

    func googleAndGeminiCatalogsAreSupported() async throws {
        try await withDirectory { root in
            let lite = data("""
            {
              "gemini/gemini-lite-fixture":{"litellm_provider":"gemini","input_cost_per_token":0.000003,"output_cost_per_token":0.000015,"cache_read_input_token_cost":0.00000015},
              "gemini/nested/bad":{"litellm_provider":"gemini","input_cost_per_token":0.000001,"output_cost_per_token":0.000002},
              "vertex_ai/gemini-4-carbon":{"litellm_provider":"vertex_ai","input_cost_per_token":0.000004,"output_cost_per_token":0.00002}
            }
            """)
            let dev = data("""
            {
              "google":{"models":{"gemini-dev-fixture":\(devRecord(input: "4", output: "20", extra: ",\"cache_read\":0.2"))}}
            }
            """)
            let store = resolver(root, SyntheticFeeds(lite: lite, dev: dev))
            let result = await store.resolve(models: ["gemini-lite-fixture", "gemini-dev-fixture", "nested/bad", "gemini/nested/bad"], builtIn: [:], now: instant)
            try check(result.prices.count == 2, "Only canonical Google/Gemini first-party entries should resolve")
            try close(result.prices["gemini-lite-fixture"]?.input, 0.000003, "LiteLLM gemini input")
            try close(result.prices["gemini-lite-fixture"]?.cacheRead, 0.00000015, "LiteLLM gemini cache read")
            try close(result.prices["gemini-dev-fixture"]?.input, 0.000004, "models.dev google input")
            try close(result.prices["gemini-dev-fixture"]?.output, 0.000020, "models.dev google output")
            try close(result.prices["gemini-dev-fixture"]?.cacheRead, 0.0000002, "models.dev google cache read")
        }
        try await withDirectory { root in
            let legacyCache = """
            {"entries":{"gpt-legacy":{"fetchedAt":"2027-01-14T08:00:00Z","price":{"input":0.000002,"output":0.00001},"provider":"openai","source":"https://models.dev/api.json"}},"lastAttempt":"2027-01-14T08:00:00Z","lastAttemptSucceeded":true,"lastAttemptWasPartial":false,"version":1}
            """
            try data(legacyCache).write(to: root.appendingPathComponent("pricing-cache-v1.json"))
            let dev = data("{\"google\":{\"models\":{\"gemini-upgraded\":\(devRecord(input: "1.5", output: "7.5", extra: ",\"cache_read\":0.075"))}}}")
            let feeds = SyntheticFeeds(dev: dev)
            let store = resolver(root, feeds)
            let first = await store.resolve(models: ["gpt-legacy", "gemini-upgraded"], builtIn: [:], now: instant)
            try close(first.prices["gpt-legacy"]?.input, 0.000002, "Legacy cached entry preserved")
            try close(first.prices["gemini-upgraded"]?.input, 0.0000015, "Legacy cache allows one immediate upgrade fetch for Google models")
            try check(await feeds.count() == 2, "Upgrade fetch pulls catalogs once")
            _ = await store.resolve(models: ["still-missing"], builtIn: [:], now: instant.addingTimeInterval(600))
            try check(await feeds.count() == 2, "Normal cooldown resumes after upgrade fetch")
        }
    }

    func malformedRatesAreRejected() async throws {
        let invalid = ["-1", "true", "\"2\"", "1e309", "null"]
        for source in ["lite", "dev"] {
            for value in invalid {
                try await withDirectory { root in
                    let names = ["bad-input", "bad-output", "bad-cache"]
                    let lite = data("{\"bad-input\":\(liteRecord(input: value)),\"bad-output\":\(liteRecord(output: value)),\"bad-cache\":\(liteRecord(extra: ",\"cache_read_input_token_cost\":\(value)"))}")
                    let dev = data("{\"openai\":{\"models\":{\"bad-input\":\(devRecord(input: value)),\"bad-output\":\(devRecord(output: value)),\"bad-cache\":\(devRecord(extra: ",\"cache_write\":\(value)"))}}}")
                    let feeds = SyntheticFeeds(lite: source == "lite" ? lite : data("{}"), dev: source == "dev" ? dev : data("{}"))
                    let result = await resolver(root, feeds).resolve(models: names, builtIn: [:], now: instant)
                    try check(result.prices.isEmpty, "\(source) accepted malformed rate \(value)")
                }
            }
        }
        try await withDirectory { root in
            let feeds = SyntheticFeeds(lite: data("{\"free-fixture\":\(liteRecord(input: "0", output: "0"))}"))
            let result = await resolver(root, feeds).resolve(models: ["free-fixture"], builtIn: [:], now: instant)
            try close(result.prices["free-fixture"]?.input, 0, "An explicit zero is a valid rate")
        }
    }

    func cacheCategoriesMustBeExplicit() async throws {
        let partial = ModelPrice(input: 0.000002, output: 0.000012)
        try check(partial.supports(cacheWrite: false, cacheRead: false), "Input/output-only usage should be priced")
        try check(!partial.supports(cacheWrite: true, cacheRead: false), "Cache writes need an explicit rate")
        try check(!partial.supports(cacheWrite: false, cacheRead: true), "Cache reads need an explicit rate")
        try check(partial.overrides["cacheCreationInputTokenCost"] == nil && partial.overrides["cacheReadInputTokenCost"] == nil,
                  "Unknown cache prices must be omitted rather than zeroed")
        let explicitZero = ModelPrice(input: 0.000002, output: 0.000012, cacheWrite: 0, cacheRead: 0)
        try check(explicitZero.supports(cacheWrite: true, cacheRead: true), "Explicit free cache rates are complete")
        try await withDirectory { root in
            let lite = data("{\"complete-fixture\":\(liteRecord())}")
            let dev = data("{\"openai\":{\"models\":{\"complete-fixture\":\(devRecord(input: "4", output: "20", extra: ",\"cache_write\":5,\"cache_read\":0.4"))}}}")
            let result = await resolver(root, SyntheticFeeds(lite: lite, dev: dev)).resolve(models: ["complete-fixture"], builtIn: [:], now: instant)
            let price = result.prices["complete-fixture"]
            try check(price?.supports(cacheWrite: true, cacheRead: true) == true, "More complete source should be chosen")
            try close(price?.input, 0.000004, "Complete source input remains coherent with its cache rates")
            try close(price?.output, 0.000020, "Complete source output remains coherent with its cache rates")
        }
    }

    func unknownModelsAndRefreshThrottle() async throws {
        try await withDirectory { root in
            let feeds = SyntheticFeeds()
            let store = resolver(root, feeds)
            let first = await store.resolve(models: ["unlisted"], builtIn: [:], now: instant)
            try check(first.prices.isEmpty, "Unlisted model must remain missing")
            try check(first.status?.contains("未找到") == true, "Missing rates need a visible status")
            try check(await feeds.count() == 2, "First lookup fetches the two catalogs")
            _ = await store.resolve(models: ["another-unlisted"], builtIn: [:], now: instant.addingTimeInterval(5 * 60 * 60))
            try check(await feeds.count() == 2, "Changing the unknown model must not bypass the catalog cooldown")
            _ = await store.resolve(models: ["unlisted"], builtIn: [:], now: instant.addingTimeInterval(6 * 60 * 60 + 1))
            try check(await feeds.count() == 4, "Expired catalog should refresh")
        }
    }

    func fastPricesRequireExactConsistentPublishedRates() async throws {
        try await withDirectory { root in
            let completeFast = ",\"experimental\":{\"modes\":{\"fast\":{\"cost\":{\"input\":4,\"output\":24,\"cache_read\":0.4}}}}"
            let inconsistentFast = ",\"experimental\":{\"modes\":{\"fast\":{\"cost\":{\"input\":4,\"output\":30,\"cache_read\":0.4}}}}"
            let incompleteFast = ",\"experimental\":{\"modes\":{\"fast\":{\"cost\":{\"input\":4,\"output\":24}}}}"
            let models = [
                "fast-exact": devRecord(extra: ",\"cache_read\":0.2", extraModel: completeFast),
                "fast-inconsistent": devRecord(extra: ",\"cache_read\":0.2", extraModel: inconsistentFast),
                "fast-incomplete": devRecord(extra: ",\"cache_read\":0.2", extraModel: incompleteFast),
                "fast-exact-variant": devRecord(),
            ]
            let devText = "{\"openai\":{\"models\":{" + models.keys.sorted().map { "\"\($0)\":\(models[$0]!)" }.joined(separator: ",") + "}}}"
            let feeds = SyntheticFeeds(dev: data(devText))
            let result = await resolver(root, feeds).resolve(models: Array(models.keys), builtIn: [:], now: instant)
            try close(result.prices["fast-exact"]?.overrides["fastMultiplier"], 2, "Published consistent fast rates")
            for name in ["fast-inconsistent", "fast-incomplete", "fast-exact-variant"] {
                try check(result.prices[name] != nil, "Standard price should remain available for \(name)")
                try check(result.prices[name]?.overrides["fastMultiplier"] == nil, "\(name) must not get an inferred fast multiplier")
            }
        }
        try await withDirectory { root in
            let lite = data("{\"explicit-fast\":\(liteRecord(extra: ",\"provider_specific_entry\":{\"fast\":2}")),\"bad-fast\":\(liteRecord(extra: ",\"provider_specific_entry\":{\"fast\":true}"))}")
            let result = await resolver(root, SyntheticFeeds(lite: lite)).resolve(models: ["explicit-fast", "bad-fast"], builtIn: [:], now: instant)
            try close(result.prices["explicit-fast"]?.overrides["fastMultiplier"], 2, "Explicit LiteLLM fast multiplier")
            try check(result.prices["bad-fast"]?.overrides["fastMultiplier"] == nil, "Boolean fast multipliers must be rejected")
        }
    }

    func networkFailurePreservesCache() async throws {
        try await withDirectory { root in
            let feeds = SyntheticFeeds(lite: data("{\"cached-fixture\":\(liteRecord())}"))
            let store = resolver(root, feeds)
            _ = await store.resolve(models: ["cached-fixture"], builtIn: [:], now: instant)
            await feeds.goOffline()
            let failed = await store.resolve(models: ["cached-fixture"], builtIn: [:], now: instant.addingTimeInterval(6 * 60 * 60 + 1))
            try close(failed.prices["cached-fixture"]?.input, 0.000002, "Stale valid cached price must survive network failure")
            try check(failed.status?.contains("联网更新失败") == true, "Network refresh failure must be visible")
            let count = await feeds.count()
            _ = await store.resolve(models: ["cached-fixture"], builtIn: [:], now: instant.addingTimeInterval(6 * 60 * 60 + 500))
            try check(await feeds.count() == count, "Failed refresh should enter backoff")
        }
    }

    func diskReloadAndFailureBackoff() async throws {
        try await withDirectory { root in
            let online = SyntheticFeeds(lite: data("{\"disk-fixture\":\(liteRecord())}"))
            _ = await resolver(root, online).resolve(models: ["disk-fixture"], builtIn: [:], now: instant)
            let offline = SyntheticFeeds()
            await offline.goOffline()
            let restarted = resolver(root, offline)
            let loaded = await restarted.resolve(models: ["disk-fixture"], builtIn: [:], now: instant.addingTimeInterval(100))
            try close(loaded.prices["disk-fixture"]?.output, 0.000012, "Disk cache reload")
            try check(await offline.count() == 0, "Fresh disk cache must avoid network after restart")
            let expired = await restarted.resolve(models: ["disk-fixture"], builtIn: [:], now: instant.addingTimeInterval(6 * 60 * 60 + 1))
            try close(expired.prices["disk-fixture"]?.input, 0.000002, "Expired disk cache survives failed fetch")
        }
        try await withDirectory { root in
            let offline = SyntheticFeeds()
            await offline.goOffline()
            _ = await resolver(root, offline).resolve(models: ["unknown"], builtIn: [:], now: instant)
            try check(await offline.count() == 2, "Initial failure should try both sources")
            let restarted = resolver(root, offline)
            _ = await restarted.resolve(models: ["other-unknown"], builtIn: [:], now: instant.addingTimeInterval(899))
            try check(await offline.count() == 2, "Failure backoff must survive restart and new model names")
            _ = await restarted.resolve(models: ["unknown"], builtIn: [:], now: instant.addingTimeInterval(901))
            try check(await offline.count() == 4, "Retry should resume after 15 minutes")
        }
    }

    func partialRefreshMustNotDowngradeCachedCategories() async throws {
        try await withDirectory { root in
            let fast = ",\"experimental\":{\"modes\":{\"fast\":{\"cost\":{\"input\":8,\"output\":40,\"cache_write\":10,\"cache_read\":0.8}}}}"
            let dev = data("{\"openai\":{\"models\":{\"complete-cached\":\(devRecord(input: "4", output: "20", extra: ",\"cache_write\":5,\"cache_read\":0.4", extraModel: fast))}}}")
            let feeds = SyntheticFeeds(dev: dev)
            let store = resolver(root, feeds)
            let first = await store.resolve(models: ["complete-cached"], builtIn: [:], now: instant)
            try close(first.prices["complete-cached"]?.overrides["fastMultiplier"], 2, "Initial published fast price")
            await feeds.replaceLiteAndDisableModelsDev(data("{\"complete-cached\":\(liteRecord())}"))
            let refreshed = await store.resolve(models: ["complete-cached"], builtIn: [:], now: instant.addingTimeInterval(6 * 60 * 60 + 1))
            let price = refreshed.prices["complete-cached"]
            try check(price?.supports(cacheWrite: true, cacheRead: true) == true,
                      "A partial refresh must not replace a complete cached price with input/output-only data")
            try close(price?.input, 0.000004, "Retained input rate must belong to the same complete cached record")
            try close(price?.output, 0.000020, "Retained output rate must belong to the same complete cached record")
            try close(price?.cacheRead, 0.0000004, "Retained cache read price")
            try close(price?.overrides["fastMultiplier"], 2, "A partial refresh must not erase published fast pricing")
        }
    }

    func concurrentRequestsAreCoalesced() async throws {
        try await withDirectory { root in
            let feeds = SyntheticFeeds(lite: data("{\"shared-fixture\":\(liteRecord())}"), delay: 100_000_000)
            let store = resolver(root, feeds)
            async let first = store.resolve(models: ["shared-fixture"], builtIn: [:], now: instant)
            async let second = store.resolve(models: ["shared-fixture", "unknown"], builtIn: [:], now: instant)
            async let third = store.resolve(models: ["shared-fixture"], builtIn: [:], now: instant)
            let results = await [first, second, third]
            for result in results { try close(result.prices["shared-fixture"]?.input, 0.000002, "Shared request result") }
            try check(await feeds.count() == 2, "Three overlapping requests should fetch each catalog only once")
        }
    }

    func corruptCacheIsRecoverable() async throws {
        try await withDirectory { root in
            try data("{invalid").write(to: root.appendingPathComponent("pricing-cache-v1.json"))
            let feeds = SyntheticFeeds(lite: data("{\"recovered\":\(liteRecord())}"))
            let result = await resolver(root, feeds).resolve(models: ["recovered"], builtIn: [:], now: instant)
            try close(result.prices["recovered"]?.input, 0.000002, "Corrupt cache recovery")
            let persisted = try Data(contentsOf: root.appendingPathComponent("pricing-cache-v1.json"))
            _ = try JSONSerialization.jsonObject(with: persisted)
        }
    }

    func ccusageChargesRecoveredModel() async throws {
        guard let binary = ProcessInfo.processInfo.environment["CCUSAGE_TEST_BIN"], !binary.isEmpty else {
            print("SKIP: ccusage integration (set CCUSAGE_TEST_BIN or install ccusage)")
            return
        }
        try await withDirectory { root in
            let model = "gpt-synthetic-pricing-regression-2099"
            let codex = root.appendingPathComponent("codex")
            let session = codex.appendingPathComponent("sessions/2026/10/09/fixture.jsonl")
            try FileManager.default.createDirectory(at: session.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fixture = """
            {"timestamp":"2026-10-09T01:00:00.000Z","type":"session_meta","payload":{"id":"pricing-fixture","timestamp":"2026-10-09T01:00:00.000Z","cwd":"/synthetic","originator":"codex_cli_rs","cli_version":"1.0.0","source":"cli","model_provider":"openai"}}
            {"timestamp":"2026-10-09T01:00:01.000Z","type":"turn_context","payload":{"model":"\(model)","cwd":"/synthetic"}}
            {"timestamp":"2026-10-09T01:00:02.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000000,"cached_input_tokens":200000,"output_tokens":100000,"reasoning_output_tokens":0,"total_tokens":1100000},"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":200000,"output_tokens":100000,"reasoning_output_tokens":0,"total_tokens":1100000}},"rate_limits":null}}

            """
            try data(fixture).write(to: session)
            let emptyConfig = root.appendingPathComponent("empty.json")
            try data("{\"defaults\":{\"pricingOverrides\":{}}}").write(to: emptyConfig)
            let before = try ccusageCost(binary: binary, home: codex, config: emptyConfig)
            try close(before, 0, "Unknown model before recovery")
            let feeds = SyntheticFeeds(lite: data("{\"\(model)\":\(liteRecord(extra: ",\"cache_read_input_token_cost\":0.0000002,\"provider_specific_entry\":{\"fast\":2}"))}"))
            let resolved = await resolver(root.appendingPathComponent("pricing"), feeds).resolve(models: [model], builtIn: [:], now: instant)
            guard let price = resolved.prices[model] else { throw TestFailure.failed("Integration fixture was not resolved") }
            let config = root.appendingPathComponent("recovered.json")
            let overrides = ["defaults": ["pricingOverrides": [model: price.overrides]]]
            try JSONSerialization.data(withJSONObject: overrides).write(to: config)
            let after = try ccusageCost(binary: binary, home: codex, config: config)
            try close(after, 2.84, "Resolved rates must change actual ccusage cost")
            let afterFast = try ccusageCost(binary: binary, home: codex, config: config, speed: "fast")
            try close(afterFast, 5.68, "Published fast multiplier must change actual ccusage cost")
            try check(try Data(contentsOf: session) == data(fixture), "Pricing must not rewrite usage logs")
            print("PASS: ccusage integration recovers synthetic cost from $0 to $2.84 standard / $5.68 fast")
        }
    }

    private func ccusageCost(binary: String, home: URL, config: URL, speed: String = "standard") throws -> Double {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["codex", "daily", "--json", "--offline", "--speed", speed, "--config", config.path]
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = home.path
        environment["CLAUDE_CONFIG_DIR"] = home.appendingPathComponent("no-claude").path
        process.environment = environment
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout; process.standardError = stderr
        try process.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errors = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try check(process.terminationStatus == 0, "ccusage failed: \(String(decoding: errors, as: UTF8.self))")
        guard let report = try JSONSerialization.jsonObject(with: output) as? [String: Any],
              let totals = report["totals"] as? [String: Any],
              let cost = totals["costUSD"] as? Double else {
            throw TestFailure.failed("ccusage returned unexpected report: \(String(decoding: output, as: UTF8.self))")
        }
        return cost
    }
}
