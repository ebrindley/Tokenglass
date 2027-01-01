import Foundation

/// The signed-in Copilot CLI owns authentication. The SDK's account methods do not need a chat session.
public struct CopilotProvider: UsageProvider {
    static let descriptor = ProviderDescriptor(
        id: .copilot, displayName: "GitHub Copilot", aliases: ["github-copilot", "githubcopilot"],
        signInCommand: "copilot login", desktopBundleIDs: [],
        downloadURL: URL(string: "https://github.com/features/copilot/cli")!,
        commandLineSetupURL: URL(string: "https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli/install-copilot-cli")!,
        downloadLinkTitle: "Get Copilot CLI",
        monthlyOnly: true, homePageURL: URL(string: "https://github.com/settings/billing")!,
        headerTooltip: "Open GitHub billing",
        logoName: "logo-copilot", colorLogoName: nil, tint: nil,
        primaryBar: .init(0x8250DF, dark: 0xAB7DF8, contrastLight: 0x6639BA, contrastDark: 0xC4A5FF),
        secondaryBar: .init(0x0969DA, dark: 0x58A6FF, contrastLight: 0x0550AE, contrastDark: 0x79C0FF),
        makeProvider: { CopilotProvider() }
    )

    public var id: ProviderID { Self.descriptor.id }
    let home: URL
    let timeout: Duration

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: Duration = .seconds(20)) {
        self.home = home
        self.timeout = timeout
    }

    public func isAvailable() -> Bool { executable() != nil }

    func executable() -> URL? {
        if let cli = CommandLineTool.find("copilot", home: home) { return Self.nativeBinary(behind: cli) ?? cli }
        // Running gh copilot could download the tool. Only use a copy gh already installed.
        let managed = home.appendingPathComponent(".local/share/gh/copilot/copilot")
        return FileManager.default.isExecutableFile(atPath: managed.path) ? managed : nil
    }

    /// npm's `copilot` is a Node script that only starts a native binary, and Node may be somewhere
    /// Tokenglass does not look. The binary's package is inside the script's own or next to it.
    static func nativeBinary(behind cli: URL) -> URL? {
        let script = cli.resolvingSymlinksInPath()
        guard script.pathExtension == "js" else { return nil }
        #if arch(arm64)
        let binary = "copilot-darwin-arm64/copilot"
        #else
        let binary = "copilot-darwin-x64/copilot"
        #endif
        let package = script.deletingLastPathComponent()
        return [package.appendingPathComponent("node_modules/@github"), package.deletingLastPathComponent()]
            .map { $0.appendingPathComponent(binary) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        guard let cli = executable() else { throw .notInstalled }
        var environment = CommandLineTool.loginEnvironment(home: home)
        environment["GH_PROMPT_DISABLED"] = "1"
        do {
            return try await JSONLineRPC.withProcess(
                executable: cli,
                arguments: ["--headless", "--stdio", "--no-auto-update", "--log-level", "none",
                            "--no-custom-instructions", "--disable-builtin-mcps", "--disable-client-telemetry"],
                environment: environment, currentDirectory: URL(fileURLWithPath: "/"), timeout: timeout
            ) { input, output, deadline in
                var rpc = CopilotRPC(input: input, output: output, deadline: deadline)
                return try await rpc.usage()
            }
        } catch let error as ProviderError {
            throw error
        } catch is DecodingError {
            throw .unsupported("Unexpected Copilot quota format")
        } catch {
            throw .failed("Copilot CLI did not answer")
        }
    }
}

/// Copilot SDK v2 uses Content-Length frames. A single read can contain both a notification and a reply.
private struct CopilotRPC {
    let input: FileHandle
    let output: FileHandle
    let deadline: ContinuousClock.Instant
    var pending = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)

    struct Connection: Decodable { let protocolVersion: Int }
    struct Auth: Decodable { let isAuthenticated: Bool }
    struct Failure: Decodable { let code: Int }
    struct Reply<Value: Decodable>: Decodable {
        let id: Int?
        let method: String?
        let result: Value?
        let error: Failure?
    }

    mutating func usage() async throws -> UsageReading {
        let connection: Connection = try await call("connect", id: 1)
        guard connection.protocolVersion > 0 else { throw ProviderError.unsupported("Update Copilot CLI to read usage") }
        let auth: Auth = try await call("auth.getStatus", id: 2)
        guard auth.isAuthenticated else { throw ProviderError.signedOut(for: .copilot) }
        let report: CopilotQuota = try await call("account.getQuota", id: 3)
        return try report.reading(now: Date())
    }

    private mutating func call<Value: Decodable>(_ method: String, id: Int) async throws -> Value {
        let request = #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{}}"#
        try input.write(contentsOf: Data("Content-Length: \(request.utf8.count)\r\n\r\n\(request)".utf8))
        while true {
            let reply = try JSONDecoder().decode(Reply<Value>.self, from: try await frame())
            guard reply.method == nil, reply.id == id else { continue }
            if let error = reply.error {
                switch error.code {
                case -32601: throw ProviderError.unsupported("Update Copilot CLI to read usage")
                case 401: throw ProviderError.signedOut(for: .copilot, expired: true)
                case 429: throw ProviderError.rateLimited(retryAfter: nil)
                default: throw ProviderError.failed("Copilot could not read usage")
                }
            }
            guard let result = reply.result else { throw ProviderError.failed("Missing Copilot response") }
            return result
        }
    }

    private mutating func receive() async throws {
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let count = read(output.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                pending.append(contentsOf: buffer.prefix(count))
                return
            }
            guard count < 0, errno == EAGAIN || errno == EINTR else { throw JSONLineRPC.RPCError.closedEarly }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw JSONLineRPC.RPCError.timedOut
    }

    private mutating func frame() async throws -> Data {
        let delimiter = Data("\r\n\r\n".utf8)
        while pending.range(of: delimiter) == nil {
            guard pending.count < 4096 else { throw ProviderError.failed("Invalid Copilot header") }
            try await receive()
        }
        guard let end = pending.range(of: delimiter), end.lowerBound - pending.startIndex < 4096 else {
            throw ProviderError.failed("Invalid Copilot header")
        }
        let header = String(decoding: pending[..<end.lowerBound], as: UTF8.self)
        pending.removeSubrange(..<end.upperBound)
        let prefix = "content-length:"
        let lengths = header.components(separatedBy: "\r\n").filter { $0.lowercased().hasPrefix(prefix) }
        guard lengths.count == 1, let length = Int(lengths[0].dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)),
              (1...1_048_576).contains(length) else { throw ProviderError.failed("Invalid Copilot response") }
        while pending.count < length { try await receive() }
        defer { pending.removeFirst(length) }
        return Data(pending.prefix(length))
    }
}

struct CopilotQuota: Decodable {
    struct Snapshot: Decodable {
        let isUnlimitedEntitlement: Bool?
        let entitlementRequests: Double?
        let remainingPercentage: Double?
        let usageAllowedWithExhaustedQuota: Bool?
        let overageAllowedWithExhaustedQuota: Bool?
        let resetDate: String?
    }

    let quotaSnapshots: [String: Snapshot]

    func reading(now: Date) throws(ProviderError) -> UsageReading {
        var windows: [UsageWindow] = []
        var lines: [String] = []
        var allBlocked = true
        let kinds = [("premium_interactions", "Premium interactions"), ("chat", "Chat"), ("completions", "Completions")]
        for (key, label) in kinds {
            guard let quota = quotaSnapshots[key] else {
                allBlocked = false
                continue
            }
            if quota.isUnlimitedEntitlement == true || quota.entitlementRequests == -1 {
                lines.append("\(label): unlimited")
                continue
            }
            if quota.entitlementRequests == 0 { continue }
            // Request counts and AI credits are different units. Use the CLI's percentage directly.
            guard let left = quota.remainingPercentage, left.isFinite, (0...100).contains(left) else {
                throw .unsupported("Unexpected Copilot quota format")
            }
            var reset: Date?
            if let raw = quota.resetDate {
                let iso = ISO8601DateFormatter()
                iso.formatOptions.insert(.withFractionalSeconds)
                reset = iso.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
                guard reset != nil else { throw .unsupported("Unexpected Copilot reset date") }
            }
            let blocked = left == 0 && quota.usageAllowedWithExhaustedQuota == false && quota.overageAllowedWithExhaustedQuota == false
            if !blocked { allBlocked = false }
            windows.append(.includedUsage(id: key, label: label, usedPercent: 100 - left, resetsAt: reset))
        }
        guard !windows.isEmpty || !lines.isEmpty else { throw .failed("Copilot reported no usable quotas") }
        // A single exhausted feature doesn't establish that all Copilot work is blocked.
        if allBlocked && lines.isEmpty {
            for index in windows.indices {
                windows[index].limitReached = true
                windows[index].detail = []
            }
        }
        return UsageReading(provider: .copilot, planName: nil, observedAt: now, windows: windows, lines: lines)
    }
}
