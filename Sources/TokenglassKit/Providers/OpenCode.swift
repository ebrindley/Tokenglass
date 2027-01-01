import Foundation
import SQLite3

/// OpenCode Go usage from opencode.ai. Sign-in comes from the OpenCode Console sign-in that the
/// OpenCode CLI keeps in its database, opened read-only; Tokenglass never runs `opencode`, never
/// renews the sign-in and never writes OpenCode's files. The request is the one OpenCode makes
/// for its own usage view, with the same headers.
public struct OpenCodeProvider: UsageProvider {
    static let descriptor = ProviderDescriptor(
        id: .openCode, displayName: "OpenCode", aliases: [],
        signInCommand: "opencode auth login", desktopBundleIDs: ["ai.opencode.desktop"],
        downloadURL: URL(string: "https://opencode.ai/download")!,
        commandLineSetupURL: URL(string: "https://opencode.ai/docs/")!,
        downloadLinkTitle: nil,
        renewalHint: "Open OpenCode to renew its sign-in", homePageURL: URL(string: "https://opencode.ai/console/")!,
        headerTooltip: "Open OpenCode Console",
        logoName: "logo-opencode", colorLogoName: nil, tint: nil,
        primaryBar: .init(0x3B5CF6, dark: 0x4F8BFF, contrastLight: 0x2C48D8, contrastDark: 0x7BA2FF),
        secondaryBar: .init(0x8FA8FF, dark: 0x7BA2FF, contrastLight: 0x5F7DEB, contrastDark: 0xA8BCFF),
        makeProvider: { OpenCodeProvider() }
    )

    public var id: ProviderID { Self.descriptor.id }
    let home: URL
    let environment: [String: String]
    let session: URLSession
    let apps: DesktopApps
    let clock: @Sendable () -> Date

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                session: URLSession = ProviderHTTP.defaultSession, apps: DesktopApps = .system,
                clock: @escaping @Sendable () -> Date = Date.init) {
        self.home = home
        self.environment = environment
        self.session = session
        self.apps = apps
        self.clock = clock
    }

    static let origin = URL(string: "https://opencode.ai")!
    static let changedStorage = "OpenCode's sign-in storage changed; update Tokenglass"
    static let oldOpenCode = "Update OpenCode to show Go usage"
    static let changedResponse = "OpenCode's usage response changed; update Tokenglass"
    static let noGo = "No OpenCode Go plan on this account"

    /// What OpenCode 2.4.5 sends on its own Go usage request, apart from the sign-in, the
    /// workspace and the per-request trace IDs. Its User-Agent is
    /// `opencode/<channel>/<version>/<client>`; the version follows the installed OpenCode.
    static let fallbackVersion = "2.4.5"
    static func userAgent(version: String) -> String { "opencode/latest/\(version)/cli" }

    public func isAvailable() -> Bool { executable() != nil }
    public func hasDesktopApp() -> Bool { apps.isPresent(id) }

    /// `opencode` in the usual places, or where OpenCode's own installer puts it.
    func executable() -> URL? {
        if let found = CommandLineTool.find("opencode", home: home) { return found }
        let installer = home.appendingPathComponent(".opencode/bin/opencode")
        return FileManager.default.isExecutableFile(atPath: installer.path) ? installer : nil
    }

    /// The installed OpenCode's version, from the package it was installed from. Read as a
    /// file; `opencode` is never run.
    func installedVersion() -> String {
        guard let executable = executable() else { return Self.fallbackVersion }
        var directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<3 {
            let manifest = directory.appendingPathComponent("package.json")
            if let data = try? Data(contentsOf: manifest),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let name = root["name"] as? String, name.contains("opencode"),
               let version = root["version"] as? String, OpenCodeDecoder.isVersion(version) {
                return version
            }
            directory = directory.deletingLastPathComponent()
        }
        return Self.fallbackVersion
    }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        let credential = try OpenCodeCredential.read(database: OpenCodeCredential.databaseURL(home: home, environment: environment),
                                                     now: clock())
        let data = try await send(request(credential: credential, version: installedVersion()))
        do {
            return try OpenCodeDecoder.observation(usageJSON: data, now: clock())
        } catch {
            throw .unsupported(Self.changedResponse)
        }
    }

    func request(credential: OpenCodeCredential, version: String) -> URLRequest {
        var request = URLRequest(url: Self.origin.appendingPathComponent("zen/go/v1/usage"))
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.workspaceID, forHTTPHeaderField: "x-opencode-org-id")
        request.setValue(Self.userAgent(version: version), forHTTPHeaderField: "User-Agent")
        // OpenCode traces every outgoing request; these carry only random IDs.
        let trace = OpenCodeDecoder.randomHex(bytes: 16), span = OpenCodeDecoder.randomHex(bytes: 8)
        request.setValue("00-\(trace)-\(span)-01", forHTTPHeaderField: "traceparent")
        request.setValue("\(trace)-\(span)-1-\(OpenCodeDecoder.randomHex(bytes: 8))", forHTTPHeaderField: "b3")
        return request
    }

    func send(_ request: URLRequest) async throws(ProviderError) -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw .failed("Could not reach OpenCode")
        }
        let http = response as? HTTPURLResponse
        switch http?.statusCode ?? 0 {
        case 200: return data
        case 401: throw .signedOut(for: .openCode)
        // Go refuses a member or workspace that no Go plan covers.
        case 403: throw .failed(Self.noGo)
        case 429: throw .rateLimited(retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        case let status: throw .failed("OpenCode returned \(status)")
        }
    }
}

/// The OpenCode Console sign-in, as OpenCode itself chooses it for usage requests.
struct OpenCodeCredential: Sendable, Equatable {
    var token: String
    var workspaceID: String

    /// Within this margin of expiry OpenCode renews the sign-in itself; Tokenglass leaves it alone.
    static let renewalMargin: TimeInterval = 300

    /// OpenCode's database: `OPENCODE_DB` when set (relative to OpenCode's data folder), else
    /// `opencode.db` in `$XDG_DATA_HOME/opencode` or `~/.local/share/opencode`.
    static func databaseURL(home: URL, environment: [String: String]) -> URL {
        var data = home.appendingPathComponent(".local/share")
        if let xdg = environment["XDG_DATA_HOME"], xdg.hasPrefix("/") { data = URL(fileURLWithPath: xdg) }
        let folder = data.appendingPathComponent("opencode")
        if let custom = environment["OPENCODE_DB"], !custom.isEmpty {
            return custom.hasPrefix("/") ? URL(fileURLWithPath: custom) : folder.appendingPathComponent(custom)
        }
        return folder.appendingPathComponent("opencode.db")
    }

    static func read(database: URL, now: Date) throws(ProviderError) -> OpenCodeCredential {
        guard FileManager.default.fileExists(atPath: database.path) else {
            if hasLegacySignIn(beside: database) { throw .unsupported(OpenCodeProvider.oldOpenCode) }
            throw .signedOut(for: .openCode)
        }
        let row = try activeRow(database: database)
        guard let row else { throw .signedOut(for: .openCode) }
        return try parse(value: row, now: now)
    }

    /// OpenCode 1.x kept sign-ins in auth.json, without the workspace a usage request needs.
    private static func hasLegacySignIn(beside database: URL) -> Bool {
        FileManager.default.fileExists(atPath: database.deletingLastPathComponent().appendingPathComponent("auth.json").path)
    }

    /// The `opencode` credential OpenCode uses: the active one, else the newest.
    static func activeRow(database: URL) throws(ProviderError) -> Data? {
        var db: OpaquePointer?
        let uri = "file:" + (database.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? database.path) + "?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw .failed("Could not read OpenCode's sign-in")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        var statement: OpaquePointer?
        let sql = """
            SELECT value FROM credential WHERE integration_id = 'opencode'
            ORDER BY active DESC, time_created DESC, id DESC LIMIT 1
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            // Some 1.x versions have a database too, but without the table that holds sign-ins in 2.x.
            let hasTable = sqlite3_table_column_metadata(db, nil, "credential", nil, nil, nil, nil, nil, nil) == SQLITE_OK
            throw .unsupported(!hasTable && hasLegacySignIn(beside: database) ? OpenCodeProvider.oldOpenCode : OpenCodeProvider.changedStorage)
        }
        defer { sqlite3_finalize(statement) }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            guard let bytes = sqlite3_column_blob(statement, 0) else { throw .unsupported(OpenCodeProvider.changedStorage) }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        case SQLITE_DONE:
            return nil
        default:
            throw .failed("Could not read OpenCode's sign-in")
        }
    }

    /// Only a sign-in to opencode.ai is used, so it never goes to another host. Credentials
    /// saved before August 2026 name the retired console.opencode.ai, which OpenCode maps to
    /// opencode.ai.
    static func parse(value: Data, now: Date) throws(ProviderError) -> OpenCodeCredential {
        guard let root = try? JSONSerialization.jsonObject(with: value) as? [String: Any],
              let type = root["type"] as? String else { throw .unsupported(OpenCodeProvider.changedStorage) }
        let metadata = root["metadata"] as? [String: Any] ?? [:]
        let token: String
        switch type {
        case "oauth":
            guard let access = root["access"] as? String, !access.isEmpty,
                  let expires = (root["expires"] as? NSNumber)?.doubleValue else { throw .unsupported(OpenCodeProvider.changedStorage) }
            if expires != 0, Date(timeIntervalSince1970: expires / 1000) <= now.addingTimeInterval(renewalMargin) {
                throw .signedOut(for: .openCode, expired: true)
            }
            token = access
        case "key":
            guard let key = root["key"] as? String, !key.isEmpty else { throw .unsupported(OpenCodeProvider.changedStorage) }
            token = key
        default:
            // A connection OpenCode resolves elsewhere has no workspace to read usage for.
            throw .signedOut(for: .openCode)
        }
        guard let workspace = metadata["orgID"] as? String, !workspace.isEmpty else { throw .signedOut(for: .openCode) }
        if let server = metadata["server"] as? String {
            guard let host = URL(string: server)?.host, ["opencode.ai", "console.opencode.ai"].contains(host),
                  server.hasPrefix("https://") else {
                throw .failed("OpenCode is signed in to a server other than opencode.ai")
            }
        }
        return OpenCodeCredential(token: token, workspaceID: workspace)
    }
}

public enum OpenCodeDecoder {
    /// The plan line. The usage answers only for Go, Go Plus and Go Teams, and does not say which.
    public static let planName = "OpenCode Go"

    /// The weekly limit is the bar, as on the other cards; the 5-hour and monthly limits are lines
    /// under it and still count for status.
    static let windows: [(key: String, id: String, label: String)] = [
        ("weekly", "weekly", "Weekly limit"), ("rolling", "rolling", "5h limit"), ("monthly", "monthly", "Monthly limit"),
    ]

    /// `{"usage":{"rolling":…,"weekly":…,"monthly":…}}`, each `{status, percent, resetsAt}` with
    /// percent used and an ISO 8601 reset. A full allowance is not a block: Extra Usage can carry
    /// on with Console credits, so it is shown the way Cursor's full included usage is.
    public static func observation(usageJSON: Data, now: Date) throws -> UsageReading {
        guard let root = try JSONSerialization.jsonObject(with: usageJSON) as? [String: Any],
              let usage = root["usage"] as? [String: Any] else { throw CocoaError(.coderReadCorrupt) }
        let result = try windows.map { window -> UsageWindow in
            guard let meter = usage[window.key] as? [String: Any],
                  let used = (meter["percent"] as? NSNumber)?.doubleValue,
                  let status = meter["status"] as? String, ["ok", "rate-limited"].contains(status),
                  let resetText = meter["resetsAt"] as? String, let reset = date(resetText) else {
                throw CocoaError(.coderReadCorrupt)
            }
            let full = status == "rate-limited" || used >= 100
            // Before the 5-hour window starts, its reset is "five hours from now" and moves with the
            // clock; once a request starts it, the reset stays put. The percent is whole, so a
            // started window can still read 0%. The margin allows for clock skew.
            let unstarted = window.key == "rolling" && !full && used == 0 && reset.timeIntervalSince(now) > 5 * 3_600 - 120
            let shownReset = unstarted ? nil : reset
            return .includedUsage(id: window.id, label: window.label, usedPercent: full ? max(used, 100) : used,
                                  resetsAt: shownReset, display: window.key == "weekly" ? .bar : .companion(of: "weekly"))
        }
        return UsageReading(provider: .openCode, planName: planName, observedAt: now, windows: result)
    }

    static func date(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    static func isVersion(_ text: String) -> Bool {
        text.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil
    }

    static func randomHex(bytes count: Int) -> String {
        (0..<count).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}
