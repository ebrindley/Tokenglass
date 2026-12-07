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

    @Test func dashboardCallsIdentifyAsTheCLIUsageScreen() async throws {
        CursorStub.reset(status: 200)
        _ = try await provider.call("aiserver.v1.DashboardService/GetCurrentPeriodUsage", token: "placeholder")
        _ = try await provider.call("aiserver.v1.DashboardService/GetPlanInfo", token: "placeholder")
        let requests = CursorStub.requests
        #expect(requests.count == 2)
        for request in requests {
            for (field, value) in CursorProvider.dashboardHeaders {
                #expect(request.value(forHTTPHeaderField: field) == value)
            }
            #expect(request.value(forHTTPHeaderField: "x-cursor-team-id") == nil)
            let id = try #require(request.value(forHTTPHeaderField: "x-request-id"))
            #expect(UUID(uuidString: id) != nil && id == id.lowercased())
        }
        #expect(requests[0].value(forHTTPHeaderField: "x-request-id") != requests[1].value(forHTTPHeaderField: "x-request-id"))
    }

    @Test func keyExchangeKeepsItsOwnIdentity() async throws {
        CursorStub.reset(status: 200)
        _ = try await provider.exchange(apiKey: "placeholder")
        let request = try #require(CursorStub.requests.first)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == nil)
        for field in CursorProvider.dashboardHeaders.keys where field != "User-Agent" {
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
