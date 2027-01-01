import Foundation
import SQLite3

/// Antigravity quota from `agy usage --json`, which asks Google with the CLI's own sign-in.
/// The plan name is not in that answer; it comes from the user status Antigravity caches.
public struct AntigravityProvider: UsageProvider {
    static let descriptor = ProviderDescriptor(
        id: .antigravity, displayName: "Antigravity", aliases: ["agy"],
        signInCommand: "agy", desktopBundleIDs: ["com.google.antigravity", "com.google.antigravity-ide"],
        downloadURL: URL(string: "https://antigravity.google/download")!,
        commandLineSetupURL: URL(string: "https://antigravity.google/docs/cli")!,
        downloadLinkTitle: nil,
        logoName: "logo-gemini", colorLogoName: "logo-gemini-color", tint: 0x447EF2,
        primaryBar: .init(0x75A661, contrastLight: 0x5E9149, contrastDark: 0x8CC277),
        secondaryBar: .init(0xA8CC99, contrastLight: 0x76A85F, contrastDark: 0xC4E0B8),
        makeProvider: { AntigravityProvider() }
    )

    public var id: ProviderID { Self.descriptor.id }
    let home: URL
    let timeout: TimeInterval
    let apps: DesktopApps

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: TimeInterval = 30,
                apps: DesktopApps = .system) {
        self.home = home
        self.timeout = timeout
        self.apps = apps
    }

    public func isAvailable() -> Bool { executable() != nil }
    public func hasDesktopApp() -> Bool { apps.isPresent(id) }

    func executable() -> URL? { CommandLineTool.find("agy", home: home) }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        guard let agy = executable() else { throw .notInstalled }
        let plan = AntigravityPlan.cachedPlanName(home: home)
        // --log-file keeps each refresh from leaving a new log file behind.
        guard let result = await ProcessRunner.runAsync(
            executable: agy, arguments: ["--log-file", "/dev/null", "usage", "--json"],
            environment: CommandLineTool.environment(home: home), timeout: timeout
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
                throw ProviderError.signedOut(for: .antigravity)
            }
            throw ProviderError.failed("agy could not read usage")
        }
        let data = (root["command"] as? [String: Any])?["data"] as? [String: Any]
        let groups = data?["groups"] as? [[String: Any]] ?? []
        // Reset times arrive in UTC; the card converts them to the user's time zone.
        let iso = ISO8601DateFormatter()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var windows: [UsageWindow] = []
        for group in groups {
            let groupLabel = group["name"] as? String ?? ""
            var buckets: [UsageWindow] = []
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let fraction = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
                let window = (bucket["window"] as? String) == "5h" ? "5h limit" : "Weekly limit"
                // An unused 5-hour limit has not started: its reset time is always five hours from
                // now. The epoch stands for no reset time.
                let unstarted = window == "5h limit" && fraction == 1
                let reset = (bucket["reset_time"] as? String)
                    .flatMap { precise.date(from: $0) ?? iso.date(from: $0) }
                    .flatMap { $0.timeIntervalSince1970 > 0 && !unstarted ? $0 : nil }
                buckets.append(UsageWindow(
                    id: bucket["id"] as? String ?? "\(groupLabel)-\(window)",
                    label: window, remaining: fraction, resetsAt: reset, limitReached: fraction <= 0
                ))
            }
            windows += arrange(buckets, group: groupLabel)
        }
        // agy says so in words when it is signed out, so a successful answer without limits is not that.
        if windows.isEmpty { throw ProviderError.failed("Unexpected agy response") }
        return UsageReading(provider: .antigravity, planName: planName, observedAt: now, windows: windows)
    }

    /// The weekly limit is the group's bar, named as agy names the group ("Gemini Models"); the
    /// 5-hour limit is a line under it. Both still count for status.
    static func arrange(_ buckets: [UsageWindow], group: String) -> [UsageWindow] {
        guard var bar = buckets.first(where: { $0.label == "Weekly limit" }) ?? buckets.first else { return [] }
        if !group.isEmpty { bar.label = group }
        var result = [bar]
        for other in buckets where other.id != bar.id {
            var line = other
            line.display = .companion(of: bar.id)
            result.append(line)
        }
        return result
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
                // Compared as UInt64: a corrupt length past Int.max would trap in Int(_:).
                guard let length = varint(), length <= UInt64(bytes.count - i) else { return nil }
                if field == wanted { return Data(bytes[i..<(i + Int(length))]) }
                i += Int(length)
            default: return nil
            }
        }
        return nil
    }
}
