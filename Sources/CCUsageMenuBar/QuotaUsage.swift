import Foundation
import CoreFoundation

enum BoundedProcessError: LocalizedError {
    case timeout(TimeInterval)
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .timeout(let seconds):
            return "命令执行超时（>\(Int(seconds))s）"
        case .executionFailed(let message):
            return message
        }
    }
}

/// 并发读取 stdout / stderr 并强制执行超时终止，避免 64KB 管道死锁或外部进程挂死导致面板停更。
enum BoundedProcess {
    static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 15
    ) async throws -> (stdout: Data, stderr: Data, status: Int32) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = Pipe()

        let gate = TerminationGate()
        process.terminationHandler = { proc in
            gate.signal(status: proc.terminationStatus)
        }

        try process.run()

        async let outData = Task.detached {
            outPipe.fileHandleForReading.readDataToEndOfFile()
        }.value
        async let errData = Task.detached {
            errPipe.fileHandleForReading.readDataToEndOfFile()
        }.value

        let deadline = Task {
            let nanos = UInt64(max(0.1, timeout) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            if gate.markTimedOut() {
                if process.isRunning { process.terminate() }
            }
        }

        let exitStatus = await gate.wait()
        deadline.cancel()
        let (stdout, stderr) = await (outData, errData)

        if gate.didTimeOut {
            throw BoundedProcessError.timeout(timeout)
        }
        return (stdout, stderr, exitStatus)
    }

    private final class TerminationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Int32, Never>?
        private var finishedStatus: Int32?
        private(set) var didTimeOut = false

        func wait() async -> Int32 {
            await withCheckedContinuation { cont in
                lock.lock()
                if let status = finishedStatus {
                    lock.unlock()
                    cont.resume(returning: status)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }

        func signal(status: Int32) {
            lock.lock()
            guard finishedStatus == nil else {
                lock.unlock()
                return
            }
            finishedStatus = status
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: status)
        }

        func markTimedOut() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard finishedStatus == nil else { return false }
            didTimeOut = true
            return true
        }
    }
}

struct QuotaBucket: Sendable, Equatable, Identifiable {
    var id: String { windowLabel }
    let windowLabel: String
    let remainingFraction: Double
    let resetAt: Date?

    var remainingPercent: Int {
        Int((min(1, max(0, remainingFraction)) * 100).rounded())
    }
}

struct QuotaGroupStatus: Sendable, Equatable, Identifiable {
    let id: String
    let title: String
    let buckets: [QuotaBucket]
    let observedAt: Date?
}

/// 零风控风险的额度窗口读取器：
/// - Codex：纯离线只读本机 ~/.codex/sessions 会话日志中服务端已下发的 rate_limits，零网络请求；
/// - Antigravity：低频调用官方原厂 CLI `agy usage --json`（默认 10 分钟缓存节流）；
/// - Claude：绝不读取账号凭据或请求在线接口。
actor QuotaUsage {
    typealias AgyFetcher = @Sendable () async throws -> Data

    static let shared = QuotaUsage()

    private static let agySuccessInterval: TimeInterval = 10 * 60
    private static let agyForceInterval: TimeInterval = 15
    private static let agyFailureInterval: TimeInterval = 3 * 60
    private static let minimumValidResetEpoch: TimeInterval = 946_684_800 // 2000-01-01T00:00:00Z
    private static let rateLimitsMarker = Data("\"rate_limits\"".utf8)
    private static let sessionMetaMarker = Data("\"session_meta\"".utf8)

    private struct Fingerprint: Equatable {
        let size: Int
        let modified: Date
    }

    private struct RawCodexWindow: Sendable, Equatable {
        let windowMinutes: Int
        let usedPercent: Double
        let resetsAtEpoch: TimeInterval?
    }

    private struct RawCodexQuotaRecord: Sendable, Equatable {
        let timestamp: Date
        let windows: [RawCodexWindow]
    }

    private let codexSessionsDirectory: URL?
    private let agyFetcher: AgyFetcher?
    private var codexFileCache: [String: (fingerprint: Fingerprint, record: RawCodexQuotaRecord?)] = [:]
    private var cachedAgyGroups: [QuotaGroupStatus] = []
    private var lastAgyAttempt: Date?
    private var lastAgySucceeded = false

    init(codexSessionsDirectory: URL? = nil, agyFetcher: AgyFetcher? = nil) {
        self.codexSessionsDirectory = codexSessionsDirectory
        self.agyFetcher = agyFetcher
    }

    func instantSnapshot(now: Date = Date()) -> [QuotaGroupStatus] {
        var result = Self.normalizeExpiredBuckets(in: cachedAgyGroups, now: now)
        if let codexGroup = loadCodexQuota(now: now) {
            result.append(codexGroup)
        }
        return result
    }

    func load(forceAgyRefresh: Bool = false, now: Date = Date()) async -> [QuotaGroupStatus] {
        async let agyGroups = loadAntigravityQuota(force: forceAgyRefresh, now: now)
        let codexGroup = loadCodexQuota(now: now)
        var result = await agyGroups
        if let codexGroup {
            result.append(codexGroup)
        }
        return result
    }

    // MARK: - Antigravity (`agy usage --json`)

    private func loadAntigravityQuota(force: Bool, now: Date) async -> [QuotaGroupStatus] {
        if shouldRefreshAgy(force: force, now: now) {
            lastAgyAttempt = now
            do {
                let raw: Data
                if let agyFetcher {
                    raw = try await agyFetcher()
                } else if let binary = Self.resolveAgyBinary() {
                    let output = try await BoundedProcess.run(
                        executable: binary,
                        arguments: ["usage", "--json"],
                        environment: Self.childEnvironment(),
                        timeout: 12
                    )
                    guard output.status == 0 else {
                        let err = String(data: output.stderr, encoding: .utf8) ?? "agy usage 执行失败"
                        throw BoundedProcessError.executionFailed(err)
                    }
                    raw = output.stdout
                } else {
                    lastAgySucceeded = false
                    return cachedAgyGroups
                }

                let parsed = try Self.parseAgyUsageJSON(raw, now: now)
                if !parsed.isEmpty {
                    cachedAgyGroups = parsed
                    lastAgySucceeded = true
                } else {
                    lastAgySucceeded = false
                }
            } catch {
                lastAgySucceeded = false
            }
        }
        return Self.normalizeExpiredBuckets(in: cachedAgyGroups, now: now)
    }

    private func shouldRefreshAgy(force: Bool, now: Date) -> Bool {
        guard let last = lastAgyAttempt else { return true }
        let elapsed = now.timeIntervalSince(last)
        if elapsed < 0 { return true }
        if force { return elapsed >= Self.agyForceInterval }
        let cooldown = lastAgySucceeded ? Self.agySuccessInterval : Self.agyFailureInterval
        return elapsed >= cooldown
    }

    static func parseAgyUsageJSON(_ data: Data, now: Date = Date()) throws -> [QuotaGroupStatus] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = root["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else {
            throw BoundedProcessError.executionFailed("agy usage 返回格式无法识别")
        }

        let standardISO = ISO8601DateFormatter()
        standardISO.formatOptions = [.withInternetDateTime]
        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var results: [QuotaGroupStatus] = []
        for group in groups {
            guard let rawName = group["name"] as? String,
                  let rawBuckets = group["buckets"] as? [[String: Any]] else { continue }

            var parsedBuckets: [(order: Int, bucket: QuotaBucket)] = []
            for item in rawBuckets {
                guard let window = item["window"] as? String,
                      let number = item["remaining_fraction"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite else { continue }

                let label: String
                let order: Int
                switch window.lowercased() {
                case "5h":
                    label = "5h"
                    order = 0
                case "weekly", "7d":
                    label = "7d"
                    order = 1
                default:
                    label = window
                    order = 2
                }

                var fraction = min(1, max(0, number.doubleValue))
                var resetAt: Date?
                if let resetText = item["reset_time"] as? String,
                   let parsedDate = standardISO.date(from: resetText) ?? fractionalISO.date(from: resetText),
                   parsedDate.timeIntervalSince1970 > minimumValidResetEpoch {
                    if parsedDate <= now {
                        fraction = 1.0
                        resetAt = nil
                    } else {
                        resetAt = parsedDate
                    }
                }

                parsedBuckets.append((order, QuotaBucket(windowLabel: label, remainingFraction: fraction, resetAt: resetAt)))
            }

            guard !parsedBuckets.isEmpty else { continue }
            parsedBuckets.sort { $0.order < $1.order }

            let title: String
            let id: String
            switch rawName {
            case "Gemini Models":
                title = "Antigravity · Gemini"
                id = "agy-gemini"
            case "Claude and GPT models":
                title = "Antigravity · Claude/GPT"
                id = "agy-3p"
            default:
                title = "Antigravity · \(rawName)"
                id = "agy-\(rawName.lowercased())"
            }

            results.append(QuotaGroupStatus(
                id: id,
                title: title,
                buckets: parsedBuckets.map(\.bucket),
                observedAt: now
            ))
        }
        return results
    }

    private static func normalizeExpiredBuckets(in groups: [QuotaGroupStatus], now: Date) -> [QuotaGroupStatus] {
        groups.map { group in
            let buckets = group.buckets.map { bucket -> QuotaBucket in
                if let resetAt = bucket.resetAt, resetAt <= now {
                    return QuotaBucket(windowLabel: bucket.windowLabel, remainingFraction: 1.0, resetAt: nil)
                }
                return bucket
            }
            return QuotaGroupStatus(id: group.id, title: group.title, buckets: buckets, observedAt: group.observedAt)
        }
    }

    private static func resolveAgyBinary() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["AGY_BIN"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        let home = fm.homeDirectoryForCurrentUser
        candidates += [
            home.appendingPathComponent(".local/bin/agy"),
            home.appendingPathComponent(".gemini/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy"),
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    private static func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["\(home)/.local/bin", "\(home)/.gemini/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let existing = env["PATH"].map { $0.split(separator: ":").map(String.init) } ?? []
        var seen = Set<String>()
        env["PATH"] = (extra + existing).filter { seen.insert($0).inserted }.joined(separator: ":")
        return env
    }

    // MARK: - Codex (offline local JSONL `rate_limits`)

    private func loadCodexQuota(now: Date) -> QuotaGroupStatus? {
        let fm = FileManager.default
        let sessionsRoot = codexSessionsDirectory ?? Self.defaultCodexSessionsDirectory()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sessionsRoot.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        let cutoff = min(now.addingTimeInterval(-14 * 86_400), Date().addingTimeInterval(-14 * 86_400))
        guard let enumerator = fm.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        struct CandidateFile {
            let url: URL
            let size: Int
            let modified: Date
        }

        var files: [CandidateFile] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            let modified = values.contentModificationDate ?? .distantPast
            if modified < cutoff { continue }
            files.append(CandidateFile(url: url.standardizedFileURL.resolvingSymlinksInPath(), size: values.fileSize ?? 0, modified: modified))
        }

        files.sort { $0.modified > $1.modified }

        var activePaths = Set<String>()
        var latest: RawCodexQuotaRecord?

        for file in files {
            let path = file.url.path
            activePaths.insert(path)
            if let currentLatest = latest, file.modified < currentLatest.timestamp {
                continue
            }
            let fp = Fingerprint(size: file.size, modified: file.modified)
            let record: RawCodexQuotaRecord?
            if let cached = codexFileCache[path], cached.fingerprint == fp {
                record = cached.record
            } else if let data = try? Data(contentsOf: file.url) {
                record = Self.parseLatestCodexQuota(from: data)
                codexFileCache[path] = (fp, record)
            } else {
                continue
            }

            if let record {
                if latest == nil || record.timestamp > latest!.timestamp {
                    latest = record
                }
            }
        }

        if codexFileCache.count > activePaths.count {
            codexFileCache = codexFileCache.filter { activePaths.contains($0.key) }
        }

        guard let latest else { return nil }
        return Self.makeCodexGroupStatus(from: latest, now: now)
    }

    private static func parseLatestCodexQuota(from data: Data) -> RawCodexQuotaRecord? {
        guard data.range(of: rateLimitsMarker) != nil else { return nil }

        let standardISO = ISO8601DateFormatter()
        standardISO.formatOptions = [.withInternetDateTime]
        let fractionalISO = ISO8601DateFormatter()
        fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var latestRecord: RawCodexQuotaRecord?

        for line in data.split(separator: 10, omittingEmptySubsequences: true) {
            if line.range(of: sessionMetaMarker) != nil,
               let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
               obj["type"] as? String == "session_meta",
               let payload = obj["payload"] as? [String: Any],
               let provider = payload["model_provider"] as? String,
               !provider.isEmpty,
               !provider.lowercased().hasPrefix("openai") {
                // 非 OpenAI 官方订阅端点（如第三方或自建网关）不计入个人订阅配额。
                return nil
            }

            guard line.range(of: rateLimitsMarker) != nil,
                  let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  obj["type"] as? String == "event_msg",
                  let tsText = obj["timestamp"] as? String,
                  let timestamp = fractionalISO.date(from: tsText) ?? standardISO.date(from: tsText),
                  let payload = obj["payload"] as? [String: Any],
                  let rateLimits = payload["rate_limits"] as? [String: Any] else {
                continue
            }

            var windows: [RawCodexWindow] = []
            for key in ["primary", "secondary"] {
                guard let bucket = rateLimits[key] as? [String: Any],
                      let usedNum = bucket["used_percent"] as? NSNumber,
                      CFGetTypeID(usedNum) != CFBooleanGetTypeID(),
                      usedNum.doubleValue.isFinite,
                      let winNum = bucket["window_minutes"] as? NSNumber,
                      CFGetTypeID(winNum) != CFBooleanGetTypeID(),
                      winNum.intValue > 0 else { continue }

                var resetEpoch: TimeInterval?
                if let resetNum = bucket["resets_at"] as? NSNumber,
                   CFGetTypeID(resetNum) != CFBooleanGetTypeID(),
                   resetNum.doubleValue.isFinite,
                   resetNum.doubleValue > minimumValidResetEpoch {
                    resetEpoch = resetNum.doubleValue
                }
                windows.append(RawCodexWindow(
                    windowMinutes: winNum.intValue,
                    usedPercent: usedNum.doubleValue,
                    resetsAtEpoch: resetEpoch
                ))
            }

            guard !windows.isEmpty else { continue }
            windows.sort { $0.windowMinutes < $1.windowMinutes }
            if latestRecord == nil || timestamp >= latestRecord!.timestamp {
                latestRecord = RawCodexQuotaRecord(timestamp: timestamp, windows: windows)
            }
        }

        return latestRecord
    }

    private static func makeCodexGroupStatus(from record: RawCodexQuotaRecord, now: Date) -> QuotaGroupStatus {
        let buckets = record.windows.map { win -> QuotaBucket in
            let label = formatWindowMinutes(win.windowMinutes)
            if let epoch = win.resetsAtEpoch {
                let resetDate = Date(timeIntervalSince1970: epoch)
                if resetDate <= now {
                    return QuotaBucket(windowLabel: label, remainingFraction: 1.0, resetAt: nil)
                }
                let remaining = min(1, max(0, (100.0 - win.usedPercent) / 100.0))
                return QuotaBucket(windowLabel: label, remainingFraction: remaining, resetAt: resetDate)
            } else {
                let remaining = min(1, max(0, (100.0 - win.usedPercent) / 100.0))
                return QuotaBucket(windowLabel: label, remainingFraction: remaining, resetAt: nil)
            }
        }
        return QuotaGroupStatus(id: "codex", title: "Codex", buckets: buckets, observedAt: record.timestamp)
    }

    static func formatWindowMinutes(_ minutes: Int) -> String {
        if minutes == 300 { return "5h" }
        if minutes == 10_080 { return "7d" }
        if minutes % 1_440 == 0 { return "\(minutes / 1_440)d" }
        if minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    private static func defaultCodexSessionsDirectory() -> URL {
        if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"], !codexHome.isEmpty {
            let expanded = NSString(string: codexHome).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).appendingPathComponent("sessions", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions", isDirectory: true)
    }
}
