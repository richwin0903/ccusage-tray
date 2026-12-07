import Foundation
import CoreFoundation

/// 纯离线只读本机 Claude Code 与 Codex 最近 5 小时活跃会话日志，补齐每个模型的 5h 滚动窗口消耗。
/// 绝不读取任何账号凭据或发起任何网络请求。
actor RecentWindowUsage {
    static let shared = RecentWindowUsage()

    private static let claudeUsageMarker = Data("\"usage\"".utf8)
    private static let codexTokenMarker = Data("\"token_count\"".utf8)
    private static let codexModelMarker = Data("\"model\"".utf8)
    private static let codexFallbackModel = "gpt-5.5"

    private struct Fingerprint: Equatable {
        let size: Int
        let modified: Date
    }

    private struct TimedRecord: Sendable {
        let timestamp: Date
        let modelName: String
        let tokens: AntigravityTokenTotals
    }

    private let claudeProjectRoots: [URL]?
    private let codexSessionsRoot: URL?
    private var fileCache: [String: (fingerprint: Fingerprint, records: [TimedRecord])] = [:]

    init(claudeProjectRoots: [URL]? = nil, codexSessionsRoot: URL? = nil) {
        self.claudeProjectRoots = claudeProjectRoots
        self.codexSessionsRoot = codexSessionsRoot
    }

    func fiveHourTokens(
        now: Date = Date(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: AntigravityTokenTotals] {
        let windowStart = now.addingTimeInterval(-5 * 3600)
        let windowEnd = now.addingTimeInterval(60)
        let fileCutoff = min(windowStart.addingTimeInterval(-600), Date().addingTimeInterval(-6 * 3600))

        var totalsByModel: [String: AntigravityTokenTotals] = [:]
        var activePaths = Set<String>()

        let claudeRoots = claudeProjectRoots ?? Self.resolveClaudeProjectRoots(environment: environment)
        for root in claudeRoots {
            accumulate(
                in: root,
                fileCutoff: fileCutoff,
                windowStart: windowStart,
                windowEnd: windowEnd,
                parser: Self.parseClaudeSession,
                activePaths: &activePaths,
                into: &totalsByModel
            )
        }

        let codexRoot = codexSessionsRoot ?? Self.resolveCodexSessionsRoot(environment: environment)
        accumulate(
            in: codexRoot,
            fileCutoff: fileCutoff,
            windowStart: windowStart,
            windowEnd: windowEnd,
            parser: Self.parseCodexSession,
            activePaths: &activePaths,
            into: &totalsByModel
        )

        if fileCache.count > activePaths.count {
            fileCache = fileCache.filter { activePaths.contains($0.key) }
        }

        return totalsByModel
    }

    private func accumulate(
        in directory: URL,
        fileCutoff: Date,
        windowStart: Date,
        windowEnd: Date,
        parser: (Data) -> [TimedRecord],
        activePaths: inout Set<String>,
        into totalsByModel: inout [String: AntigravityTokenTotals]
    ) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue,
              let enumerator = fm.enumerator(
                  at: directory,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              ) else { return }

        for case let rawURL as URL in enumerator where rawURL.pathExtension == "jsonl" {
            let file = rawURL.standardizedFileURL.resolvingSymlinksInPath()
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            let modified = values.contentModificationDate ?? .distantPast
            if modified < fileCutoff && fileCache[file.path] == nil {
                continue
            }

            let path = file.path
            activePaths.insert(path)
            let fp = Fingerprint(size: values.fileSize ?? 0, modified: modified)
            let records: [TimedRecord]
            if let cached = fileCache[path], cached.fingerprint == fp {
                records = cached.records
            } else if let data = try? Data(contentsOf: file) {
                records = parser(data)
                fileCache[path] = (fp, records)
            } else {
                continue
            }

            for record in records where record.timestamp >= windowStart && record.timestamp <= windowEnd {
                var current = totalsByModel[record.modelName, default: AntigravityTokenTotals()]
                current.add(record.tokens)
                totalsByModel[record.modelName] = current
            }
        }
    }

    // MARK: - Claude offline JSONL parser

    private static func parseClaudeSession(_ data: Data) -> [TimedRecord] {
        guard data.range(of: claudeUsageMarker) != nil else { return [] }

        let standardISO = ISO8601DateFormatter()
        standardISO.formatOptions = [.withInternetDateTime]
        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        struct KeyedEntry {
            let order: Int
            let record: TimedRecord
        }

        var keyed: [String: KeyedEntry] = [:]
        var unkeyed: [(order: Int, record: TimedRecord)] = []
        var sequence = 0

        for line in data.split(separator: 10, omittingEmptySubsequences: true) {
            guard line.range(of: claudeUsageMarker) != nil,
                  let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let tsText = obj["timestamp"] as? String,
                  let timestamp = fractionalISO.date(from: tsText) ?? standardISO.date(from: tsText),
                  let message = obj["message"] as? [String: Any],
                  let rawModel = (message["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawModel.isEmpty,
                  rawModel != "<synthetic>",
                  let usage = message["usage"] as? [String: Any] else {
                continue
            }

            let totals = AntigravityTokenTotals(
                inputTokens: nonNegativeInt(usage["input_tokens"]),
                outputTokens: nonNegativeInt(usage["output_tokens"]),
                cacheCreationTokens: nonNegativeInt(usage["cache_creation_input_tokens"]),
                cacheReadTokens: nonNegativeInt(usage["cache_read_input_tokens"])
            )
            guard totals.totalTokens > 0 else { continue }

            sequence += 1
            let record = TimedRecord(timestamp: timestamp, modelName: rawModel, tokens: totals)
            let msgId = (message["id"] as? String) ?? ""
            let reqId = (obj["requestId"] as? String) ?? ""
            if msgId.isEmpty && reqId.isEmpty {
                unkeyed.append((sequence, record))
            } else {
                let dedupKey = "\(msgId)|\(reqId)"
                if let existing = keyed[dedupKey] {
                    if totals.totalTokens >= existing.record.tokens.totalTokens {
                        keyed[dedupKey] = KeyedEntry(order: existing.order, record: record)
                    }
                } else {
                    keyed[dedupKey] = KeyedEntry(order: sequence, record: record)
                }
            }
        }

        var merged = unkeyed + keyed.values.map { ($0.order, $0.record) }
        merged.sort { $0.order < $1.order }
        return merged.map(\.record)
    }

    // MARK: - Codex offline JSONL parser

    private static func parseCodexSession(_ data: Data) -> [TimedRecord] {
        guard data.range(of: codexTokenMarker) != nil else { return [] }

        let standardISO = ISO8601DateFormatter()
        standardISO.formatOptions = [.withInternetDateTime]
        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        struct CumulativeTuple: Equatable {
            let input: Int
            let cached: Int
            let cacheWrite: Int
            let output: Int
        }

        var currentModel: String?
        var previousTotals: CumulativeTuple?
        var records: [TimedRecord] = []

        for line in data.split(separator: 10, omittingEmptySubsequences: true) {
            guard line.range(of: codexTokenMarker) != nil || line.range(of: codexModelMarker) != nil,
                  let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let type = obj["type"] as? String else {
                continue
            }

            if type == "turn_context",
               let payload = obj["payload"] as? [String: Any],
               let rawModel = (payload["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawModel.isEmpty {
                currentModel = normalizeCodexModel(rawModel)
                continue
            }

            guard type == "event_msg",
                  let payload = obj["payload"] as? [String: Any],
                  let eventType = payload["type"] as? String else {
                continue
            }

            if eventType == "thread_settings_applied",
               let settings = payload["thread_settings"] as? [String: Any],
               let rawModel = (settings["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawModel.isEmpty {
                currentModel = normalizeCodexModel(rawModel)
                continue
            }

            guard eventType == "token_count",
                  let tsText = obj["timestamp"] as? String,
                  let timestamp = fractionalISO.date(from: tsText) ?? standardISO.date(from: tsText),
                  let info = payload["info"] as? [String: Any],
                  let totalObj = info["total_token_usage"] as? [String: Any] else {
                continue
            }

            let cumulative = CumulativeTuple(
                input: nonNegativeInt(totalObj["input_tokens"]),
                cached: nonNegativeInt(totalObj["cached_input_tokens"]),
                cacheWrite: nonNegativeInt(totalObj["cache_write_input_tokens"]),
                output: nonNegativeInt(totalObj["output_tokens"])
            )
            if cumulative == previousTotals {
                continue
            }

            let deltaInputAll: Int
            let deltaCached: Int
            let deltaCacheWrite: Int
            let deltaOutput: Int

            if let prev = previousTotals {
                deltaInputAll = max(0, cumulative.input - prev.input)
                deltaCached = max(0, cumulative.cached - prev.cached)
                deltaCacheWrite = max(0, cumulative.cacheWrite - prev.cacheWrite)
                deltaOutput = max(0, cumulative.output - prev.output)
            } else if let lastObj = info["last_token_usage"] as? [String: Any] {
                deltaInputAll = nonNegativeInt(lastObj["input_tokens"])
                deltaCached = nonNegativeInt(lastObj["cached_input_tokens"])
                deltaCacheWrite = nonNegativeInt(lastObj["cache_write_input_tokens"])
                deltaOutput = nonNegativeInt(lastObj["output_tokens"])
            } else {
                deltaInputAll = cumulative.input
                deltaCached = cumulative.cached
                deltaCacheWrite = cumulative.cacheWrite
                deltaOutput = cumulative.output
            }
            previousTotals = cumulative

            // Codex 的 input_tokens 包含 cached_input_tokens，需扣除缓存命中部分得到未缓存输入。
            let uncachedInput = max(0, deltaInputAll - deltaCached)
            let totals = AntigravityTokenTotals(
                inputTokens: uncachedInput,
                outputTokens: deltaOutput,
                cacheCreationTokens: deltaCacheWrite,
                cacheReadTokens: deltaCached
            )
            guard totals.totalTokens > 0 else { continue }

            let modelName = currentModel ?? codexFallbackModel
            records.append(TimedRecord(timestamp: timestamp, modelName: modelName, tokens: totals))
        }

        return records
    }

    private static func normalizeCodexModel(_ raw: String) -> String {
        if raw == "codex-auto-review" {
            return codexFallbackModel
        }
        return raw
    }

    // MARK: - Directory discovery

    private static func resolveClaudeProjectRoots(environment: [String: String]) -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let baseCandidates: [URL]
        if let configured = environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty {
            baseCandidates = configured.split(separator: ",").map { raw in
                let path = NSString(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
                let url = URL(fileURLWithPath: path)
                return url.lastPathComponent == "projects" ? url : url.appendingPathComponent("projects", isDirectory: true)
            }
        } else {
            let xdg = environment["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0) }
                ?? home.appendingPathComponent(".config")
            baseCandidates = [
                xdg.appendingPathComponent("claude/projects", isDirectory: true),
                home.appendingPathComponent(".claude/projects", isDirectory: true),
            ]
        }

        var seen = Set<String>()
        return baseCandidates.compactMap { candidate in
            let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir),
                  isDir.boolValue,
                  seen.insert(resolved.path).inserted else {
                return nil
            }
            return resolved
        }
    }

    private static func resolveCodexSessionsRoot(environment: [String: String]) -> URL {
        if let codexHome = environment["CODEX_HOME"], !codexHome.isEmpty {
            let expanded = NSString(string: codexHome).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).appendingPathComponent("sessions", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions", isDirectory: true)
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
