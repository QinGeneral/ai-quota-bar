import CFNetwork
import Foundation
import Security
import SQLite3

private let cursorSafePrefix = "cursor-safe-storage:v1:"
private let cursorOAuthClientID = "KbZUR41cY7W6zRSdpSUJ7I7mLYBKOCmB"
private let codexOAuthClientID = "app_EMoamEEZ73f0CkXaXp7hrann"

enum ServiceError: Error, CustomStringConvertible {
    case message(String)
    var description: String { switch self { case .message(let text): return text } }
}

/// 负责单个 Provider 的 single-flight 并发合并、失败退避以及上次成功额度的过期保留。
actor ProviderFetchCoordinator {
    struct ProviderState {
        var consecutiveFailures: Int = 0
        var nextAllowedAttempt: Date?
        var lastSuccess: ProviderReading?
        var lastSuccessAt: Date?
        var lastFailure: ProviderReading?
    }

    private struct InFlightEntry {
        let id: UUID
        let task: Task<ProviderReading, Never>
        var waiters: Int
    }

    private let baseBackoff: TimeInterval
    private let maxBackoff: TimeInterval
    private let now: @Sendable () -> Date
    private var inFlight: [Provider: InFlightEntry] = [:]
    private var states: [Provider: ProviderState] = [:]

    init(
        baseBackoff: TimeInterval = 360,
        maxBackoff: TimeInterval = 1_800,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.baseBackoff = baseBackoff
        self.maxBackoff = maxBackoff
        self.now = now
    }

    func fetch(
        provider: Provider,
        manual: Bool,
        operation: @escaping @Sendable () async -> ProviderReading
    ) async -> ProviderReading {
        if var existing = inFlight[provider] {
            existing.waiters += 1
            inFlight[provider] = existing
            return await awaitEntry(existing, provider: provider)
        }

        let currentTime = now()
        if !manual, let state = states[provider], let nextAttempt = state.nextAllowedAttempt, currentTime < nextAttempt {
            return retainedReading(for: provider, state: state)
        }

        let entryID = UUID()
        let task = Task<ProviderReading, Never> {
            await operation()
        }
        let entry = InFlightEntry(id: entryID, task: task, waiters: 1)
        inFlight[provider] = entry

        let rawReading = await awaitEntry(entry, provider: provider)
        return finish(provider: provider, entryID: entryID, rawReading: rawReading)
    }

    func cancelAll() {
        for entry in inFlight.values {
            entry.task.cancel()
        }
        inFlight.removeAll()
    }

    func stateSnapshot(for provider: Provider) -> ProviderState {
        states[provider] ?? ProviderState()
    }

    private func awaitEntry(_ entry: InFlightEntry, provider: Provider) async -> ProviderReading {
        await withTaskCancellationHandler {
            await entry.task.value
        } onCancel: {
            Task { [weak self] in
                await self?.cancelWaiter(provider: provider, entryID: entry.id)
            }
        }
    }

    private func cancelWaiter(provider: Provider, entryID: UUID) {
        guard var entry = inFlight[provider], entry.id == entryID else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            inFlight.removeValue(forKey: provider)
            entry.task.cancel()
        } else {
            inFlight[provider] = entry
        }
    }

    private func finish(provider: Provider, entryID: UUID, rawReading: ProviderReading) -> ProviderReading {
        if let current = inFlight[provider], current.id == entryID {
            inFlight.removeValue(forKey: provider)
        }

        var state = states[provider] ?? ProviderState()
        let timestamp = now()

        if rawReading.error == nil {
            state.consecutiveFailures = 0
            state.nextAllowedAttempt = nil
            state.lastFailure = nil
            if !rawReading.meters.isEmpty {
                state.lastSuccess = rawReading
                state.lastSuccessAt = timestamp
            }
            states[provider] = state
            return rawReading
        }

        let errorText = rawReading.error ?? "读取失败"
        state.consecutiveFailures += 1
        let delay = min(maxBackoff, baseBackoff * pow(2.0, Double(state.consecutiveFailures - 1)))
        state.nextAllowedAttempt = timestamp.addingTimeInterval(delay)
        state.lastFailure = rawReading
        states[provider] = state

        if let previous = state.lastSuccess, let updatedAt = state.lastSuccessAt {
            return ProviderReading.stale(from: previous, updatedAt: updatedAt, error: errorText)
        }
        return rawReading
    }

    private func retainedReading(for provider: Provider, state: ProviderState) -> ProviderReading {
        let errorText = state.lastFailure?.error ?? "上次读取失败，等待重试"
        if let previous = state.lastSuccess, let updatedAt = state.lastSuccessAt {
            return ProviderReading.stale(from: previous, updatedAt: updatedAt, error: errorText)
        }
        return state.lastFailure ?? .failed(provider.displayName, errorText)
    }
}

final class UsageService: @unchecked Sendable {
    let session: URLSession
    let coordinator: ProviderFetchCoordinator
    private let antigravityTimeout: TimeInterval

    init(
        session: URLSession? = nil,
        coordinator: ProviderFetchCoordinator = ProviderFetchCoordinator(),
        antigravityTimeout: TimeInterval = 25
    ) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 20
            config.httpShouldSetCookies = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
        self.coordinator = coordinator
        self.antigravityTimeout = antigravityTimeout
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func cancelAll() async {
        await coordinator.cancelAll()
    }

    func fetch(providers: [Provider] = Provider.allCases, manual: Bool = false) async -> [ProviderReading] {
        guard !providers.isEmpty else { return [] }
        let needsCursorSecrets = providers.contains(.cursor) || providers.contains(.grokBot)
        let cursorSecrets = needsCursorSecrets ? loadCursorSecrets() : nil
        return await withTaskGroup(of: (Int, ProviderReading).self) { group in
            for (index, provider) in providers.enumerated() {
                group.addTask {
                    let reading = await self.coordinator.fetch(provider: provider, manual: manual) {
                        switch provider {
                        case .cursor:
                            return await self.fetchCursor(cursorSecrets!)
                        case .grokBot:
                            return await self.fetchGrok(cursorSecrets!)
                        case .codex:
                            return await self.fetchCodex()
                        case .kimi:
                            return await self.fetchKimi()
                        case .qoder:
                            return await self.fetchQoder()
                        case .antigravity:
                            return await self.fetchAntigravity()
                        }
                    }
                    return (index, reading)
                }
            }
            var ordered: [(Int, ProviderReading)] = []
            for await entry in group {
                ordered.append(entry)
            }
            return ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    // MARK: Cursor + Grok Bot

    private func fetchCursor(_ secrets: Result<CursorSecrets, ServiceError>) async -> ProviderReading {
        do {
            let token = try await usableCursorAccessToken(secrets)
            let (status, data) = try await get(
                "https://cursor.com/api/usage-summary",
                headers: ["Cookie": cursorCookie(token), "Accept": "application/json"])
            guard status == 200, let json = JSONValue.object(data) else {
                return .failed("Cursor", status == 401 ? "登录已失效，请在 Cursor 里重新登录" : "用量接口暂时不可用（\(status)）")
            }
            return UsageParsers.cursorSummary(json)
        } catch let error as ServiceError {
            return .failed("Cursor", error.description)
        } catch {
            return .failed("Cursor", "网络请求失败")
        }
    }

    private func fetchGrok(_ secrets: Result<CursorSecrets, ServiceError>) async -> ProviderReading {
        do {
            let token = try await usableCursorAccessToken(secrets)
            var request = URLRequest(url: URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            let (status, data) = try await send(request)
            guard status == 200, let json = JSONValue.object(data) else {
                return .failed("Grok Bot", status == 401 ? "登录已失效，请在 Cursor 里重新登录" : "用量接口暂时不可用（\(status)）")
            }
            return UsageParsers.grokBot(json)
        } catch let error as ServiceError {
            return .failed("Grok Bot", error.description)
        } catch {
            return .failed("Grok Bot", "网络请求失败")
        }
    }

    private func usableCursorAccessToken(_ secrets: Result<CursorSecrets, ServiceError>) async throws -> String {
        let loaded = try secrets.get()
        if jwtExpired(loaded.access), let refresh = loaded.refresh {
            return try await refreshCursor(refresh) ?? loaded.access
        }
        return loaded.access
    }

    private func refreshCursor(_ refreshToken: String) async throws -> String? {
        var request = URLRequest(url: URL(string: "https://api2.cursor.sh/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = form([
            "grant_type": "refresh_token",
            "client_id": cursorOAuthClientID,
            "refresh_token": refreshToken,
        ])
        request.httpBody = body
        let (status, data) = try await send(request)
        guard status == 200, let json = JSONValue.object(data) else { return nil }
        return JSONValue.string(json["access_token"])
    }

    // MARK: Codex

    private func fetchCodex() async -> ProviderReading {
        do {
            let auth = try loadCodexAuth()
            var token = auth.access
            if jwtExpired(token), let refresh = auth.refresh, let renewed = try await refreshCodex(refresh) {
                token = renewed
            }
            let reading = try await codexUsage(access: token, account: auth.account)
            if reading.error == nil || auth.refresh == nil { return reading }
            if let renewed = try await refreshCodex(auth.refresh!), renewed != token {
                return try await codexUsage(access: renewed, account: auth.account)
            }
            return reading
        } catch let error as ServiceError {
            return .failed("Codex", error.description)
        } catch {
            return .failed("Codex", "网络请求失败")
        }
    }

    private func codexUsage(access: String, account: String?) async throws -> ProviderReading {
        var headers = [
            "Authorization": "Bearer \(access)",
            "Accept": "application/json",
        ]
        if let account, !account.isEmpty {
            headers["ChatGPT-Account-Id"] = account
        }
        let (status, data) = try await get("https://chatgpt.com/backend-api/wham/usage", headers: headers)
        guard status == 200, let json = JSONValue.object(data) else {
            return .failed("Codex", status == 401 ? "登录已过期，请重新运行 codex 登录" : "用量接口暂时不可用（\(status)）")
        }
        return UsageParsers.codex(json)
    }

    private func refreshCodex(_ refreshToken: String) async throws -> String? {
        var request = URLRequest(url: URL(string: "https://auth.openai.com/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form([
            "grant_type": "refresh_token",
            "client_id": codexOAuthClientID,
            "refresh_token": refreshToken,
        ])
        let (status, data) = try await send(request)
        guard status == 200, let json = JSONValue.object(data) else { return nil }
        return JSONValue.string(json["access_token"])
    }

    // MARK: Local credentials

    private struct CursorSecrets {
        var access: String
        var refresh: String?
    }

    private struct CodexAuth {
        var access: String
        var refresh: String?
        var account: String?
    }

    private func loadCursorSecrets() -> Result<CursorSecrets, ServiceError> {
        do {
            let password = try cursorKeychainPassword()
            let access = try readCursorToken(key: "cursorAuth/accessToken", password: password)
            let refresh = try? readCursorToken(key: "cursorAuth/refreshToken", password: password)
            return .success(CursorSecrets(access: access, refresh: refresh))
        } catch let error as ServiceError {
            return .failure(error)
        } catch {
            return .failure(.message("读取 Cursor 登录失败"))
        }
    }

    private func readCursorToken(key: String, password: String) throws -> String {
        let stored = try readCursorDB(key: key)
        if isJWT(stored) { return stored }
        guard stored.hasPrefix(cursorSafePrefix) else {
            throw ServiceError.message("认不出 Cursor 保存的登录格式")
        }
        guard let cipher = Data(base64Encoded: String(stored.dropFirst(cursorSafePrefix.count))),
              cipher.starts(with: [0x76, 0x31, 0x30]) else {
            throw ServiceError.message("Cursor 登录数据已损坏")
        }
        guard let plain = electronDecrypt(password: password, ciphertext: cipher.dropFirst(3)), isJWT(plain) else {
            throw ServiceError.message("无法解密 Cursor 登录，请在钥匙串提示里选择「始终允许」")
        }
        return plain
    }

    private func readCursorDB(key: String) throws -> String {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        return try readStateDB(
            path: path,
            key: key,
            missingFile: "没有找到 Cursor 的登录数据，请先打开并登录 Cursor",
            unreadable: "暂时读不到 Cursor 的登录数据",
            missingKey: "Cursor 里还没有登录")
    }

    private func readStateDB(path: URL, key: String, missingFile: String, unreadable: String, missingKey: String) throws -> String {
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw ServiceError.message(missingFile)
        }
        let encoded = path.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path.path
        let uri = "file://\(encoded)?mode=ro"
        var db: OpaquePointer?
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            throw ServiceError.message(unreadable)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3_000)
        var statement: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ServiceError.message(unreadable)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw ServiceError.message(missingKey)
        }
        if let text = sqlite3_column_text(statement, 0) {
            return String(cString: text)
        }
        throw ServiceError.message(missingKey)
    }

    private func cursorKeychainPassword() throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Cursor Safe Storage",
            kSecAttrAccount as String: "Cursor Key",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
            switch status {
            case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
                throw ServiceError.message("需要允许读取钥匙串里的 Cursor Safe Storage")
            case errSecItemNotFound:
                throw ServiceError.message("找不到 Cursor 的钥匙串项，请先打开并登录 Cursor")
            default:
                throw ServiceError.message("读取钥匙串失败（\(status)）")
            }
        }
        return password.replacingOccurrences(of: "\u{0}", with: "")
    }

    private func loadCodexAuth() throws -> CodexAuth {
        let override = ProcessInfo.processInfo.environment["CODEX_HOME"]
        let home = override.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let url = home.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: url), let json = JSONValue.object(data) else {
            throw ServiceError.message("Codex 未登录，先在终端完成 codex 登录")
        }
        let tokens = JSONValue.object(json["tokens"]) ?? [:]
        guard let access = JSONValue.string(tokens["access_token"]), !access.isEmpty else {
            throw ServiceError.message("Codex 未登录，先在终端完成 codex 登录")
        }
        return CodexAuth(
            access: access,
            refresh: JSONValue.string(tokens["refresh_token"]),
            account: JSONValue.string(tokens["account_id"]))
    }

    // MARK: Qoder

    private struct QoderLogin {
        var token: String
        var baseURL: String
    }

    /// 资源包在 Qoder CN 的账号上。有这份登录就用它，否则再读 Qoder IDE。两边都不刷新 token。
    private func fetchQoder() async -> ProviderReading {
        do {
            let login = try loadQoderLogin()
            let headers = [
                "Authorization": "Bearer \(login.token)",
                "Accept": "application/json",
            ]
            let (status, data) = try await get(login.baseURL + "/sash/api/v2/me/usage", headers: headers)
            guard status == 200, let json = JSONValue.object(data) else {
                return .failed("Qoder", status == 401 ? "登录已过期，请打开 Qoder 重新登录" : "用量接口暂时不可用（\(status)）")
            }
            var plan: [String: Any]?
            if let (planStatus, planData) = try? await get(login.baseURL + "/api/v2/user/plan", headers: headers),
               planStatus == 200 {
                plan = JSONValue.object(planData)
            }
            return UsageParsers.qoder(json, plan: plan)
        } catch let error as ServiceError {
            return .failed("Qoder", error.description)
        } catch {
            return .failed("Qoder", "网络请求失败")
        }
    }

    private func loadQoderLogin() throws -> QoderLogin {
        if FileManager.default.fileExists(atPath: qoderCNAuthURL().path) {
            return try loadQoderCNLogin()
        }
        return try loadQoderIDELogin()
    }

    private func loadQoderCNLogin() throws -> QoderLogin {
        let url = qoderCNAuthURL()
        guard let bytes = try? Data(contentsOf: url), !bytes.isEmpty else {
            throw ServiceError.message("没有找到 Qoder 的登录数据，请先打开并登录 Qoder")
        }
        let json = try decryptQoderSecret(bytes, password: try qoderKeychainPassword(
            service: "Qoder CN App Safe Storage",
            account: "Qoder CN App Key",
            missing: "找不到 Qoder 的钥匙串项，请先打开并登录 Qoder",
            denied: "需要允许读取钥匙串里的 Qoder CN App Safe Storage"))
        guard let token = JSONValue.string(json["token"])?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            throw ServiceError.message("Qoder 里还没有登录")
        }
        return QoderLogin(token: token, baseURL: qoderAPIBase(JSONValue.string(json["authenticationContext"])))
    }

    private func qoderCNAuthURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.qodercn.app.stable/auth.v1.dat")
    }

    private func qoderAPIBase(_ context: String?) -> String {
        let fallback = "https://openapi.qoder.com.cn"
        guard let context, let data = context.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return fallback }
        for item in list {
            guard let raw = item as? String, let url = URL(string: raw), url.scheme == "https",
                  let host = url.host?.lowercased(),
                  host == "openapi.qoder.com.cn" || host == "openapi.qoder.cn" || host == "openapi.qoder.sh" else { continue }
            return "https://\(host)"
        }
        return fallback
    }

    private func loadQoderIDELogin() throws -> QoderLogin {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Qoder/User/globalStorage/state.vscdb")
        let stored = try readStateDB(
            path: path,
            key: "secret://aicoding.auth.userInfo",
            missingFile: "没有找到 Qoder 的登录数据，请先打开并登录 Qoder",
            unreadable: "暂时读不到 Qoder 的登录数据",
            missingKey: "Qoder 里还没有登录")
        guard let envelope = JSONValue.object(Data(stored.utf8)),
              let numbers = envelope["data"] as? [Any] else {
            throw ServiceError.message("认不出 Qoder 保存的登录格式")
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(numbers.count)
        for number in numbers {
            guard let value = JSONValue.quantity(number), value >= 0, value <= 255 else {
                throw ServiceError.message("Qoder 登录数据已损坏")
            }
            bytes.append(UInt8(value))
        }
        let json = try decryptQoderSecret(Data(bytes), password: try qoderKeychainPassword(
            service: "Qoder Safe Storage",
            account: "Qoder Key",
            missing: "找不到 Qoder 的钥匙串项，请先打开并登录 Qoder",
            denied: "需要允许读取钥匙串里的 Qoder Safe Storage"))
        guard let token = JSONValue.string(json["token"])?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            throw ServiceError.message("Qoder 里还没有登录")
        }
        return QoderLogin(token: token, baseURL: qoderOpenAPI(JSONValue.string(json["cloudType"])))
    }

    private func decryptQoderSecret(_ bytes: Data, password: String) throws -> [String: Any] {
        guard bytes.starts(with: [0x76, 0x31, 0x30]) else {
            throw ServiceError.message("认不出 Qoder 保存的登录格式")
        }
        guard let plain = electronDecrypt(password: password, ciphertext: bytes.dropFirst(3)),
              let json = JSONValue.object(Data(plain.utf8)) else {
            throw ServiceError.message("无法解密 Qoder 登录，请在钥匙串提示里选择「始终允许」")
        }
        return json
    }

    private func qoderOpenAPI(_ cloudType: String?) -> String {
        let value = (cloudType ?? "").lowercased()
        if value.contains("cn") || value.contains("china") {
            return "https://openapi.qoder.com.cn"
        }
        return "https://openapi.qoder.sh"
    }

    private func qoderKeychainPassword(service: String, account: String, missing: String, denied: String) throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
            switch status {
            case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
                throw ServiceError.message(denied)
            case errSecItemNotFound:
                throw ServiceError.message(missing)
            default:
                throw ServiceError.message("读取钥匙串失败（\(status)）")
            }
        }
        return password.replacingOccurrences(of: "\u{0}", with: "")
    }

    // MARK: Kimi

    private struct KimiLogin {
        var token: String
        var usageURLs: [String]
        var profileURL: String?
    }

    private func fetchKimi() async -> ProviderReading {
        async let gifts = fetchKimiGifts()
        do {
            let login = try loadKimiLogin()
            var payloads: [[String: Any]] = []
            var sawUnauthorized = false
            for url in login.usageURLs {
                let (status, data) = try await get(url, headers: [
                    "Authorization": "Bearer \(login.token)",
                    "Accept": "application/json",
                ])
                if status == 401 { sawUnauthorized = true }
                if status == 200, let json = JSONValue.object(data) {
                    payloads.append(json)
                }
            }
            guard !payloads.isEmpty else {
                let giftMeters = await gifts
                if !giftMeters.isEmpty {
                    return ProviderReading(name: "Kimi", plan: nil, meters: giftMeters, notes: [], error: nil)
                }
                return .failed("Kimi", sawUnauthorized ? "登录已过期，请打开 Kimi 或运行一次 kimi" : "用量接口暂时不可用")
            }
            var planHint: String?
            if let profileURL = login.profileURL {
                let (status, data) = try await get(profileURL, headers: [
                    "Authorization": "Bearer \(login.token)",
                    "Accept": "application/json",
                ])
                if status == 200, let json = JSONValue.object(data) {
                    planHint = JSONValue.string(json["user_level_name"])
                }
            }
            var reading = UsageParsers.kimi(payloads, planHint: planHint)
            let giftMeters = await gifts
            if reading.meters.isEmpty {
                guard !giftMeters.isEmpty else { return reading }
                return ProviderReading(name: "Kimi", plan: reading.plan, meters: giftMeters, notes: [], error: nil)
            }
            reading.meters.append(contentsOf: giftMeters)
            return reading
        } catch let error as ServiceError {
            let giftMeters = await gifts
            if !giftMeters.isEmpty {
                return ProviderReading(name: "Kimi", plan: nil, meters: giftMeters, notes: [], error: nil)
            }
            return .failed("Kimi", error.description)
        } catch {
            let giftMeters = await gifts
            if !giftMeters.isEmpty {
                return ProviderReading(name: "Kimi", plan: nil, meters: giftMeters, notes: [], error: nil)
            }
            return .failed("Kimi", "网络请求失败")
        }
    }

    /// 赠送额度在网页会员统计里，不在 Code 用量接口。只读桌面版还没过期的网页登录，不刷新 token。
    private func fetchKimiGifts() async -> [Meter] {
        guard let web = freshKimiWebAccessToken(),
              let url = kimiMembershipURL(region: web.region, path: "apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"),
              let host = URL(string: url)?.host else { return [] }
        let headers = [
            "Authorization": "Bearer \(web.token)",
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Cookie": "kimi-auth=\(web.token)",
            "Origin": "https://\(host)",
            "Referer": "https://\(host)/code/console",
            "connect-protocol-version": "1",
            "x-language": "zh-CN",
            "x-msh-platform": "web",
            "r-timezone": TimeZone.current.identifier,
        ]
        guard let (status, data) = try? await post(url, headers: headers, body: Data("{}".utf8)),
              status == 200,
              let json = JSONValue.object(data) else { return [] }
        return UsageParsers.kimiGifts(json)
    }

    /// 只读本地登录。不刷新 Kimi 的 refresh token，避免把 CLI 或桌面版的会话轮换掉。
    private func loadKimiLogin() throws -> KimiLogin {
        if let key = ProcessInfo.processInfo.environment["KIMI_CODE_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty {
            return kimiAPIKeyLogin(key, baseURL: nil, region: nil)
        }
        if let cli = freshKimiCLICredential() {
            let base = kimiCodeBase(region: cli.region)
            return KimiLogin(token: cli.token, usageURLs: [base + "/usages"], profileURL: base + "/me")
        }
        if let desktop = kimiDesktopAPIKey() {
            return kimiAPIKeyLogin(desktop.key, baseURL: desktop.baseURL, region: desktop.region)
        }
        if kimiCLICredentialExists() {
            throw ServiceError.message("Kimi Code 登录已过期，打开一次 Kimi 或运行 kimi")
        }
        throw ServiceError.message("Kimi 未登录")
    }

    private func kimiAPIKeyLogin(_ key: String, baseURL: String?, region: String?) -> KimiLogin {
        var urls: [String] = []
        if let baseURL, let usage = kimiUsageURL(baseURL) {
            urls.append(usage)
        }
        let standard = kimiCodeBase(region: region) + "/usages"
        if !urls.contains(standard) { urls.append(standard) }
        return KimiLogin(token: key, usageURLs: urls, profileURL: kimiCodeBase(region: region) + "/me")
    }

    private func freshKimiCLICredential() -> (token: String, region: String?)? {
        guard let json = readJSON(kimiCLICredentialURL()) else { return nil }
        guard let token = JSONValue.string(json["access_token"]), !token.isEmpty else { return nil }
        let expiry = JSONValue.quantity(json["expires_at"]) ?? 0
        guard expiry > Date().timeIntervalSince1970 + 60 else { return nil }
        return (token, JSONValue.string(json["region"]))
    }

    private func kimiCLICredentialExists() -> Bool {
        FileManager.default.fileExists(atPath: kimiCLICredentialURL().path)
    }

    private func kimiCLICredentialURL() -> URL {
        let override = ProcessInfo.processInfo.environment["KIMI_CODE_HOME"]
        let home = override.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kimi-code")
        return home.appendingPathComponent("credentials/kimi-code.json")
    }

    private func kimiDesktopAPIKey() -> (key: String, baseURL: String?, region: String?)? {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/kimi-desktop")
        guard let json = readJSON(root.appendingPathComponent("daimon-share/daimon/config.json")),
              let credentials = JSONValue.object(json["credentials"]),
              let code = JSONValue.object(credentials["kimiCode"]),
              let key = JSONValue.string(code["apiKey"]), !key.isEmpty else { return nil }
        let region = JSONValue.string(readJSON(root.appendingPathComponent("bridge-store/region.json"))?["lastEffective"])
        return (key, JSONValue.string(code["baseUrl"]), region)
    }

    private func kimiCodeBase(region: String?) -> String {
        let value = (region ?? "").lowercased()
        if value.contains("international") || value.contains("overseas") || value == "global" {
            return "https://api.kimi.ai/coding/v1"
        }
        return "https://api.kimi.com/coding/v1"
    }

    private func freshKimiWebAccessToken() -> (token: String, region: String?)? {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/kimi-desktop")
        guard let json = readJSON(root.appendingPathComponent("daimon-share/daimon/config.json")),
              let credentials = JSONValue.object(json["credentials"]),
              let web = JSONValue.object(credentials["kimiWeb"]),
              let token = JSONValue.string(web["accessToken"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty,
              let expiry = jwtExpiry(token),
              expiry > Date().addingTimeInterval(60) else { return nil }
        let region = JSONValue.string(readJSON(root.appendingPathComponent("bridge-store/region.json"))?["lastEffective"])
        return (token, region)
    }

    private func kimiMembershipURL(region: String?, path: String) -> String? {
        let value = (region ?? "").lowercased()
        let host = value.contains("international") || value.contains("overseas") || value == "global"
            ? "www.kimi.ai" : "www.kimi.com"
        return "https://\(host)/\(path)"
    }

    private func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - payload.count % 4) % 4
        payload += String(repeating: "=", count: padding)
        guard let data = Data(base64Encoded: payload),
              let json = JSONValue.object(data),
              let exp = JSONValue.quantity(json["exp"]) else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    private func kimiUsageURL(_ baseURL: String) -> String? {
        guard let components = URLComponents(string: baseURL),
              let host = components.host?.lowercased(),
              host == "kimi.com" || host.hasSuffix(".kimi.com") || host == "kimi.ai" || host.hasSuffix(".kimi.ai"),
              components.scheme == "https" else { return nil }
        var trimmed = baseURL
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed + "/usages"
    }

    private func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return JSONValue.object(data)
    }

    // MARK: Antigravity

    private func fetchAntigravity() async -> ProviderReading {
        guard let binary = findAntigravityCLI() else {
            return .failed("Antigravity", "没有找到 agy 命令，请先安装 Antigravity CLI")
        }
        let context: AntigravityIsolationContext
        do {
            context = try AntigravityRuntime.prepareContext()
        } catch {
            return .failed("Antigravity", "无法准备 Antigravity 隔离环境")
        }
        defer { context.cleanup() }

        let proxySettings = (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) ?? [:]
        let env = ProcessEnvironment.isolatedAntigravity(
            base: ProcessInfo.processInfo.environment,
            systemProxySettings: proxySettings,
            isolatedHome: context.homeURL.path)

        var result = await ManagedProcessRunner.run(
            executable: binary,
            arguments: AntigravityRuntime.primaryArguments,
            environment: env,
            workingDirectory: context.workingDirectoryURL,
            timeout: antigravityTimeout)

        if !result.timedOut, !result.cancelled,
           AntigravityRuntime.shouldFallbackToBasicArguments(
               exitCode: result.exitCode,
               stdout: result.stdout,
               stderr: result.stderr) {
            result = await ManagedProcessRunner.run(
                executable: binary,
                arguments: AntigravityRuntime.fallbackArguments,
                environment: env,
                workingDirectory: context.workingDirectoryURL,
                timeout: antigravityTimeout)
        }

        if result.cancelled {
            return .failed("Antigravity", "查询已取消")
        }
        if result.timedOut {
            return .failed("Antigravity", "读取用量超时")
        }
        if let json = parseAntigravityJSON(result.stdout) {
            return UsageParsers.antigravity(json)
        }
        let combined = (result.stderr + "\n" + result.stdout).lowercased()
        if combined.contains("unauthenticated") || combined.contains("not logged in") || combined.contains("sign in") {
            return .failed("Antigravity", "Antigravity 未登录，请先运行 agy 登录")
        }
        if combined.contains("proxyconnect") {
            return .failed("Antigravity", "代理连接失败，请检查网络或代理设置")
        }
        if combined.contains("connection refused") || combined.contains("no such host") || combined.contains("i/o timeout") {
            return .failed("Antigravity", "网络请求失败")
        }
        if result.exitCode != 0 {
            return .failed("Antigravity", "agy 执行失败（\(result.exitCode)）")
        }
        return .failed("Antigravity", "无法解析 Antigravity 用量输出")
    }

    private func findAntigravityCLI() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let override = ProcessInfo.processInfo.environment["ANTIGRAVITY_CLI_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            candidates.append(override)
        }
        let home = fm.homeDirectoryForCurrentUser.path
        candidates.append(contentsOf: [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy",
        ])
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append("\(dir)/agy")
            }
        }
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    private func parseAntigravityJSON(_ stdout: String) -> [String: Any]? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let json = JSONValue.object(Data(trimmed.utf8)) {
            return json
        }
        for line in trimmed.split(whereSeparator: \.isNewline).reversed() {
            let candidate = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.hasPrefix("{"), let json = JSONValue.object(Data(candidate.utf8)) {
                return json
            }
        }
        return nil
    }

    // MARK: HTTP

    private func get(_ url: String, headers: [String: String]) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "GET"
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        return try await send(request)
    }

    private func post(_ url: String, headers: [String: String], body: Data) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.httpBody = body
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (status, data)
    }

    private func form(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let text = fields.map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        return Data(text.utf8)
    }

    private func cursorCookie(_ accessToken: String) -> String {
        let user = jwtSubject(accessToken)?.split(separator: "|").last.map(String.init) ?? ""
        return "WorkosCursorSessionToken=\(user)%3A%3A\(accessToken)"
    }
}

func electronDecrypt(password: String, ciphertext: Data) -> String? {
    let outCap = ciphertext.count + 32
    var output = [UInt8](repeating: 0, count: outCap)
    var outLen: size_t = 0
    let rc: Int32 = password.withCString { passwordPointer in
        ciphertext.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return Int32(-1) }
            return decrypt_electron_v10(passwordPointer, base, ciphertext.count, &output, outCap, &outLen)
        }
    }
    guard rc == 0, outLen > 0 else { return nil }
    return String(bytes: output.prefix(Int(outLen)), encoding: .utf8)
}

func electronEncrypt(password: String, plaintext: String) -> Data? {
    let plain = Array(plaintext.utf8)
    let outCap = plain.count + 32
    var output = [UInt8](repeating: 0, count: outCap)
    var outLen: size_t = 0
    let rc: Int32 = password.withCString { passwordPointer in
        plain.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return Int32(-1) }
            return encrypt_electron_v10(passwordPointer, base, plain.count, &output, outCap, &outLen)
        }
    }
    guard rc == 0, outLen > 0 else { return nil }
    return Data(output.prefix(Int(outLen)))
}

private func isJWT(_ value: String) -> Bool {
    value.split(separator: ".").count == 3 && value.hasPrefix("eyJ")
}

private func jwtSubject(_ token: String) -> String? {
    jwtPayload(token)?["sub"] as? String
}

private func jwtExpired(_ token: String) -> Bool {
    guard let exp = jwtPayload(token)?["exp"] as? Double ?? (jwtPayload(token)?["exp"] as? Int).map(Double.init) else {
        return false
    }
    return Date().timeIntervalSince1970 > exp - 60
}

private func jwtPayload(_ token: String) -> [String: Any]? {
    let parts = token.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var text = String(parts[1])
    text += String(repeating: "=", count: (4 - text.count % 4) % 4)
    guard let data = Data(base64Encoded: text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")) else {
        return nil
    }
    return JSONValue.object(data)
}
