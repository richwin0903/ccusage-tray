import Foundation
import CoreFoundation

struct AntigravityTokenTotals: Sendable, Equatable {
    var inputTokens = 0
    var outputTokens = 0
    var cacheCreationTokens = 0
    var cacheReadTokens = 0

    var totalTokens: Int {
        inputTokens + outputTokens + cacheCreationTokens + cacheReadTokens
    }

    mutating func add(_ other: AntigravityTokenTotals) {
        inputTokens += other.inputTokens
        outputTokens += other.outputTokens
        cacheCreationTokens += other.cacheCreationTokens
        cacheReadTokens += other.cacheReadTokens
    }
}

struct AntigravityModelUsage: Sendable, Equatable {
    let modelName: String
    let cost: Double
    let tokens: AntigravityTokenTotals
}

struct AntigravityDayUsage: Sendable, Equatable {
    let period: String
    let totalTokens: Int
    let totalCost: Double
    let models: [AntigravityModelUsage]
}

struct AntigravitySnapshot: Sendable {
    let dailyTokens: [String: [String: AntigravityTokenTotals]]
    let fiveHourTokens: [String: AntigravityTokenTotals]

    var isEmpty: Bool {
        dailyTokens.isEmpty && fiveHourTokens.isEmpty
    }

    func requiredPricingModels(builtIn: [String: ModelPrice]) -> [String] {
        var rawModels = Set(fiveHourTokens.keys)
        for byModel in dailyTokens.values {
            rawModels.formUnion(byModel.keys)
        }
        var requested = Set<String>()
        for raw in rawModels where raw != AntigravityUsage.unknownModelName {
            if let direct = builtIn[raw], direct.isValid {
                requested.insert(raw)
            } else {
                requested.insert(AntigravityUsage.pricingModelName(for: raw))
            }
        }
        return requested.sorted()
    }

    func summarize(prices: [String: ModelPrice]) -> AntigravitySummary {
        var unpriced = Set<String>()

        func evaluate(modelName: String, totals: AntigravityTokenTotals) -> Double {
            guard totals.totalTokens > 0 else { return 0 }
            guard modelName != AntigravityUsage.unknownModelName else {
                unpriced.insert(modelName)
                return 0
            }
            let canonical = AntigravityUsage.pricingModelName(for: modelName)
            guard let price = prices[modelName] ?? prices[canonical],
                  price.supports(cacheWrite: totals.cacheCreationTokens > 0, cacheRead: totals.cacheReadTokens > 0) else {
                unpriced.insert(modelName)
                return 0
            }
            return Double(totals.inputTokens) * price.input
                + Double(totals.outputTokens) * price.output
                + Double(totals.cacheCreationTokens) * (price.cacheWrite ?? 0)
                + Double(totals.cacheReadTokens) * (price.cacheRead ?? 0)
        }

        var days: [AntigravityDayUsage] = []
        for period in dailyTokens.keys.sorted() {
            guard let byModel = dailyTokens[period] else { continue }
            var dayTokens = 0
            var dayCost = 0.0
            var modelUsages: [AntigravityModelUsage] = []
            for modelName in byModel.keys.sorted() {
                guard let totals = byModel[modelName], totals.totalTokens > 0 else { continue }
                let cost = evaluate(modelName: modelName, totals: totals)
                dayTokens += totals.totalTokens
                dayCost += cost
                modelUsages.append(AntigravityModelUsage(modelName: modelName, cost: cost, tokens: totals))
            }
            guard dayTokens > 0 else { continue }
            modelUsages.sort {
                if $0.cost != $1.cost { return $0.cost > $1.cost }
                if $0.tokens.totalTokens != $1.tokens.totalTokens { return $0.tokens.totalTokens > $1.tokens.totalTokens }
                return $0.modelName < $1.modelName
            }
            days.append(AntigravityDayUsage(period: period, totalTokens: dayTokens, totalCost: dayCost, models: modelUsages))
        }

        var fiveHourCost = 0.0
        var fiveHourByModel: [String: Double] = [:]
        for (modelName, totals) in fiveHourTokens {
            let cost = evaluate(modelName: modelName, totals: totals)
            fiveHourCost += cost
            fiveHourByModel[modelName] = cost
        }

        return AntigravitySummary(
            days: days,
            fiveHourCost: fiveHourCost,
            fiveHourByModel: fiveHourByModel,
            unpricedModels: unpriced
        )
    }
}

struct AntigravitySummary: Sendable, Equatable {
    let days: [AntigravityDayUsage]
    let fiveHourCost: Double
    let fiveHourByModel: [String: Double]
    let unpricedModels: Set<String>
}

/// 读取本机 Antigravity（IDE 与 CLI）各会话下的 transcript.jsonl 增量统计 Token 用量。
/// 只读访问会话日志，不修改任何源文件。
actor AntigravityUsage {
    static let shared = AntigravityUsage()
    static let unknownModelName = "antigravity-unknown"

    private static let orchestratorAliases: [String: String] = [
        "gemini-pro-orchestrator": "gemini-4-carbon",
        "gemini-pro-orchestrator-neon": "gemini-4-neon",
        "gemini-pro-orchestrator-argon": "gemini-4-argon",
    ]

    private static let effortSuffixes = [
        "-tiered-xhigh", "-tiered-high", "-tiered-medium", "-tiered-low",
        "-xhigh", "-high", "-medium", "-low",
    ]

    private static let tokensMarker = Data("_tokens\"".utf8)
    private static let modelMarker = Data("\"model\"".utf8)

    private struct Fingerprint: Equatable {
        let size: Int
        let modified: Date
    }

    private struct StepRecord: Sendable {
        let timestamp: Date
        let modelName: String
        let tokens: AntigravityTokenTotals
    }

    private struct DedupKey: Hashable {
        let stepIndex: Int?
        let createdAt: String
        let input: Int
        let output: Int
        let cacheCreation: Int
        let cacheRead: Int
    }

    private let brainDirectories: [URL]?
    private var cache: [String: (fingerprint: Fingerprint, records: [StepRecord])] = [:]

    init(brainDirectories: [URL]? = nil) {
        self.brainDirectories = brainDirectories
    }

    /// 将带推理档位后缀的 Antigravity 模型 ID 映射到公开价目表中的基础模型 ID。
    static func pricingModelName(for rawModel: String) -> String {
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if let mapped = orchestratorAliases[trimmed] {
            return mapped
        }
        guard trimmed.hasPrefix("gemini-") || trimmed.hasPrefix("claude-") else {
            return trimmed
        }
        for suffix in effortSuffixes where trimmed.hasSuffix(suffix) {
            let base = String(trimmed.dropLast(suffix.count))
            if !base.isEmpty, base != "gemini", base != "claude" {
                return base
            }
        }
        return trimmed
    }

    static func defaultBrainDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        let candidates: [URL]
        if let configured = environment["ANTIGRAVITY_BRAIN_DIRS"] {
            let parts = configured.split(separator: ",", omittingEmptySubsequences: true)
            if parts.isEmpty { return [] }
            candidates = parts.map { raw in
                let expanded = NSString(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
        } else {
            candidates = [
                homeDirectory.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true),
                homeDirectory.appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true),
            ]
        }

        let fm = FileManager.default
        var seen = Set<String>()
        return candidates.compactMap { url in
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  seen.insert(resolved.path).inserted else {
                return nil
            }
            return resolved
        }
    }

    func snapshot(now: Date = Date(), calendar: Calendar = .current) -> AntigravitySnapshot {
        let todayStart = calendar.startOfDay(for: now)
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? now.addingTimeInterval(86_400)
        let sinceDate = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
        let fiveHourStart = now.addingTimeInterval(-5 * 3600)
        let fiveHourEnd = now.addingTimeInterval(60)
        let realCutoff = min(sinceDate, Date().addingTimeInterval(-8 * 86_400))

        let roots = brainDirectories ?? Self.defaultBrainDirectories()
        let fm = FileManager.default
        var activeFiles = Set<String>()
        var dailyTokens: [String: [String: AntigravityTokenTotals]] = [:]
        var fiveHourTokens: [String: AntigravityTokenTotals] = [:]

        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"

        for root in roots {
            guard let conversations = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for conversation in conversations {
                let transcript = conversation
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl", isDirectory: false)
                    .standardizedFileURL
                    .resolvingSymlinksInPath()
                guard let values = try? transcript.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      values.isRegularFile == true else { continue }

                let modified = values.contentModificationDate ?? .distantPast
                if modified < realCutoff && cache[transcript.path] == nil {
                    continue
                }

                let path = transcript.path
                activeFiles.insert(path)
                let fingerprint = Fingerprint(size: values.fileSize ?? 0, modified: modified)
                let records: [StepRecord]
                if let cached = cache[path], cached.fingerprint == fingerprint {
                    records = cached.records
                } else if let data = try? Data(contentsOf: transcript) {
                    records = Self.parseTranscript(data)
                    cache[path] = (fingerprint, records)
                } else {
                    continue
                }

                for record in records {
                    if record.timestamp >= sinceDate && record.timestamp < tomorrowStart {
                        let period = formatter.string(from: record.timestamp)
                        var dayMap = dailyTokens[period, default: [:]]
                        var current = dayMap[record.modelName, default: AntigravityTokenTotals()]
                        current.add(record.tokens)
                        dayMap[record.modelName] = current
                        dailyTokens[period] = dayMap
                    }
                    if record.timestamp >= fiveHourStart && record.timestamp <= fiveHourEnd {
                        var current = fiveHourTokens[record.modelName, default: AntigravityTokenTotals()]
                        current.add(record.tokens)
                        fiveHourTokens[record.modelName] = current
                    }
                }
            }
        }

        if cache.count > activeFiles.count {
            cache = cache.filter { activeFiles.contains($0.key) }
        }

        return AntigravitySnapshot(dailyTokens: dailyTokens, fiveHourTokens: fiveHourTokens)
    }

    private static func parseTranscript(_ data: Data) -> [StepRecord] {
        guard !data.isEmpty else { return [] }

        let standardISO = ISO8601DateFormatter()
        standardISO.formatOptions = [.withInternetDateTime]

        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var records: [StepRecord] = []
        var seen = Set<DedupKey>()
        var lastModel: String?

        for line in data.split(separator: 10, omittingEmptySubsequences: true) {
            guard line.range(of: tokensMarker) != nil || line.range(of: modelMarker) != nil,
                  let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                continue
            }

            if let explicitModel = (object["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitModel.isEmpty {
                lastModel = explicitModel
            }

            let input = nonNegativeInt(object["input_tokens"])
            let output = nonNegativeInt(object["output_tokens"])
            let cacheCreation = nonNegativeInt(object["cache_creation_tokens"] ?? object["cache_write_tokens"])
            let cacheRead = nonNegativeInt(object["cache_read_tokens"])
            let totals = AntigravityTokenTotals(
                inputTokens: input,
                outputTokens: output,
                cacheCreationTokens: cacheCreation,
                cacheReadTokens: cacheRead
            )
            guard totals.totalTokens > 0 else { continue }

            guard let createdAt = object["created_at"] as? String,
                  let timestamp = standardISO.date(from: createdAt) ?? fractionalISO.date(from: createdAt) else {
                continue
            }

            let stepIndex = object["step_index"] as? Int
            let dedupKey = DedupKey(
                stepIndex: stepIndex,
                createdAt: createdAt,
                input: input,
                output: output,
                cacheCreation: cacheCreation,
                cacheRead: cacheRead
            )
            guard seen.insert(dedupKey).inserted else { continue }

            let modelName: String
            if let explicitModel = (object["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitModel.isEmpty {
                modelName = explicitModel
            } else {
                modelName = lastModel ?? unknownModelName
            }

            records.append(StepRecord(timestamp: timestamp, modelName: modelName, tokens: totals))
        }

        return records
    }

    private static func nonNegativeInt(_ raw: Any?) -> Int {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return 0
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, doubleValue >= 0, doubleValue <= Double(Int.max) else {
            return 0
        }
        let intValue = number.intValue
        return Double(intValue) == doubleValue ? max(0, intValue) : 0
    }
}
