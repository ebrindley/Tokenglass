import Foundation
import SQLite3
import Testing
@testable import TokenglassKit

/// Answers every request with a fixed status and body and records the requests it saw.
final class OpenCodeStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var seen: [URLRequest] = []
    static let lock = NSLock()

    static func reset(status: Int, body: Data = OpenCodeTests.sample) {
        lock.withLock { self.status = status; self.body = body; seen = [] }
    }

    static var requests: [URLRequest] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body) = Self.lock.withLock { Self.seen.append(request); return (Self.status, Self.body) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct OpenCodeTests {
    /// The example response in OpenCode's Go docs (opencode.ai/docs/go, "Usage").
    static let sample = Data("""
        {"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},
        "weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00.000Z"},
        "monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}}}
        """.utf8)

    static let now = Date(timeIntervalSince1970: 1_795_000_000)
    static let day: Double = 86_400_000

    // MARK: Decoder

    @Test func decodesTheThreeMeters() throws {
        // Two hours before the sample's 5-hour reset, so that window is running.
        let fiveHourReset = ISO8601DateFormatter().date(from: "2026-11-21T15:00:00Z")!
        let reading = try OpenCodeDecoder.observation(usageJSON: Self.sample, now: fiveHourReset.addingTimeInterval(-7_200))
        #expect(reading.provider == .openCode)
        #expect(reading.planName == "OpenCode Go")
        #expect(reading.windows.map(\.label) == ["Weekly limit", "5h limit", "Monthly limit"])
        #expect(reading.windows.map(\.display) == [.bar, .companion(of: "weekly"), .companion(of: "weekly")])
        #expect(reading.windows.map { $0.remaining.map { ((1 - $0) * 100).rounded() } } == [100, 30, 50])
        #expect(reading.windows[1].resetsAt == fiveHourReset)
        #expect(!reading.blocked)
    }

    @Test func aFullAllowanceIsUsedUpNotBlocked() throws {
        let weekly = try OpenCodeDecoder.observation(usageJSON: Self.sample, now: Self.now).windows[0]
        #expect(weekly.remaining == 0)
        #expect(!weekly.limitReached)
        #expect(weekly.includedUsageExhausted)
        #expect(weekly.detail == ["Included usage used up"])
    }

    @Test func onlyAStartedFiveHourWindowHasACountdown() throws {
        func windows(fiveHourResetIn seconds: TimeInterval, used: Int = 0) throws -> [UsageWindow] {
            let stamp = { ISO8601DateFormatter().string(from: Self.now.addingTimeInterval($0)) }
            let json = Data("""
                {"usage":{"rolling":{"status":"ok","percent":\(used),"resetsAt":"\(stamp(seconds))"},
                "weekly":{"status":"ok","percent":0,"resetsAt":"\(stamp(5 * 86_400))"},
                "monthly":{"status":"ok","percent":0,"resetsAt":"\(stamp(20 * 86_400))"}}}
                """.utf8)
            return try OpenCodeDecoder.observation(usageJSON: json, now: Self.now).windows
        }
        #expect(try windows(fiveHourResetIn: 17940, used: 5)[1].resetsAt == Self.now.addingTimeInterval(17940))
        let unstarted = try windows(fiveHourResetIn: 5 * 3_600)
        #expect(unstarted[1].resetsAt == nil)
        #expect(unstarted[0].resetsAt != nil && unstarted[2].resetsAt != nil)
        // A small request rounds to 0% but starts the window.
        #expect(try windows(fiveHourResetIn: 4 * 3_600 + 57 * 60)[1].resetsAt == Self.now.addingTimeInterval(4 * 3_600 + 57 * 60))
    }

    @Test func aChangedResponseIsRefused() {
        for body in [#"{}"#, #"{"usage":{"rolling":{"status":"ok","percent":1,"resetsAt":"2026-11-21T15:00:00Z"}}}"#,
                     #"{"usage":{"rolling":{"status":"paused","percent":1,"resetsAt":"x"},"weekly":{},"monthly":{}}}"#] {
            #expect(throws: (any Error).self) { try OpenCodeDecoder.observation(usageJSON: Data(body.utf8), now: Self.now) }
        }
    }

    // MARK: Sign-in

    func database(_ rows: [(value: String, active: Int?, created: Int)], integration: String = "opencode") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var sql = """
            CREATE TABLE credential (id text PRIMARY KEY, integration_id text, label text NOT NULL, value text NOT NULL,
            connector_id text, method_id text, active integer, time_created integer NOT NULL, time_updated integer NOT NULL);
            """
        for (index, row) in rows.enumerated() {
            let value = row.value.replacingOccurrences(of: "'", with: "''")
            sql += "INSERT INTO credential VALUES ('cred_\(index)', '\(integration)', 'Test', '\(value)', NULL, NULL, "
                + "\(row.active.map(String.init) ?? "NULL"), \(row.created), \(row.created));"
        }
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        return url
    }

    func oauth(access: String = "placeholder", expiresIn days: Double = 20, orgID: String? = "wrk_placeholder",
               server: String? = "https://opencode.ai/console") -> String {
        var metadata: [String: Any] = [:]
        if let orgID { metadata["orgID"] = orgID }
        if let server { metadata["server"] = server }
        let value: [String: Any] = ["type": "oauth", "methodID": "device", "refresh": "placeholder", "access": access,
                                    "expires": Self.now.timeIntervalSince1970 * 1000 + days * Self.day, "metadata": metadata]
        return String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    @Test func readsTheActiveSignIn() throws {
        let url = try database([(oauth(access: "active"), 1, 1), (oauth(access: "newer"), 0, 2)])
        #expect(try OpenCodeCredential.read(database: url, now: Self.now)
                == OpenCodeCredential(token: "active", workspaceID: "wrk_placeholder"))
    }

    @Test func withoutAnActiveFlagTheNewestWins() throws {
        let url = try database([(oauth(access: "older"), nil, 1), (oauth(access: "newer"), nil, 2)])
        #expect(try OpenCodeCredential.read(database: url, now: Self.now).token == "newer")
    }

    @Test func aSignInNearExpiryIsLeftToOpenCode() throws {
        for days in [-1.0, 4.0 / 1440] {
            let url = try database([(oauth(expiresIn: days), 1, 1)])
            #expect(throws: ProviderError.signedOut(for: .openCode, expired: true)) {
                try OpenCodeCredential.read(database: url, now: Self.now)
            }
        }
    }

    @Test func noUsableSignInIsSignedOut() throws {
        let cases = [try database([]), try database([(oauth(orgID: nil), 1, 1)]),
                     try database([(oauth(), 1, 1)], integration: "opencode-go"),
                     FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString)/opencode.db")]
        for url in cases {
            #expect(throws: ProviderError.signedOut(for: .openCode)) { try OpenCodeCredential.read(database: url, now: Self.now) }
        }
    }

    @Test func aSignInElsewhereIsNeverSent() throws {
        let url = try database([(oauth(server: "https://example.com/console"), 1, 1)])
        #expect(throws: ProviderError.failed("OpenCode is signed in to a server other than opencode.ai")) {
            try OpenCodeCredential.read(database: url, now: Self.now)
        }
        let retired = try database([(oauth(server: "https://console.opencode.ai"), 1, 1)])
        #expect(try OpenCodeCredential.read(database: retired, now: Self.now).workspaceID == "wrk_placeholder")
    }

    @Test func aChangedDatabaseIsRefused() throws {
        let url = try database([])
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        sqlite3_exec(db, "DROP TABLE credential", nil, nil, nil)
        sqlite3_close(db)
        #expect(throws: ProviderError.unsupported(OpenCodeProvider.changedStorage)) {
            try OpenCodeCredential.read(database: url, now: Self.now)
        }
        // With a 1.x sign-in beside it, the missing table means OpenCode itself is old.
        try Data("{}".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("auth.json"))
        #expect(throws: ProviderError.unsupported(OpenCodeProvider.oldOpenCode)) {
            try OpenCodeCredential.read(database: url, now: Self.now)
        }
        // An updated OpenCode can leave auth.json behind, so a table that changed is still a change.
        sqlite3_open(url.path, &db)
        sqlite3_exec(db, "CREATE TABLE credential (id text)", nil, nil, nil)
        sqlite3_close(db)
        #expect(throws: ProviderError.unsupported(OpenCodeProvider.changedStorage)) {
            try OpenCodeCredential.read(database: url, now: Self.now)
        }
    }

    @Test func openCodeOneAsksForAnUpdate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("auth.json"))
        #expect(throws: ProviderError.unsupported(OpenCodeProvider.oldOpenCode)) {
            try OpenCodeCredential.read(database: folder.appendingPathComponent("opencode.db"), now: Self.now)
        }
    }

    @Test func findsTheDatabaseTheWayOpenCodeDoes() {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(OpenCodeCredential.databaseURL(home: home, environment: [:]).path == "/Users/someone/.local/share/opencode/opencode.db")
        #expect(OpenCodeCredential.databaseURL(home: home, environment: ["XDG_DATA_HOME": "/data"]).path == "/data/opencode/opencode.db")
        #expect(OpenCodeCredential.databaseURL(home: home, environment: ["XDG_DATA_HOME": "relative"]).path
                == "/Users/someone/.local/share/opencode/opencode.db")
        #expect(OpenCodeCredential.databaseURL(home: home, environment: ["OPENCODE_DB": "/tmp/x.db"]).path == "/tmp/x.db")
        #expect(OpenCodeCredential.databaseURL(home: home, environment: ["OPENCODE_DB": "other.db"]).path
                == "/Users/someone/.local/share/opencode/other.db")
    }

    // MARK: Request

    var provider: OpenCodeProvider {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OpenCodeStub.self]
        return OpenCodeProvider(home: FileManager.default.temporaryDirectory, environment: [:],
                                session: URLSession(configuration: configuration), apps: .none, clock: { Self.now })
    }

    /// What OpenCode 2.4.5 sent on its own Go usage request, captured from the wire and written
    /// out by hand, so the code under test cannot supply its own expected values.
    @Test func theRequestMatchesOpenCodesOwn() async throws {
        OpenCodeStub.reset(status: 200)
        let credential = OpenCodeCredential(token: "placeholder", workspaceID: "wrk_placeholder")
        _ = try await provider.send(provider.request(credential: credential, version: "2.4.5"))
        let request = try #require(OpenCodeStub.requests.first)
        #expect(request.url?.absoluteString == "https://opencode.ai/zen/go/v1/usage")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer placeholder")
        #expect(request.value(forHTTPHeaderField: "x-opencode-org-id") == "wrk_placeholder")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "opencode/latest/2.4.5/cli")
        let traceparent = try #require(request.value(forHTTPHeaderField: "traceparent"))
        #expect(traceparent.range(of: #"^00-[0-9a-f]{32}-[0-9a-f]{16}-01$"#, options: .regularExpression) != nil)
        let b3 = try #require(request.value(forHTTPHeaderField: "b3"))
        #expect(b3.range(of: #"^[0-9a-f]{32}-[0-9a-f]{16}-1-[0-9a-f]{16}$"#, options: .regularExpression) != nil)
        #expect(b3.hasPrefix(traceparent.split(separator: "-")[1] + "-" + traceparent.split(separator: "-")[2]))
        let sent = Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
        #expect(sent == ["accept", "authorization", "x-opencode-org-id", "user-agent", "traceparent", "b3"])
    }

    @Test func refusalsAreReportedLikeTheOtherCards() async {
        let credential = OpenCodeCredential(token: "placeholder", workspaceID: "wrk_placeholder")
        let cases: [(Int, ProviderError)] = [(401, .signedOut(for: .openCode)), (403, .failed(OpenCodeProvider.noGo)),
                                              (429, .rateLimited(retryAfter: nil)), (500, .failed("OpenCode returned 500"))]
        for (status, error) in cases {
            OpenCodeStub.reset(status: status)
            await #expect(throws: error) { _ = try await provider.send(provider.request(credential: credential, version: "2.4.5")) }
        }
    }
}
