import Foundation

/// ccusage 20.0.20 rejects an entire JSONL entry if *any* model field is null,
/// including the optional model in usage.iterations added by Claude Code.
/// Feed ccusage a private, incremental snapshot; never edit Claude's own logs.
actor ClaudeUsageCompatibility {
    static let shared = ClaudeUsageCompatibility()

    private struct Fingerprint: Equatable {
        let size: Int
        let modified: Date
        let source: String
    }

    private let directory: URL
    private let retentionInterval: TimeInterval
    private var fingerprints: [String: Fingerprint] = [:]

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CCUsageMenuBar/claude-compat-v1"),
         retentionInterval: TimeInterval = 9 * 86_400) {
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        self.retentionInterval = retentionInterval
    }

    func environment(_ original: [String: String]) throws -> [String: String] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates: [URL]
        if let configured = original["CLAUDE_CONFIG_DIR"] {
            candidates = configured.split(separator: ",").map { raw in
                let path = NSString(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))
                    .expandingTildeInPath
                let url = URL(fileURLWithPath: path)
                return url.lastPathComponent == "projects" ? url.deletingLastPathComponent() : url
            }
        } else {
            let xdg = original["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0) }
                ?? home.appendingPathComponent(".config")
            candidates = [xdg.appendingPathComponent("claude"), home.appendingPathComponent(".claude")]
        }
        var seen = Set<String>()
        let roots = candidates.map { $0.standardizedFileURL.resolvingSymlinksInPath() }.filter {
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: $0.appendingPathComponent("projects").path, isDirectory: &isDirectory)
                && isDirectory.boolValue && seen.insert($0.resolvingSymlinksInPath().path).inserted
        }
        // Preserve ccusage's own behavior (including invalid-configuration errors).
        guard !roots.isEmpty else { return original }

        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let cutoff = Date().addingTimeInterval(-retentionInterval)
        var destinations = Set<String>()
        var mirrorRoots: [String] = []
        for (index, root) in roots.enumerated() {
            let source = root.appendingPathComponent("projects")
            let mirror = directory.appendingPathComponent("source-\(index)")
            let projects = mirror.appendingPathComponent("projects")
            try fm.createDirectory(at: projects, withIntermediateDirectories: true)
            mirrorRoots.append(mirror.path)
            var enumerationError: Error?
            guard let files = fm.enumerator(at: source,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                errorHandler: { _, error in enumerationError = error; return false }) else {
                throw CocoaError(.fileReadUnknown)
            }
            for case let enumeratedFile as URL in files where enumeratedFile.pathExtension == "jsonl" {
                let file = enumeratedFile.standardizedFileURL.resolvingSymlinksInPath()
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                guard values.isRegularFile == true else { continue }
                let modified = values.contentModificationDate ?? .distantPast
                if modified < cutoff { continue }
                let relative = String(file.path.dropFirst(source.path.count + 1))
                let destination = projects.appendingPathComponent(relative)
                destinations.insert(destination.path)
                let fingerprint = Fingerprint(size: values.fileSize ?? 0,
                    modified: modified, source: file.path)
                if fingerprints[destination.path] == fingerprint && fm.fileExists(atPath: destination.path) { continue }
                let data = try Data(contentsOf: file)
                let normalized = try Self.normalize(data)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try normalized.write(to: destination, options: .atomic)
                fingerprints[destination.path] = fingerprint
            }
            if let enumerationError { throw enumerationError }
        }
        // Remove stale snapshot files after sessions are deleted or roots change.
        if let files = fm.enumerator(at: directory, includingPropertiesForKeys: nil) {
            for case let enumeratedFile as URL in files where enumeratedFile.pathExtension == "jsonl" {
                let file = enumeratedFile.standardizedFileURL.resolvingSymlinksInPath()
                guard !destinations.contains(file.path) else { continue }
                try fm.removeItem(at: file)
                fingerprints.removeValue(forKey: file.path)
            }
        }
        var result = original
        result["CLAUDE_CONFIG_DIR"] = mirrorRoots.joined(separator: ",")
        return result
    }

    static func normalize(_ data: Data) throws -> Data {
        guard data.range(of: Data("\"iterations\"".utf8)) != nil,
              data.range(of: Data("null".utf8)) != nil else { return data }
        var output = Data()
        output.reserveCapacity(data.count)
        let lines = data.split(separator: 10, omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if index > 0 { output.append(10) }
            guard line.range(of: Data("\"iterations\"".utf8)) != nil,
                  line.range(of: Data("null".utf8)) != nil,
                  var entry = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  var message = entry["message"] as? [String: Any],
                  var usage = message["usage"] as? [String: Any],
                  var iterations = usage["iterations"] as? [[String: Any]] else {
                output.append(contentsOf: line)
                continue
            }
            var changed = false
            for position in iterations.indices where iterations[position]["model"] is NSNull {
                // An absent optional model has the same meaning as null. Preserve
                // named advisor models and all token counters for ccusage's dedup.
                iterations[position].removeValue(forKey: "model")
                changed = true
            }
            if changed {
                usage["iterations"] = iterations
                message["usage"] = usage
                entry["message"] = message
                output.append(try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]))
            } else {
                output.append(contentsOf: line)
            }
        }
        return output
    }
}
