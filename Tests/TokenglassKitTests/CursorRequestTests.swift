import Foundation
import Testing
@testable import TokenglassKit

/// Answers every request with a fixed status and records the requests it saw.
final class CursorStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data(#"{"accessToken":"placeholder"}"#.utf8)
    nonisolated(unsafe) static var seen: [URLRequest] = []
    static let lock = NSLock()

    static func reset(status: Int) {
        lock.withLock { self.status = status; seen = [] }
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

@Suite(.serialized) struct CursorRequestTests {
    let provider: CursorProvider = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CursorStub.self]
        return CursorProvider(home: FileManager.default.temporaryDirectory, session: URLSession(configuration: configuration), apps: .none)
    }()

    /// The headers the Cursor CLI (2026.12.04-3564be9) sends on its `/usage` dashboard calls,
    /// written out by hand. They are pinned independently of `CursorProvider.dashboardHeaders`
    /// on purpose: the dictionary is the code under test and must not supply its own expected
    /// values. A deliberate Cursor identity change updates this list and the dictionary
    /// together, in one diff; never repair a failure here by copying values back from it.
    static let expectedDashboardIdentityHeaders: [(String, String)] = [
        ("User-Agent", "connect-es/1.6.1"),
        ("Connect-Timeout-Ms", "10000"),
        ("x-cursor-client-type", "cli"),
        ("x-cursor-client-version", "extension-unknown"),
        ("x-cursor-client-app", "cli"),
        ("x-cursor-app-domain", "agent"),
        ("x-ghost-mode", "true"),
    ]

    @Test func dashboardCallsIdentifyAsTheCLIUsageScreen() async throws {
        CursorStub.reset(status: 200)
        _ = try await provider.call("aiserver.v1.DashboardService/GetCurrentPeriodUsage", token: "placeholder")
        _ = try await provider.call("aiserver.v1.DashboardService/GetPlanInfo", token: "placeholder")
        _ = try await provider.call("aiserver.v1.DashboardService/GetAggregatedUsageEvents", token: "placeholder",
                                    body: #"{"teamId":-1,"startDate":"1794468277000","endDate":"1797060277000"}"#)
        let requests = CursorStub.requests
        #expect(requests.count == 3)
        var requestIDs: Set<String> = []
        for request in requests {
            let endpoint = request.url?.lastPathComponent ?? ""
            for (field, value) in Self.expectedDashboardIdentityHeaders {
                #expect(request.value(forHTTPHeaderField: field) == value, "\(field) on \(endpoint)")
            }
            #expect(request.value(forHTTPHeaderField: "Connect-Protocol-Version") == "1", "protocol version on \(endpoint)")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json", "content type on \(endpoint)")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer placeholder", "authorization on \(endpoint)")
            #expect(request.value(forHTTPHeaderField: "x-cursor-team-id") == nil, "team id on \(endpoint)")
            // The identity set is exact, not just present: a header added to the dictionary
            // shows up here as an extra name, a removed one as a missing name. Names compare
            // case-insensitively, the way HTTP interprets field names. Content-Length is
            // Foundation's, derived from the body, so it is not part of the identity.
            let sent = Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
                .subtracting(["authorization", "content-type", "connect-protocol-version", "x-request-id", "content-length"])
            let pinned = Set(Self.expectedDashboardIdentityHeaders.map { $0.0.lowercased() })
            #expect(sent == pinned, "identity set on \(endpoint): extra \(sent.subtracting(pinned).sorted()), missing \(pinned.subtracting(sent).sorted())")
            let id = try #require(request.value(forHTTPHeaderField: "x-request-id"), "request id on \(endpoint)")
            #expect(UUID(uuidString: id) != nil && id == id.lowercased(), "request id format on \(endpoint)")
            requestIDs.insert(id)
        }
        #expect(requestIDs.count == requests.count)
    }

    @Test func manualRefreshDropsBothAccountCaches() async {
        let now = Date()
        await provider.tokens.store("placeholder", expiresAt: now.addingTimeInterval(3600))
        await provider.plans.store("old", for: "cycle")
        await provider.forgetCachedDetails()
        #expect(await provider.tokens.valid(now: now) == nil)
        #expect(await provider.plans.name(for: "cycle") == nil)
    }

    @Test func keyExchangeKeepsItsOwnIdentity() async throws {
        CursorStub.reset(status: 200)
        _ = try await provider.exchange(apiKey: "placeholder")
        let request = try #require(CursorStub.requests.first)
        // The exchange signs in with only the credential and the format. The identity names
        // checked here are the pinned literals, not the production dictionary's current keys.
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer placeholder")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        // The exchange carries exactly the credential and the format: any other header,
        // identity or not, fails here. Content-Length is Foundation's, derived from the body.
        let exchangeFields = Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
            .subtracting(["content-length"])
        #expect(exchangeFields == ["authorization", "content-type"], "exchange headers: \(exchangeFields.sorted())")
        for (field, _) in Self.expectedDashboardIdentityHeaders {
            #expect(request.value(forHTTPHeaderField: field) == nil)
        }
        #expect(request.value(forHTTPHeaderField: "x-request-id") == nil)
    }

    @Test func refusedDashboardCallIsNotASignOut() async {
        CursorStub.reset(status: 403)
        await #expect(throws: ProviderError.failed("Cursor refused the request")) {
            _ = try await provider.call("aiserver.v1.DashboardService/GetCurrentPeriodUsage", token: "placeholder")
        }
        CursorStub.reset(status: 401)
        await #expect(throws: ProviderError.signedOut(for: .cursor)) {
            _ = try await provider.call("aiserver.v1.DashboardService/GetCurrentPeriodUsage", token: "placeholder")
        }
    }

    @Test func refusedKeyExchangeIsStillASignOut() async {
        CursorStub.reset(status: 403)
        await #expect(throws: ProviderError.signedOut(for: .cursor)) {
            _ = try await provider.exchange(apiKey: "placeholder")
        }
    }
}
