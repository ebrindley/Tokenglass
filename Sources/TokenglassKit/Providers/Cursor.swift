import Foundation

/// Cursor usage from Cursor's dashboard service. Sign-in comes from the Cursor CLI's Keychain
/// items: its API key is exchanged for a short-lived token (what the CLI itself does), and the
/// CLI's current token is the fallback when no key is stored. Nothing is written back.
/// Dashboard calls identify themselves the way the Cursor CLI's `/usage` screen does.
public struct CursorProvider: UsageProvider {
    public let id = ProviderID.cursor
    let home: URL
    let session: URLSession
    let tokens: CursorTokenCache
    let plans: CursorPlanCache
    let apps: DesktopApps

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, session: URLSession = CursorProvider.defaultSession,
                apps: DesktopApps = .system) {
        self.home = home
        self.session = session
        self.tokens = CursorTokenCache()
        self.plans = CursorPlanCache()
        self.apps = apps
    }

    /// The request timeout only covers a stall between packets; the resource timeout bounds a
    /// whole call, so a response that trickles in cannot hold a refresh open.
    public static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    public func forgetCachedDetails() async {
        await tokens.clear()
        await plans.clear()
    }

    static let base = URL(string: "https://api2.cursor.sh")!

    /// What the Cursor CLI (2026.12.04-3564be9) sends on its `/usage` dashboard calls. The values
    /// do not follow the CLI's version: the User-Agent is its Connect library's, and the client
    /// version is the CLI's literal outside VS Code. Ghost mode is the CLI's default; it only ever
    /// errs toward privacy. The team header is left out because it changes whose usage is read.
    static let dashboardHeaders = [
        "User-Agent": "connect-es/1.6.1",
        "Connect-Timeout-Ms": "10000",
        "x-cursor-client-type": "cli",
        "x-cursor-client-version": "extension-unknown",
        "x-cursor-client-app": "cli",
        "x-cursor-app-domain": "agent",
        "x-ghost-mode": "true",
    ]

    public func isAvailable() -> Bool { executable() != nil }
    public func hasDesktopApp() -> Bool { apps.isPresent(id) }

    /// `cursor-agent`, or `agent` when that is the same tool: other products also install an `agent`.
    func executable() -> URL? {
        if let named = CommandLineTool.find("cursor-agent", home: home) { return named }
        return CommandLineTool.findAll("agent", home: home)
            .first { $0.resolvingSymlinksInPath().path.contains("cursor-agent") }
    }

    /// The plan name from the CLI's supported `about` output. Only this subcommand is ever run:
    /// anything else the CLI does not recognise can turn into a paid model request.
    func cliPlanName() async -> String? {
        // The usage call signs in with the Keychain, so `about` must too: an API key in the
        // environment would describe a different account.
        var environment = CodexLocator.environment(home: home)
        environment["CURSOR_API_KEY"] = nil
        guard let cli = executable(),
              let result = await ProcessRunner.runAsync(
                executable: cli, arguments: ["about", "--format", "json"],
                environment: environment, timeout: 15),
              result.status == 0 else { return nil }
        return CursorDecoder.planName(aboutJSON: result.output)
    }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        let token = try await accessToken(interactive: interactive)
        let usageData: Data
        do { usageData = try await call("aiserver.v1.DashboardService/GetCurrentPeriodUsage", token: token) } catch {
            if case .signedOut = error {
                await tokens.clear()
                await plans.clear()
            }
            throw error
        }
        // `about` starts the Node CLI, so its plan name is kept until the plan can have changed:
        // a new billing cycle or a different included amount. A manual refresh also clears it.
        let key = CursorDecoder.planKey(usageJSON: usageData)
        var cliName = await plans.name(for: key)
        if cliName == nil {
            cliName = await cliPlanName()
            if let cliName, let key { await plans.store(cliName, for: key) }
        }
        let planData = cliName == nil ? try? await call("aiserver.v1.DashboardService/GetPlanInfo", token: token) : nil
        // The per-model breakdown is extra detail; the card still works without it.
        var modelsData: Data?
        if let cycle = CursorDecoder.billingCycle(usageJSON: usageData) {
            let body = #"{"teamId":-1,"startDate":"\#(cycle.start)","endDate":"\#(cycle.end)"}"#
            modelsData = try? await call("aiserver.v1.DashboardService/GetAggregatedUsageEvents", token: token, body: body)
        }
        do {
            return try CursorDecoder.observation(usageJSON: usageData, planJSON: planData, modelsJSON: modelsData,
                                                 cliPlanName: cliName, now: Date())
        } catch {
            throw .failed("Unexpected Cursor response")
        }
    }

    func accessToken(interactive: Bool) async throws(ProviderError) -> String {
        if let cached = await tokens.valid(now: Date()) { return cached }
        switch KeychainItem.read(service: "cursor-api-key", interactive: interactive, provider: .cursor) {
        case .success(let keyData):
            let key = String(decoding: keyData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let token = try await exchange(apiKey: key)
            await tokens.store(token, expiresAt: CursorDecoder.jwtExpiry(token))
            return token
        case .failure(.signedOut):
            // No API key stored: use the CLI's own token while it lasts.
            switch KeychainItem.read(service: "cursor-access-token", interactive: interactive, provider: .cursor) {
            case .success(let data):
                let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if let expiry = CursorDecoder.jwtExpiry(token), expiry <= Date() {
                    throw .signedOut(for: .cursor, expired: true)
                }
                return token
            case .failure(let error): throw error
            }
        case .failure(let error):
            throw error
        }
    }

    func exchange(apiKey: String) async throws(ProviderError) -> String {
        var request = URLRequest(url: Self.base.appendingPathComponent("auth/exchange_user_api_key"))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let data = try await send(request)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = root["accessToken"] as? String, !token.isEmpty else {
            throw .signedOut(for: .cursor)
        }
        return token
    }

    func call(_ path: String, token: String, body: String = "{}") async throws(ProviderError) -> Data {
        var request = URLRequest(url: Self.base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        for (field, value) in Self.dashboardHeaders { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "x-request-id")
        request.httpBody = Data(body.utf8)
        // A signed-in token that is turned away is a refusal, not a sign-out: signing in again would not help.
        return try await send(request, forbidden: .failed("Cursor refused the request"))
    }

    func send(_ request: URLRequest, forbidden: ProviderError = .signedOut(for: .cursor)) async throws(ProviderError) -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw .failed("Could not reach Cursor")
        }
        let http = response as? HTTPURLResponse
        switch http?.statusCode ?? 0 {
        case 200: return data
        case 401: throw .signedOut(for: .cursor)
        case 403: throw forbidden
        case 429: throw .rateLimited(retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        case let status: throw .failed("Cursor returned \(status)")
        }
    }
}

/// The CLI's plan name and the usage details it was read with.
actor CursorPlanCache {
    private var entry: (key: String, name: String)?

    func name(for key: String?) -> String? {
        guard let key, let entry, entry.key == key else { return nil }
        return entry.name
    }

    func store(_ name: String, for key: String) { entry = (key, name) }

    func clear() { entry = nil }
}

/// Keeps the exchanged token in memory until shortly before it expires.
actor CursorTokenCache {
    private var token: String?
    private var expiresAt: Date?

    func valid(now: Date) -> String? {
        guard let token, let expiresAt, expiresAt.addingTimeInterval(-300) > now else { return nil }
        return token
    }

    func store(_ token: String, expiresAt: Date?) {
        self.token = token
        self.expiresAt = expiresAt
    }

    func clear() {
        token = nil
        expiresAt = nil
    }
}

public enum CursorDecoder {
    public static func observation(usageJSON: Data, planJSON: Data?, modelsJSON: Data? = nil,
                                   cliPlanName: String? = nil, now: Date) throws -> UsageReading {
        guard let root = try JSONSerialization.jsonObject(with: usageJSON) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        let usage = root["planUsage"] as? [String: Any] ?? [:]
        let reset = milliseconds(root["billingCycleEnd"])
        func percent(_ key: String) -> Double? { (usage[key] as? NSNumber)?.doubleValue }

        let cursorModels = Set(root["autoBucketModels"] as? [String] ?? [])
        let models = modelCosts(modelsJSON, cursorModels: cursorModels)
        let own = models.filter(\.isCursorModel), other = models.filter { !$0.isCursorModel }

        // These are pools of included usage. A full pool shows 100% used (orange); Cursor keeps
        // working, billing on-demand or slowing down, so it is never reported as blocking.
        func pool(_ id: String, _ label: String, _ used: Double) -> UsageWindow {
            .fromUsedPercent(id: id, label: label, usedPercent: used, resetsAt: reset,
                             detail: used >= 100 ? [includedUsedUp] : [])
        }
        var windows: [UsageWindow] = []
        if let auto = percent("autoPercentUsed") { windows.append(pool("auto", "Cursor Models", auto)) }
        if let api = percent("apiPercentUsed") { windows.append(pool("api", "Other Models", api)) }
        if windows.isEmpty, let total = percent("totalPercentUsed") { windows.append(pool("total", "Monthly", total)) }

        // Each model's tokens and its share of its group's usage. Cursor's pools are measured in
        // spend, so the share is of the group's spend.
        var notes: [String] = []
        for (title, list) in [("Cursor models", own), ("Other models", other)] where !list.isEmpty {
            let total = list.reduce(0) { $0 + $1.cents }
            notes.append(title + ":")
            notes += list.map { model in
                let share = total > 0 ? " · \(Int((model.cents / total * 100).rounded()))%" : ""
                return "  \(model.name) · \(tokens(model.tokens)) tokens" + share
            }
        }
        if let spent = (usage["totalSpend"] as? NSNumber)?.doubleValue,
           let included = (usage["includedSpend"] as? NSNumber)?.doubleValue {
            let bonus = (usage["bonusSpend"] as? NSNumber)?.doubleValue ?? 0
            notes.append("This cycle: \(dollars(spent)) used, \(dollars(included)) included"
                         + (bonus > 0 ? ", the rest covered by Cursor's bonus usage" : ""))
        }
        let onDemand = onDemandLine(root["spendLimitUsage"])
        return UsageReading(provider: .cursor, planName: cliPlanName ?? planName(planJSON: planJSON), observedAt: now,
                            windows: windows, lines: onDemand.map { [$0] } ?? [], notes: notes)
    }

    /// What changes with the plan: the billing cycle's end (a renewal or new cycle) and the
    /// included amount (an upgrade or downgrade). Nil when neither is reported.
    static func planKey(usageJSON: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: usageJSON) as? [String: Any] else { return nil }
        let cycle = root["billingCycleEnd"].map { "\($0)" }
        let included = ((root["planUsage"] as? [String: Any])?["includedSpend"] as? NSNumber).map { "\($0)" }
        guard cycle != nil || included != nil else { return nil }
        return "\(cycle ?? "")|\(included ?? "")"
    }

    /// What the notification and card say when a pool is full but Cursor is not blocked.
    public static let includedUsedUp = "Included usage used up"

    /// "On-demand: $9.64 of $50.00 used" from the spending limit, when the limit and the amount
    /// left are both reported. Enterprise sends the cent values as quoted integers.
    static func onDemandLine(_ value: Any?) -> String? {
        guard let spend = value as? [String: Any], let type = spend["limitType"] as? String else { return nil }
        let prefix: String
        switch type {
        case "user": prefix = "individual"
        case "team": prefix = "pooled"
        default: return nil
        }
        guard let limit = cents(spend[prefix + "Limit"]), let left = cents(spend[prefix + "Remaining"]) else { return nil }
        return "On-demand: \(dollars(max(limit - left, 0))) of \(dollars(limit)) used"
    }

    /// Whole or fractional cents as a JSON number or a numeric string; booleans, NaN and
    /// infinities are rejected.
    static func cents(_ value: Any?) -> Double? {
        let number: Double?
        if let text = value as? String {
            number = Double(text)
        } else if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
            number = value.doubleValue
        } else {
            number = nil
        }
        guard let number, number.isFinite else { return nil }
        return number
    }

    public struct ModelCost: Sendable, Equatable {
        public var name: String
        public var cents: Double
        public var tokens: Int
        public var isCursorModel: Bool
    }

    /// Per-model cost this cycle, most expensive first. Cursor's own models are the ones in its
    /// Auto bucket (Composer, Auto, Cursor's Grok); tier 2 marks them when that list is missing.
    static func modelCosts(_ data: Data?, cursorModels: Set<String>) -> [ModelCost] {
        guard let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["aggregations"] as? [[String: Any]] else { return [] }
        return rows.compactMap { row -> ModelCost? in
            guard let intent = row["modelIntent"] as? String,
                  let cents = (row["totalCents"] as? NSNumber)?.doubleValue else { return nil }
            let tokens = ["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens"]
                .compactMap { (row[$0] as? String).flatMap(Int.init) ?? (row[$0] as? NSNumber)?.intValue }
                .reduce(0, +)
            let own = cursorModels.isEmpty ? (row["tier"] as? NSNumber)?.intValue == 2 : cursorModels.contains(intent)
            return ModelCost(name: modelName(intent), cents: cents, tokens: tokens, isCursorModel: own)
        }
        .sorted { $0.cents > $1.cents }
    }

    /// "composer-2.5-fast" -> "Composer 2.5 Fast", "default" -> "Auto", "gpt-6.1-sol-high" -> "GPT 6.1 Sol High".
    static func modelName(_ intent: String) -> String {
        if intent == "default" { return "Auto" }
        let trimmed = intent.hasPrefix("cursor-") ? String(intent.dropFirst(7)) : intent
        return trimmed.split(separator: "-").map { part -> String in
            switch part.lowercased() {
            case "gpt": "GPT"
            default: part.prefix(1).uppercased() + part.dropFirst()
            }
        }.joined(separator: " ")
    }

    static func dollars(_ cents: Double) -> String {
        String(format: "$%.2f", cents / 100)
    }

    static func tokens(_ count: Int) -> String {
        switch count {
        case 1_000_000...: String(format: "%.1fM", Double(count) / 1_000_000)
        case 1_000...: "\(count / 1_000)K"
        default: "\(count)"
        }
    }

    static func billingCycle(usageJSON: Data) -> (start: String, end: String)? {
        guard let root = try? JSONSerialization.jsonObject(with: usageJSON) as? [String: Any],
              let start = root["billingCycleStart"] as? String, let end = root["billingCycleEnd"] as? String else { return nil }
        return (start, end)
    }

    /// `planInfo.planName` ("Pro") -> "Cursor Pro".
    public static func planName(planJSON: Data?) -> String? {
        guard let planJSON,
              let root = try? JSONSerialization.jsonObject(with: planJSON) as? [String: Any],
              let info = root["planInfo"] as? [String: Any],
              let name = info["planName"] as? String, !name.isEmpty else { return nil }
        return name.lowercased().hasPrefix("cursor") ? name : "Cursor \(name)"
    }

    /// `subscriptionTier` ("Pro") from `cursor-agent about --format json`; the account's email
    /// is in the same output and is never read.
    static func planName(aboutJSON: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: aboutJSON) as? [String: Any],
              let name = root["subscriptionTier"] as? String, !name.isEmpty,
              name.lowercased() != "unknown" else { return nil }
        return name.lowercased().hasPrefix("cursor") ? name : "Cursor \(name)"
    }

    static func milliseconds(_ value: Any?) -> Date? {
        let number = (value as? String).flatMap(Double.init) ?? (value as? NSNumber)?.doubleValue
        return number.map { Date(timeIntervalSince1970: $0 / 1000) }
    }

    /// The `exp` claim of a JWT, without verifying it; only used to decide when to renew.
    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (claims["exp"] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
