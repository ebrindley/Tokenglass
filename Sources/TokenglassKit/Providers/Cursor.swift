import Foundation

/// Cursor usage from Cursor's dashboard service. Sign-in comes from the Cursor CLI's Keychain
/// items: its API key is exchanged for a short-lived token (what the CLI itself does), and the
/// CLI's current token is the fallback when no key is stored. Nothing is written back.
/// Dashboard calls identify themselves the way the Cursor CLI's `/usage` screen does.
public struct CursorProvider: UsageProvider {
    static let descriptor = ProviderDescriptor(
        id: .cursor, displayName: "Cursor", aliases: [],
        signInCommand: "cursor-agent login", desktopBundleIDs: ["com.todesktop.230313mzl4w4u92"],
        downloadURL: URL(string: "https://cursor.com/download")!,
        commandLineSetupURL: URL(string: "https://cursor.com/cli")!,
        downloadLinkTitle: nil,
        monthlyOnly: true, homePageURL: URL(string: "https://cursor.com/dashboard/")!,
        headerTooltip: "Open Cursor dashboard",
        logoName: "logo-cursor", colorLogoName: nil, tint: nil,
        primaryBar: .init(0x93B1CC, contrastLight: 0x6A8CAE, contrastDark: 0xB3CBE0),
        secondaryBar: .init(0x7E7E7E, contrastLight: 0x6E6E6E, contrastDark: 0x9A9A9A),
        makeProvider: { CursorProvider() }
    )

    public var id: ProviderID { Self.descriptor.id }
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

    public static let defaultSession = ProviderHTTP.defaultSession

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
        // The unified installer can link both command names to the same versioned agent-host.
        let grok = CommandLineTool.find("grok", home: home)?.resolvingSymlinksInPath()
        func isCursor(_ url: URL) -> Bool {
            let target = url.resolvingSymlinksInPath()
            guard target != grok, target.lastPathComponent != "grok" else { return false }
            return url.lastPathComponent == "cursor-agent" || target.path.contains("cursor-agent")
        }
        return CommandLineTool.findAll("cursor-agent", home: home).first(where: isCursor)
            ?? CommandLineTool.findAll("agent", home: home).first(where: isCursor)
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
        // The plan name is kept until the plan can have changed: a new billing cycle or a
        // different included amount. A manual refresh also clears it.
        let key = CursorDecoder.planKey(usageJSON: usageData)
        var planName = await plans.name(for: key)
        if planName == nil {
            planName = CursorDecoder.planName(planJSON: try? await call("aiserver.v1.DashboardService/GetPlanInfo", token: token))
            if let planName, let key { await plans.store(planName, for: key) }
        }
        // The per-model breakdown is extra detail; the card still works without it.
        var modelsData: Data?
        if let cycle = CursorDecoder.billingCycle(usageJSON: usageData) {
            let body = #"{"teamId":-1,"startDate":"\#(cycle.start)","endDate":"\#(cycle.end)"}"#
            modelsData = try? await call("aiserver.v1.DashboardService/GetAggregatedUsageEvents", token: token, body: body)
        }
        do {
            return try CursorDecoder.observation(usageJSON: usageData, planName: planName, modelsJSON: modelsData, now: Date())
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

/// The plan name and the usage details it was read with.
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
    public static func observation(usageJSON: Data, planName: String?, modelsJSON: Data? = nil, now: Date) throws -> UsageReading {
        guard let root = try JSONSerialization.jsonObject(with: usageJSON) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        let usage = root["planUsage"] as? [String: Any] ?? [:]
        let reset = milliseconds(root["billingCycleEnd"])
        func percent(_ key: String) -> Double? { (usage[key] as? NSNumber)?.doubleValue }

        let cursorModels = Set(root["autoBucketModels"] as? [String] ?? [])
        let models = modelCosts(modelsJSON, cursorModels: cursorModels)
        let own = models.filter(\.isCursorModel), other = models.filter { !$0.isCursorModel }

        func pool(_ id: String, _ label: String, _ used: Double) -> UsageWindow {
            .includedUsage(id: id, label: label, usedPercent: used, resetsAt: reset)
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
        if let spent = cents(usage["totalSpend"]) {
            let bonus = cents(usage["bonusSpend"]).flatMap { $0 > 0 ? ", \(dollars($0)) of it bonus usage" : nil }
            notes.append("This cycle: \(dollars(spent)) used" + (bonus ?? ""))
        }
        let onDemand = onDemandLine(root["spendLimitUsage"])
        return UsageReading(provider: .cursor, planName: planName, observedAt: now,
                            windows: windows, lines: onDemand.map { [$0] } ?? [], notes: notes)
    }

    /// What changes with the plan: the billing cycle's end (a renewal or new cycle) and the
    /// plan's included allowance (an upgrade or downgrade). Nil when neither is reported.
    static func planKey(usageJSON: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: usageJSON) as? [String: Any] else { return nil }
        let cycle = root["billingCycleEnd"].map { "\($0)" }
        let allowance = ((root["planUsage"] as? [String: Any])?["limit"] as? NSNumber).map { "\($0)" }
        guard cycle != nil || allowance != nil else { return nil }
        return "\(cycle ?? "")|\(allowance ?? "")"
    }

    /// What the notification and card say when a pool is full but Cursor is not blocked.
    public static let includedUsedUp = UsageWindow.includedUsedUp

    /// "On-demand: $9.64 of $50.00 used" from the spending limit and the amount used, or what is
    /// left when that is missing. Cursor leaves out amounts that are zero, so one that is missing is
    /// never read as a number. Enterprise sends the cent values as quoted integers.
    static func onDemandLine(_ value: Any?) -> String? {
        guard let spend = value as? [String: Any], let type = spend["limitType"] as? String else { return nil }
        let prefix: String
        switch type {
        case "user": prefix = "individual"
        case "team": prefix = "pooled"
        default: return nil
        }
        // A limit of zero means on-demand usage is off.
        guard let limit = cents(spend[prefix + "Limit"]), limit > 0 else { return nil }
        let left = cents(spend[prefix + "Remaining"])
        guard let used = cents(spend[prefix + "Used"]) ?? left.map({ limit - $0 }) else { return nil }
        return "On-demand: \(dollars(max(used, 0))) of \(dollars(limit)) used"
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
