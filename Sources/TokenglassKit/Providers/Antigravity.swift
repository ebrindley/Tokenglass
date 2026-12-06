import Foundation
import SQLite3

/// Antigravity quota from `agy usage --json`, which asks Google with the CLI's own sign-in.
/// The plan name is not in that answer; it comes from the user status Antigravity caches.
public struct AntigravityProvider: UsageProvider {
    public let id = ProviderID.antigravity
    let home: URL
    let timeout: TimeInterval

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: TimeInterval = 30) {
        self.home = home
        self.timeout = timeout
    }

    static let signInFix = "Run agy to sign in"

    public func isAvailable() -> Bool { executable() != nil }

    func executable() -> URL? {
        CodexLocator.searchDirectories(home: home)
            .map { $0.appendingPathComponent("agy") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        guard let agy = executable() else { throw .notInstalled }
        let plan = AntigravityPlan.cachedPlanName(home: home)
        // --log-file keeps each refresh from leaving a new log file behind.
        guard let result = await ProcessRunner.runAsync(
            executable: agy, arguments: ["--log-file", "/dev/null", "usage", "--json"],
            environment: CodexLocator.environment(home: home), timeout: timeout
        ) else { throw .failed("Could not start agy") }
        do {
            return try AntigravityDecoder.observation(usageJSON: result.output, planName: plan, now: Date())
        } catch let error as ProviderError {
            throw error
        } catch {
            throw result.status == 0 ? .failed("Unexpected agy response") : .failed("agy did not answer")
        }
    }
}

public enum AntigravityDecoder {
    public static func observation(usageJSON: Data, planName: String?, now: Date) throws -> UsageReading {
        guard let root = try JSONSerialization.jsonObject(with: usageJSON) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        if (root["status"] as? String) != "SUCCESS" {
            let text = ((root["error"] as? String) ?? (root["response"] as? String) ?? "").lowercased()
            if text.contains("log in") || text.contains("logged in") || text.contains("sign in") {
                throw ProviderError.signedOut(fix: AntigravityProvider.signInFix)
            }
            throw ProviderError.failed("agy could not read usage")
        }
        let data = (root["command"] as? [String: Any])?["data"] as? [String: Any]
        let groups = data?["groups"] as? [[String: Any]] ?? []
        // Reset times arrive in UTC; the card converts them to the user's time zone.
        let iso = ISO8601DateFormatter()
        var windows: [UsageWindow] = []
        for group in groups {
            let groupLabel = shortGroupName(group["name"] as? String ?? "")
            var buckets: [UsageWindow] = []
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let fraction = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
                let window = (bucket["window"] as? String) == "5h" ? "5-hour" : "Weekly"
                // An unused group reports the epoch as its reset time.
                let reset = (bucket["reset_time"] as? String).flatMap(iso.date(from:)).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                buckets.append(UsageWindow(
                    id: bucket["id"] as? String ?? "\(groupLabel)-\(window)",
                    label: window, remaining: fraction, resetsAt: reset, limitReached: fraction <= 0
                ))
            }
            windows += arrange(buckets, group: groupLabel)
        }
        if windows.isEmpty { throw ProviderError.signedOut(fix: AntigravityProvider.signInFix) }
        return UsageReading(provider: .antigravity, planName: planName, observedAt: now, windows: windows)
    }

    /// The bucket that blocks first gets the group's bar; the other goes under More.
    /// Least left wins. The weekly limit wins ties and always wins once it is empty, because an
    /// empty weekly limit keeps the group blocked even after the 5-hour limit refreshes.
    static func arrange(_ buckets: [UsageWindow], group: String) -> [UsageWindow] {
        guard !buckets.isEmpty else { return [] }
        let isWeekly: (UsageWindow) -> Bool = { $0.label == "Weekly" }
        let binding = buckets.first { isWeekly($0) && $0.limitReached }
            ?? buckets.min { a, b in
                let left = (a.remaining ?? 1, isWeekly(a) ? 0 : 1)
                let right = (b.remaining ?? 1, isWeekly(b) ? 0 : 1)
                return left < right
            }!
        let unused = buckets.allSatisfy { $0.resetsAt == nil && ($0.remaining ?? 1) >= 1 }
        let name = group.isEmpty ? "Usage" : group
        var bar = binding
        bar.label = unused ? name : "\(name), \(binding.label.lowercased())"
        bar.note = unused ? "not used yet" : nil
        var result = [bar]
        for other in buckets where other.id != binding.id {
            var line = other
            line.label = "\(name), \(other.label.lowercased())"
            line.display = .more
            result.append(line)
        }
        return result
    }

    /// "Gemini Models" -> "Gemini", "Claude and GPT models" -> "Claude & GPT".
    static func shortGroupName(_ name: String) -> String {
        name.replacingOccurrences(of: #"\s+[Mm]odels$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: " and ", with: " & ")
    }
}

/// The plan ("Google AI Pro") from the user status Antigravity stores in its settings database.
public enum AntigravityPlan {
    static let stateKey = "antigravityUnifiedStateSync.userStatus"

    static func cachedPlanName(home: URL) -> String? {
        let support = home.appendingPathComponent("Library/Application Support")
        let candidates = ["Antigravity IDE", "Antigravity"].map {
            support.appendingPathComponent($0).appendingPathComponent("User/globalStorage/state.vscdb")
        }
        let fm = FileManager.default
        let newestFirst = candidates
            .filter { fm.fileExists(atPath: $0.path) }
            .sorted { modified($0) > modified($1) }
        for database in newestFirst {
            if let value = readValue(database: database), let name = planName(stateValue: value) { return name }
        }
        return nil
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    static func readValue(database: URL) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM ItemTable WHERE key = ?", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, stateKey, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    /// The value is base64 protobuf: field 1 { field 2 { field 1: base64 user status } }.
    /// In the user status, field 36 is the tier: { 1: id, 2: name }.
    public static func planName(stateValue: String) -> String? {
        guard let outer = Data(base64Encoded: padded(stateValue)),
              let entry = Protobuf.firstBytes(outer, field: 1),
              let value = Protobuf.firstBytes(entry, field: 2),
              let encoded = Protobuf.firstBytes(value, field: 1),
              let encodedText = String(data: encoded, encoding: .utf8),
              let status = Data(base64Encoded: padded(encodedText)),
              let tier = Protobuf.firstBytes(status, field: 36),
              let nameBytes = Protobuf.firstBytes(tier, field: 2),
              let name = String(data: nameBytes, encoding: .utf8), !name.isEmpty else { return nil }
        return name
    }

    private static func padded(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed + String(repeating: "=", count: (4 - trimmed.count % 4) % 4)
    }
}

/// Just enough protobuf to pull a length-delimited field out of a message.
enum Protobuf {
    static func firstBytes(_ data: Data, field wanted: Int) -> Data? {
        let bytes = [UInt8](data)
        var i = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0, shift: UInt64 = 0
            while i < bytes.count, shift < 64 {
                let byte = bytes[i]; i += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return result }
                shift += 7
            }
            return nil
        }
        while i < bytes.count {
            guard let key = varint() else { return nil }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0: guard varint() != nil else { return nil }
            case 1: i += 8
            case 5: i += 4
            case 2:
                guard let length = varint(), i + Int(length) <= bytes.count else { return nil }
                if field == wanted { return Data(bytes[i..<(i + Int(length))]) }
                i += Int(length)
            default: return nil
            }
        }
        return nil
    }
}
