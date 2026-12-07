import Foundation
import CoreFoundation

/// 单价，美元 / token。没有提供的缓存单价保持为空，不能当作免费。
struct ModelPrice: Codable, Sendable {
    let input: Double
    let output: Double
    let cacheWrite: Double?
    let cacheRead: Double?
    let fastMultiplier: Double?

    init(inputPerMillion: Double, outputPerMillion: Double, cacheWritePerMillion: Double? = nil, cacheReadPerMillion: Double? = nil, fastMultiplier: Double? = nil) {
        input = inputPerMillion / 1_000_000
        output = outputPerMillion / 1_000_000
        cacheWrite = cacheWritePerMillion.map { $0 / 1_000_000 }
        cacheRead = cacheReadPerMillion.map { $0 / 1_000_000 }
        self.fastMultiplier = fastMultiplier
    }

    init(input: Double, output: Double, cacheWrite: Double? = nil, cacheRead: Double? = nil, fastMultiplier: Double? = nil) {
        self.input = input
        self.output = output
        self.cacheWrite = cacheWrite
        self.cacheRead = cacheRead
        self.fastMultiplier = fastMultiplier
    }

    var overrides: [String: Double] {
        var result = ["inputCostPerToken": input, "outputCostPerToken": output]
        if let cacheWrite { result["cacheCreationInputTokenCost"] = cacheWrite }
        if let cacheRead { result["cacheReadInputTokenCost"] = cacheRead }
        if let fastMultiplier { result["fastMultiplier"] = fastMultiplier }
        return result
    }

    func supports(cacheWrite: Bool, cacheRead: Bool) -> Bool {
        isValid && (!cacheWrite || self.cacheWrite != nil) && (!cacheRead || self.cacheRead != nil)
    }

    var isValid: Bool {
        [input, output].allSatisfy { $0.isFinite && $0 >= 0 }
            && [cacheWrite, cacheRead].compactMap { $0 }.allSatisfy { $0.isFinite && $0 >= 0 }
            && (fastMultiplier.map { $0.isFinite && $0 > 0 } ?? true)
    }
}

/// 仅下载固定的公共价目表，不发送模型名称、用量记录或凭据。
/// 第三方目录提供的价格保留来源；它们不是经过官方认证的价目表。
actor AutomaticPricing {
    typealias Fetcher = @Sendable (URL) async throws -> Data

    struct Resolution: Sendable {
        let prices: [String: ModelPrice]
        let status: String?
    }

    static let shared = AutomaticPricing()

    private static let liteLLMURL = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    private static let modelsDevURL = URL(string: "https://models.dev/api.json")!
    private static let successInterval: TimeInterval = 6 * 60 * 60
    private static let failureInterval: TimeInterval = 15 * 60
    private static let maximumFeedBytes = 20 * 1_024 * 1_024

    private static let liteLLMProviders: Set<String> = ["openai", "anthropic", "gemini"]
    private static let modelsDevProviders = ["openai", "anthropic", "google"]
    private static let validCachedProviders: Set<String> = ["openai", "anthropic", "google", "gemini"]

    private struct Entry: Codable, Sendable {
        let price: ModelPrice
        let provider: String
        let source: String
        let fetchedAt: Date
    }

    private struct Cache: Codable, Sendable {
        var version = 1
        var entries: [String: Entry] = [:]
        var lastAttempt: Date?
        var lastAttemptSucceeded = false
        var lastAttemptWasPartial = false
        var includesGoogleCatalog: Bool?
    }

    private struct Snapshot: Sendable {
        let entries: [String: Entry]
        let successes: Int
    }

    private struct Refresh: Sendable {
        let id: UUID
        let startedAt: Date
        let task: Task<Snapshot, Never>
    }

    private let cacheURL: URL
    private let fetcher: Fetcher
    private var cache: Cache
    private var readIssue: String?
    private var writeIssue: String?
    private var refresh: Refresh?

    /// cacheDirectory 本身是缓存文件所在目录，便于测试与迁移。
    init(cacheDirectory: URL? = nil, fetcher: @escaping Fetcher = { url in try await AutomaticPricing.download(url) }) {
        let directory = cacheDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CCUsageMenuBar", isDirectory: true)
        cacheURL = directory.appendingPathComponent("pricing-cache-v1.json")
        self.fetcher = fetcher
        let loaded = Self.readCache(at: cacheURL)
        cache = loaded.cache
        readIssue = loaded.issue
    }

    func resolve(models: [String], builtIn: [String: ModelPrice], now: Date = Date()) async -> Resolution {
        let requested = Set(models.filter { !$0.isEmpty })
        let originalReadIssue = readIssue
        let needsRefresh = requested.contains { model in
            if let price = builtIn[model], price.isValid { return false }
            guard let entry = cache.entries[model] else { return true }
            let age = now.timeIntervalSince(entry.fetchedAt)
            return age < 0 || age >= Self.successInterval
        }

        if needsRefresh {
            if let current = refresh {
                await finish(current)
            } else if canRefresh(at: now) {
                // Persist the attempt before waiting: restarting while offline must not
                // bypass the retry interval or discard previously valid prices.
                cache.lastAttempt = now
                cache.lastAttemptSucceeded = false
                cache.lastAttemptWasPartial = false
                persist()
                let fetcher = self.fetcher
                let current = Refresh(id: UUID(), startedAt: now, task: Task {
                    await Self.fetchSnapshot(fetcher: fetcher, now: now)
                })
                refresh = current
                await finish(current)
            }
        }

        var prices: [String: ModelPrice] = [:]
        var usedDownloadedPrices = false
        var usedOldPrices = false
        for model in requested {
            if let price = builtIn[model], price.isValid {
                prices[model] = price
            } else if let entry = cache.entries[model] {
                prices[model] = entry.price
                usedDownloadedPrices = true
                let age = now.timeIntervalSince(entry.fetchedAt)
                usedOldPrices = usedOldPrices || age < 0 || age >= Self.successInterval
            }
        }

        let missing = requested.subtracting(prices.keys).sorted()
        var notes: [String] = []
        if !missing.isEmpty {
            notes.append("未找到 \(missing.joined(separator: "、")) 的价格，费用尚未完整")
        }
        if usedDownloadedPrices {
            notes.append(usedOldPrices ? "部分费用使用上次保存的第三方目录价格" : "部分费用使用第三方目录价格")
        }
        if needsRefresh, cache.lastAttempt != nil, !cache.lastAttemptSucceeded {
            notes.append("价格联网更新失败，15 分钟后重试")
        } else if needsRefresh, cache.lastAttemptWasPartial {
            notes.append("部分价格源更新失败，已保留可用价格")
        }
        for issue in [originalReadIssue, readIssue, writeIssue].compactMap({ $0 }) where !notes.contains(issue) {
            notes.append(issue)
        }
        return Resolution(prices: prices, status: notes.isEmpty ? nil : notes.joined(separator: "；"))
    }

    private func canRefresh(at now: Date) -> Bool {
        guard let lastAttempt = cache.lastAttempt else { return true }
        if cache.lastAttemptSucceeded && cache.includesGoogleCatalog != true {
            return true
        }
        let elapsed = now.timeIntervalSince(lastAttempt)
        let interval = cache.lastAttemptSucceeded ? Self.successInterval : Self.failureInterval
        // A backwards clock change must not suppress refreshes indefinitely.
        return elapsed < 0 || elapsed >= interval
    }

    private func finish(_ current: Refresh) async {
        let snapshot = await current.task.value
        // Multiple resolve calls may await the same refresh; apply it exactly once.
        guard refresh?.id == current.id else { return }
        refresh = nil
        if snapshot.successes > 0 {
            cache.entries.merge(snapshot.entries) { old, new in
                // If a partial source refresh loses a previously explicit rate,
                // retain the older whole record rather than making usage free.
                let coversOld = (old.price.cacheWrite == nil || new.price.cacheWrite != nil)
                    && (old.price.cacheRead == nil || new.price.cacheRead != nil)
                    && (old.price.fastMultiplier == nil || new.price.fastMultiplier != nil)
                return coversOld ? new : old
            }
            cache.includesGoogleCatalog = true
        }
        cache.lastAttempt = current.startedAt
        cache.lastAttemptSucceeded = snapshot.successes > 0
        cache.lastAttemptWasPartial = snapshot.successes == 1
        persist()
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(cache).write(to: cacheURL, options: .atomic)
            writeIssue = nil
            readIssue = nil
        } catch {
            writeIssue = "价格缓存写入失败，重启后可能需要重新获取"
        }
    }

    private static func readCache(at url: URL) -> (cache: Cache, issue: String?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (Cache(), nil) }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= maximumFeedBytes else { throw PricingError.invalidData }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var cache = try decoder.decode(Cache.self, from: data)
            guard cache.version == 1 else { throw PricingError.invalidData }
            let originalCount = cache.entries.count
            cache.entries = cache.entries.filter { model, entry in
                !model.isEmpty && entry.price.isValid
                    && validCachedProviders.contains(entry.provider)
                    && [liteLLMURL.absoluteString, modelsDevURL.absoluteString].contains(entry.source)
                    && entry.fetchedAt.timeIntervalSince1970.isFinite
            }
            if let attemptedAt = cache.lastAttempt, !attemptedAt.timeIntervalSince1970.isFinite {
                cache.lastAttempt = nil
                cache.lastAttemptSucceeded = false
            }
            return (cache, cache.entries.count == originalCount ? nil : "部分价格缓存无效，已忽略")
        } catch {
            return (Cache(), "价格缓存读取失败，将重新获取")
        }
    }

    private static func fetchSnapshot(fetcher: @escaping Fetcher, now: Date) async -> Snapshot {
        // These continuations enforce a common finite deadline even for injected
        // fetchers that ignore cancellation; no task-group wait can extend it.
        async let liteResult = boundedFetch(liteLLMURL, fetcher: fetcher)
        async let modelsResult = boundedFetch(modelsDevURL, fetcher: fetcher)
        let (liteData, modelsData) = await (liteResult, modelsResult)
        var successes = 0
        var entries: [String: Entry] = [:]
        if case .success(let data) = liteData,
           let parsed = try? parseLiteLLM(data, now: now) {
            entries = parsed
            successes += 1
        }
        if case .success(let data) = modelsData,
           let parsed = try? parseModelsDev(data, now: now) {
            successes += 1
            for (model, candidate) in parsed {
                guard let existing = entries[model] else { entries[model] = candidate; continue }
                // Never splice unrelated records. Prefer the second whole record
                // only if it supplies every cache rate in the first, plus another.
                let old = existing.price
                let new = candidate.price
                let coversOld = (old.cacheWrite == nil || new.cacheWrite != nil)
                    && (old.cacheRead == nil || new.cacheRead != nil)
                let moreComplete = (old.cacheWrite == nil && new.cacheWrite != nil)
                    || (old.cacheRead == nil && new.cacheRead != nil)
                    || (old.fastMultiplier == nil && new.fastMultiplier != nil)
                let coversFast = old.fastMultiplier == nil || new.fastMultiplier != nil
                if coversOld && coversFast && moreComplete { entries[model] = candidate }
            }
        }
        return Snapshot(entries: entries, successes: successes)
    }

    private static func parseLiteLLM(_ data: Data, now: Date) throws -> [String: Entry] {
        let root = try dictionary(data)
        var entries: [String: Entry] = [:]
        for (rawModel, raw) in root {
            guard !rawModel.isEmpty, let record = raw as? [String: Any],
                  let provider = record["litellm_provider"] as? String,
                  liteLLMProviders.contains(provider),
                  let model = canonicalLiteLLMModel(rawModel, provider: provider) else { continue }
            if let mode = record["mode"] as? String, !["chat", "completion"].contains(mode) { continue }
            guard let base = price(record, input: "input_cost_per_token", output: "output_cost_per_token",
                                    cacheWrite: "cache_creation_input_token_cost", cacheRead: "cache_read_input_token_cost", divisor: 1) else { continue }
            let providerSpecific = record["provider_specific_entry"] as? [String: Any]
            let multiplier = number(providerSpecific?["fast"]).flatMap { $0 > 0 ? $0 : nil }
            let price = ModelPrice(input: base.input, output: base.output, cacheWrite: base.cacheWrite,
                                   cacheRead: base.cacheRead, fastMultiplier: multiplier)
            if rawModel == model || entries[model] == nil {
                entries[model] = Entry(price: price, provider: provider, source: liteLLMURL.absoluteString, fetchedAt: now)
            }
        }
        return entries
    }

    private static func canonicalLiteLLMModel(_ rawModel: String, provider: String) -> String? {
        if provider == "gemini", rawModel.hasPrefix("gemini/") {
            let stripped = String(rawModel.dropFirst("gemini/".count))
            return (!stripped.isEmpty && !stripped.contains("/")) ? stripped : nil
        }
        return rawModel.contains("/") ? nil : rawModel
    }

    private static func parseModelsDev(_ data: Data, now: Date) throws -> [String: Entry] {
        let root = try dictionary(data)
        var entries: [String: Entry] = [:]
        for provider in modelsDevProviders {
            guard let group = root[provider] as? [String: Any], let models = group["models"] as? [String: Any] else { continue }
            for (model, raw) in models {
                guard !model.isEmpty, let record = raw as? [String: Any], let cost = record["cost"] as? [String: Any] else { continue }
                if let id = record["id"] as? String, id != model { continue }
                if let modalities = record["modalities"] as? [String: Any],
                   let output = modalities["output"] as? [String], !output.contains("text") { continue }
                guard let base = price(cost, input: "input", output: "output", cacheWrite: "cache_write", cacheRead: "cache_read", divisor: 1_000_000) else { continue }
                let experimental = record["experimental"] as? [String: Any]
                let modes = experimental?["modes"] as? [String: Any]
                let fast = modes?["fast"] as? [String: Any]
                let fastCost = fast?["cost"] as? [String: Any]
                let multiplier = fastCost.flatMap { fastMultiplier(base: base, fast: $0) }
                let price = ModelPrice(input: base.input, output: base.output, cacheWrite: base.cacheWrite,
                                       cacheRead: base.cacheRead, fastMultiplier: multiplier)
                entries[model] = Entry(price: price, provider: provider, source: modelsDevURL.absoluteString, fetchedAt: now)
            }
        }
        return entries
    }

    private static func dictionary(_ data: Data) throws -> [String: Any] {
        guard data.count <= maximumFeedBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw PricingError.invalidData }
        return root
    }

    private static func price(_ record: [String: Any], input: String, output: String,
                              cacheWrite: String, cacheRead: String, divisor: Double) -> ModelPrice? {
        guard let inputRate = number(record[input]), let outputRate = number(record[output]) else { return nil }
        // Optional fields may be absent. An explicitly malformed field invalidates
        // this record rather than silently converting it to zero or dropping it.
        if record[cacheWrite] != nil, number(record[cacheWrite]) == nil { return nil }
        if record[cacheRead] != nil, number(record[cacheRead]) == nil { return nil }
        let price = ModelPrice(input: inputRate / divisor, output: outputRate / divisor,
                               cacheWrite: number(record[cacheWrite]).map { $0 / divisor },
                               cacheRead: number(record[cacheRead]).map { $0 / divisor })
        return price.isValid ? price : nil
    }

    private static func number(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let number = value.doubleValue
        return number.isFinite && number >= 0 ? number : nil
    }

    /// A scalar override is safe only when published fast prices have one ratio
    /// across every nonzero base category; token categories are never inferred.
    private static func fastMultiplier(base: ModelPrice, fast: [String: Any]) -> Double? {
        let categories: [(Double?, String)] = [(base.input, "input"), (base.output, "output"),
                                              (base.cacheWrite, "cache_write"), (base.cacheRead, "cache_read")]
        var multiplier: Double?
        for (baseRate, key) in categories {
            guard let baseRate else { continue }
            if baseRate == 0 {
                if let raw = fast[key], number(raw) != 0 { return nil }
                continue
            }
            guard let fastRate = number(fast[key]) else { return nil }
            let ratio = (fastRate / 1_000_000) / baseRate
            guard ratio.isFinite, ratio > 0 else { return nil }
            if let multiplier {
                guard abs(ratio - multiplier) <= max(abs(ratio), abs(multiplier)) * 1e-10 else { return nil }
            } else {
                multiplier = ratio
            }
        }
        return multiplier
    }

    private enum PricingError: Error {
        case invalidData
        case timeout
        case httpStatus
    }

    private static func download(_ url: URL) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 8
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { throw PricingError.httpStatus }
        guard data.count <= maximumFeedBytes else { throw PricingError.invalidData }
        return data
    }

    private static func boundedFetch(_ url: URL, fetcher: @escaping Fetcher) async -> Result<Data, any Error> {
        let race = FetchRace()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.setContinuation(continuation)
                let work = Task {
                    do { race.finish(.success(try await fetcher(url))) }
                    catch { race.finish(.failure(error)) }
                }
                let deadline = Task {
                    do { try await Task.sleep(nanoseconds: 9_000_000_000) }
                    catch { return }
                    race.finish(.failure(PricingError.timeout))
                }
                race.setTasks(work: work, deadline: deadline)
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    /// The lock protects a single continuation and its racing unstructured tasks.
    /// Completion cancels both tasks without waiting for an uncooperative fetcher.
    private final class FetchRace: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<Data, any Error>, Never>?
        private var result: Result<Data, any Error>?
        private var work: Task<Void, Never>?
        private var deadline: Task<Void, Never>?

        func setContinuation(_ continuation: CheckedContinuation<Result<Data, any Error>, Never>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func setTasks(work: Task<Void, Never>, deadline: Task<Void, Never>) {
            lock.lock()
            if result != nil {
                lock.unlock()
                work.cancel()
                deadline.cancel()
            } else {
                self.work = work
                self.deadline = deadline
                lock.unlock()
            }
        }

        func finish(_ result: Result<Data, any Error>) {
            lock.lock()
            guard self.result == nil else { lock.unlock(); return }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            let work = self.work
            let deadline = self.deadline
            self.work = nil
            self.deadline = nil
            lock.unlock()
            work?.cancel()
            deadline?.cancel()
            continuation?.resume(returning: result)
        }
    }
}
