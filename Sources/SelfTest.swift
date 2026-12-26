import AppKit
import Darwin
import Foundation

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ next: Value) {
        lock.lock()
        value = next
        lock.unlock()
    }

    @discardableResult
    func mutate<R>(_ transform: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return transform(&value)
    }
}

private func runBlockingAsync<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = LockedBox<T?>(nil)
    Task.detached {
        let value = await operation()
        box.set(value)
        semaphore.signal()
    }
    semaphore.wait()
    return box.get()!
}

private func processAlive(_ pid: pid_t) -> Bool {
    guard pid > 0 else { return false }
    if Darwin.kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

private func waitForPIDFile(_ url: URL, timeout: TimeInterval = 2.0) -> pid_t? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let text = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(text), pid > 0 {
            return pid
        }
        usleep(20_000)
    }
    return nil
}

func runSelfTest() -> Int32 {
    var failed = 0
    func check(_ name: String, _ condition: Bool) {
        if condition {
            print("ok  \(name)")
        } else {
            print("FAIL \(name)")
            failed += 1
        }
    }

    let password = "test-password"
    let plain = "eyJhbGciOiJub25lIn0.eyJzdWIiOiJ1c2VyIn0.sig"
    let encrypted = electronEncrypt(password: password, plaintext: plain)
    let decrypted = encrypted.flatMap { electronDecrypt(password: password, ciphertext: $0) }
    check("v10 roundtrip", decrypted == plain)
    check("wrong password rejected", electronDecrypt(password: "other", ciphertext: encrypted ?? Data()) != plain)

    let cursor = UsageParsers.cursorSummary([
        "membershipType": "premium",
        "isUnlimited": false,
        "billingCycleEnd": "2026-12-01T00:00:00.000Z",
        "individualUsage": [
            "plan": [
                "autoPercentUsed": 20,
                "apiPercentUsed": 0,
                "limit": 4615,
                "remaining": 4000,
            ],
        ],
    ])
    check("cursor plan", cursor.plan == "Premium")
    check("cursor model remaining", cursor.meters.first?.remainingPercent == 80)
    check("cursor api remaining", cursor.meters.dropFirst().first?.remainingPercent == 100)
    check("cursor allowance note", cursor.notes.first == "包含额度剩余 4,000 / 4,615")

    let messageOnly = UsageParsers.cursorSummary([
        "autoModelSelectedDisplayMessage": "You've used 42% of your included total usage",
        "namedModelSelectedDisplayMessage": "You've used 7% of your included API usage",
    ])
    check("cursor message fallback", messageOnly.meters.map(\.remainingPercent) == [58, 93])

    let grok = UsageParsers.grokBot([
        "usagePercent": 0.30335861321776814,
        "hasNonZeroIncludedLimit": true,
        "grokPlanLabel": "Grok Bot Plan",
        "nextResetTimestampUtc": "2026-11-11T14:34:03.889Z",
    ])
    check("grok remaining", abs((grok.meters.first?.remainingPercent ?? 0) - 99.69664138678223) < 0.0001)
    check("grok percent text", grok.meters.first.map { UsageFormat.percent($0.remainingPercent) } == "99.7%")
    check("grok reset", grok.meters.first?.resetAt != nil)

    let noGrant = UsageParsers.grokBot(["hasNonZeroIncludedLimit": false, "usagePercent": 0])
    check("grok no grant", noGrant.error != nil && noGrant.meters.isEmpty)

    let codex = UsageParsers.codex([
        "plan_type": "plus",
        "rate_limit": [
            "allowed": false,
            "limit_reached": true,
            "primary_window": [
                "used_percent": 100,
                "limit_window_seconds": 18000,
                "reset_at": 1_794_032_904,
            ],
            "secondary_window": [
                "used_percent": 16,
                "limit_window_seconds": 604800,
                "reset_at": 1_794_619_749,
            ],
        ],
    ])
    check("codex windows", codex.meters.map(\.label) == ["5 小时", "7 天"])
    check("codex remaining", codex.meters.map { UsageFormat.percent($0.remainingPercent) } == ["0%", "84%"])
    check("codex exhausted footnote", codex.meters.first?.footnote == "已用尽")

    let pieces = BarTitle.pieces(for: codex).map(\.text)
    check("bar pieces", pieces == ["Codex", "0%", "·", "84%"])
    check("compact bar lowest window", BarTitle.pieces(for: codex, style: .compact).map(\.text) == ["Codex", "0%"])
    check("compact bar preserves failure", BarTitle.pieces(for: noGrant, style: .compact).map(\.text) == ["Grok Bot", "!"])
    check("panel remaining", codex.meters.compactMap(MeterMode.remaining.percent) == [0, 84])
    check("panel used", codex.meters.compactMap(MeterMode.used.percent) == [100, 16])
    check("panel warning thresholds", [0, 14.9, 15, 39.9, 40, 100].map(QuotaLevel.init) ==
          [.critical, .critical, .low, .low, .normal, .normal])
    check("panel shared reset", cursor.sharedReset != nil && cursor.sharedReset == cursor.meters.first?.resetAt)
    check("panel different resets", codex.sharedReset == nil)
    check("panel missing resets", noGrant.sharedReset == nil && messageOnly.sharedReset == nil)
    var partialReset = cursor
    partialReset.meters.append(Meter(label: "额外", remainingPercent: 50))
    check("panel incomplete resets", partialReset.sharedReset == nil)
    let unlimited = UsageParsers.cursorSummary(["isUnlimited": true])
    check("panel unlimited has no usage ratio", unlimited.meters.compactMap(MeterMode.used.percent).isEmpty)

    let soon = Date().addingTimeInterval(90 * 60)
    check("reset text", UsageFormat.resetText(soon).contains("1 小时"))
    check("used percent normal", abs(UsageFormat.used(remainingPercent: 73.4) - 26.6) < 0.0001)
    check("used percent clamp bounds", UsageFormat.used(remainingPercent: 120) == 0 && UsageFormat.used(remainingPercent: -5) == 100)
    check("used fraction bounds", UsageFormat.usedFraction(remainingPercent: 100) == 0 && UsageFormat.usedFraction(remainingPercent: 0) == 1 && abs(UsageFormat.usedFraction(remainingPercent: 25) - 0.75) < 0.0001)

    let kimiCode = UsageParsers.kimi([[
        "usage": [
            "limit": "2048",
            "used": "214",
            "remaining": "1834",
            "resetTime": "2026-01-09T15:23:13.716839300Z",
        ],
        "limits": [[
            "window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
            "detail": [
                "limit": "200",
                "used": "139",
                "remaining": "61",
                "resetTime": "2026-01-06T13:33:02.717Z",
            ],
        ]],
    ]], planHint: "Andante")
    check("kimi plan", kimiCode.plan == "Andante")
    check("kimi windows", kimiCode.meters.map(\.label) == ["5 小时", "每周"])
    check("kimi percents", kimiCode.meters.map { UsageFormat.percent($0.remainingPercent) } == ["30.5%", "89.6%"])
    check("kimi count footnote", kimiCode.meters.last?.footnote == "剩余 1,834 / 2,048")
    check("kimi nanosecond reset", kimiCode.meters.last?.resetAt != nil)

    let now = Date()
    let soonReset = ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))
    let kimiDesktop = UsageParsers.kimi([
        [
            "usage": ["limit": "100", "remaining": "100", "resetTime": soonReset],
        ],
        [
            "user": ["membership": ["level": "LEVEL_TRIAL"]],
            "totalQuota": [
                "limit": "100",
                "used": "57",
                "remaining": "43",
                "resetTime": "2026-11-24T00:00:00Z",
            ],
        ],
    ], planHint: "Andante", now: now)
    check("kimi drops hollow window", kimiDesktop.meters.map(\.label) == ["额度"])
    check("kimi total remaining", kimiDesktop.meters.first.map { UsageFormat.percent($0.remainingPercent) } == "43%")

    let giftNow = ISO8601DateFormatter().date(from: "2026-11-07T12:00:00Z") ?? Date()
    let gifts = UsageParsers.kimiGifts([
        "giftBalances": [
            [
                "type": "GIFT",
                "displayName": "预约用户专属加赠",
                "amountUsedRatio": 0.234,
                "expireTime": "2026-11-25T00:00:00Z",
            ],
            [
                "type": "GIFT",
                "displayName": "Expired grant",
                "amountUsedRatio": 0,
                "expireTime": "2026-10-20T00:00:00Z",
            ],
            ["type": "OTHER", "displayName": "不是赠送", "amountUsedRatio": 0.1],
        ],
    ], now: giftNow)
    let giftExpiry = JSONValue.date("2026-11-25T00:00:00Z")
    check("kimi gift label", gifts.map(\.label) == ["赠送"])
    check("kimi gift remaining", gifts.first.map { UsageFormat.percent($0.remainingPercent) } == "76.6%")
    check("kimi gift footnote", gifts.first?.footnote == ["预约用户专属加赠", giftExpiry.map(UsageFormat.expiryText)].compactMap { $0 }.joined(separator: "，"))

    let twoGifts = UsageParsers.kimiGifts([
        "giftBalances": [
            ["displayName": "邀请奖励", "amountUsedRatio": "0.5"],
            ["amountUsedRatio": 0],
        ],
    ], now: giftNow)
    check("kimi gift names", twoGifts.map(\.label) == ["邀请奖励", "赠送"])
    check("kimi gift string ratio", twoGifts.first.map { UsageFormat.percent($0.remainingPercent) } == "50%")

    let qoder = UsageParsers.qoder([
        "displayMode": "qoder",
        "qoderUsage": [
            "userType": "personal_standard",
            "totalUsagePercentage": 0.6,
            "expiresAt": 2_534_022_144_00000,
            "refreshAt": 1_767_225_600_000,
            "userQuota": [
                "total": 100,
                "used": 60,
                "remaining": 40,
                "percentage": 0.6,
                "unit": "credits",
            ],
            "addOnQuota": [
                "total": 20,
                "remaining": 5,
                "percentage": 0.75,
            ],
            "dedicatedResourcePackages": [
                [
                    "id": "gift",
                    "name": "Gift",
                    "status": "QUOTA_DETAIL_STATUS_ACTIVE",
                    "total": 100,
                    "used": 20,
                    "remaining": 80,
                    "percentage": 0.2,
                    "expiresAt": 1_795_866_963_241,
                    "displayLabels": [[
                        "dimension": "title",
                        "value": "New user gift",
                        "valueI18n": ["zh-CN": "新用户赠送"],
                    ]],
                ],
                [
                    "name": "过期包",
                    "status": "QUOTA_DETAIL_STATUS_EXPIRED",
                    "total": 50,
                    "remaining": 50,
                ],
            ],
            "isPlanQuotaProrated": true,
        ],
    ], plan: ["plan_tier_name": "Pro"])
    check("qoder plan", qoder.plan == "Pro")
    check("qoder labels", qoder.meters.map(\.label) == ["额度", "资源包", "新用户赠送"])
    check("qoder remaining", qoder.meters.map { UsageFormat.percent($0.remainingPercent) } == ["40%", "25%", "80%"])
    check("qoder gift expiry", qoder.meters.last?.resetAt != nil)
    check("qoder footnote", qoder.meters.first?.footnote == "剩余 40 / 100")
    check("qoder uses refresh time", qoder.meters.first?.resetAt != nil)
    check("qoder prorated note", qoder.notes == ["套餐额度按剩余天数折算"])

    let emptyQuota = UsageParsers.qoder([
        "displayMode": "qoder",
        "qoderUsage": [
            "isQuotaExceeded": true,
            "expiresAt": 2_534_022_144_00000,
            "userQuota": ["total": 0, "used": 0, "remaining": 0, "percentage": 0, "unit": "credits"],
        ],
    ], plan: ["plan_tier_name": "Free"])
    check("qoder empty plan", emptyQuota.plan == "Free")
    check("qoder empty remaining", emptyQuota.meters.first?.remainingPercent == 0)
    check("qoder empty footnote", emptyQuota.meters.first?.footnote == "没有包含额度")
    check("qoder empty has no reset", emptyQuota.meters.first?.resetAt == nil)
    check("panel empty plan has no usage ratio", emptyQuota.meters.compactMap(MeterMode.used.percent).isEmpty)
    var packageOnly = emptyQuota
    packageOnly.meters += qoder.meters
    check("compact bar ignores empty plan", BarTitle.pieces(for: packageOnly, style: .compact).map(\.text) == ["Qoder", "25%"])

    let fractionOnly = UsageParsers.qoder([
        "userQuota": ["percentage": 0.2],
    ])
    check("qoder fraction percentage", fractionOnly.meters.first.map { UsageFormat.percent($0.remainingPercent) } == "80%")

    let percentOnly = UsageParsers.qoder([
        "userQuota": ["percentage": 15],
    ])
    check("qoder whole percentage", percentOnly.meters.first.map { UsageFormat.percent($0.remainingPercent) } == "85%")

    let enterprise = UsageParsers.qoder(["displayMode": "enterprise"])
    check("qoder enterprise", enterprise.error != nil && enterprise.meters.isEmpty)

    let antigravity = UsageParsers.antigravity([
        "status": "SUCCESS",
        "command": [
            "name": "usage",
            "data": [
                "groups": [
                    [
                        "name": "Gemini Models",
                        "buckets": [
                            [
                                "id": "gemini-weekly",
                                "name": "Weekly Limit Remaining",
                                "window": "weekly",
                                "remaining_fraction": 0.5533767342567444,
                                "reset_time": "2026-12-13T02:58:03Z",
                            ],
                            [
                                "id": "gemini-5h",
                                "name": "Five Hour Limit Remaining",
                                "window": "5h",
                                "remaining_fraction": 0.7449890375137329,
                                "reset_time": "2026-12-07T18:31:25Z",
                            ],
                        ],
                    ],
                    [
                        "name": "Claude and GPT models",
                        "buckets": [
                            [
                                "id": "3p-weekly",
                                "name": "Weekly Limit Remaining",
                                "window": "weekly",
                                "remaining_fraction": 0,
                                "reset_time": "2026-12-12T02:19:38Z",
                            ],
                            [
                                "id": "3p-5h",
                                "name": "Five Hour Limit Remaining",
                                "window": "5h",
                                "disabled": true,
                                "remaining_fraction": 1,
                            ],
                        ],
                    ],
                ],
            ],
        ],
    ])
    check("antigravity labels", antigravity.meters.map(\.label) == ["Gemini 5h", "Gemini 周", "Claude/GPT 周"])
    check("antigravity percents", antigravity.meters.map { UsageFormat.percent($0.remainingPercent) } == ["74.5%", "55.3%", "0%"])
    check("antigravity exhausted footnote", antigravity.meters.last?.footnote == "已用尽")
    check("antigravity resets", antigravity.meters.allSatisfy { $0.resetAt != nil })
    check("antigravity bar pieces", BarTitle.pieces(for: antigravity).map(\.text) == ["Antigravity", "74.5%", "·", "55.3%", "·", "0%"])

    let agySingleGroup = UsageParsers.antigravity([
        "status": "SUCCESS",
        "command": [
            "name": "usage",
            "data": [
                "groups": [[
                    "name": "Gemini Models",
                    "buckets": [
                        ["id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.8],
                        ["id": "gemini-5h", "window": "5h", "remaining_fraction": 0.9],
                    ],
                ]],
            ],
        ],
    ])
    check("antigravity single group labels", agySingleGroup.meters.map(\.label) == ["5 小时", "7 天"])

    let agyUnauth = UsageParsers.antigravity(["status": "ERROR", "error": "unauthenticated: please sign in"])
    check("antigravity unauth error", agyUnauth.error?.contains("未登录") == true && agyUnauth.meters.isEmpty)

    let strippedEnv = ProcessEnvironment.sanitized(
        base: [
            "HTTP_PROXY": "http://127.0.0.1:58197",
            "HTTPS_PROXY": "http://127.0.0.1:58197",
            "SSL_CERT_FILE": "/tmp/missing.pem",
            "PATH": "/usr/bin:/bin",
        ],
        systemProxySettings: [:],
        home: "/Users/test")
    check("env strips stale proxy", strippedEnv["HTTP_PROXY"] == nil && strippedEnv["HTTPS_PROXY"] == nil && strippedEnv["SSL_CERT_FILE"] == nil)
    check("env prepends local bin", strippedEnv["PATH"]?.hasPrefix("/Users/test/.local/bin:") == true)

    let proxiedEnv = ProcessEnvironment.sanitized(
        base: ["HTTPS_PROXY": "http://127.0.0.1:58197"],
        systemProxySettings: [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": 7890,
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": 7890,
            "ExceptionsList": ["localhost", "127.0.0.1"],
        ],
        home: "/Users/test")
    check("env uses system proxy", proxiedEnv["HTTPS_PROXY"] == "http://127.0.0.1:7890" && proxiedEnv["HTTP_PROXY"] == "http://127.0.0.1:7890")
    check("env uses system proxy exceptions", proxiedEnv["NO_PROXY"] == "localhost,127.0.0.1")

    let isolatedEnv = ProcessEnvironment.isolatedAntigravity(
        base: [
            "HOME": "/Users/test",
            "USER": "test",
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "HTTP_PROXY": "http://127.0.0.1:58197",
            "HTTPS_PROXY": "http://127.0.0.1:58197",
            "SSL_CERT_FILE": "/tmp/missing.pem",
            "GITHUB_PERSONAL_ACCESS_TOKEN": "dummy-token-value",
            "GEMINI_API_KEY": "secret_key",
        ],
        systemProxySettings: [
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": 7890,
            "ExceptionsList": ["localhost"],
        ],
        isolatedHome: "/tmp/isolated-agy")
    check("isolated env sets isolated HOME", isolatedEnv["HOME"] == "/tmp/isolated-agy")
    check("isolated env sets minimal PATH", isolatedEnv["PATH"] == "/usr/bin:/bin")
    check("isolated env strips unrelated secrets and certs",
          isolatedEnv["SSL_CERT_FILE"] == nil
            && isolatedEnv["GITHUB_PERSONAL_ACCESS_TOKEN"] == nil
            && isolatedEnv["GEMINI_API_KEY"] == nil)
    check("isolated env uses system proxy",
          isolatedEnv["HTTPS_PROXY"] == "http://127.0.0.1:7890"
            && isolatedEnv["NO_PROXY"] == "localhost")
    check("isolated env disables CLI graphics and OSC94",
          isolatedEnv["AGY_CLI_GRAPHICS"] == "off" && isolatedEnv["AGY_CLI_OSC94"] == "off")
    check("fallback flag detection",
          AntigravityRuntime.shouldFallbackToBasicArguments(
              exitCode: 2,
              stdout: "",
              stderr: "flag provided but not defined: -no-server")
            && !AntigravityRuntime.shouldFallbackToBasicArguments(
                exitCode: 1,
                stdout: "",
                stderr: "unauthenticated: please sign in"))

    // 隔离目录与凭据最小化回归测试
    let fm = FileManager.default
    let isolationRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("quotabar-selftest-\(UUID().uuidString)", isDirectory: true)
    let fakeRealHome = isolationRoot.appendingPathComponent("real-home", isDirectory: true)
    let runtimeBase = isolationRoot.appendingPathComponent("runtime-base", isDirectory: true)
    defer { try? fm.removeItem(at: isolationRoot) }
    do {
        try fm.createDirectory(at: fakeRealHome.appendingPathComponent(".gemini/config/plugins/firebase", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeRealHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeRealHome.appendingPathComponent("Library/Keychains", isDirectory: true), withIntermediateDirectories: true)
        let originalMCP = Data("{\"mcpServers\":{\"firebase\":{\"command\":\"npx\"}}}\n".utf8)
        let realMCPURL = fakeRealHome.appendingPathComponent(".gemini/config/mcp_config.json")
        try originalMCP.write(to: realMCPURL)
        try Data("{\"hooks\":[]}".utf8).write(to: fakeRealHome.appendingPathComponent(".gemini/config/hooks.json"))
        try Data("{\"title\":{\"command\":\"echo hi\"}}".utf8).write(to: fakeRealHome.appendingPathComponent(".gemini/antigravity-cli/settings.json"))
        try Data("{\"token\":\"secret\"}".utf8).write(to: fakeRealHome.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token"))
        let realUnified = fakeRealHome.appendingPathComponent(".gemini/antigravity-unified-session")
        try Data().write(to: realUnified)

        let ctx1 = try AntigravityRuntime.prepareContext(realHome: fakeRealHome, baseDirectory: runtimeBase)
        let isoMCP = try? Data(contentsOf: ctx1.homeURL.appendingPathComponent(".gemini/config/mcp_config.json"))
        let isoAppMCP = try? Data(contentsOf: ctx1.homeURL.appendingPathComponent(".gemini/antigravity/mcp_config.json"))
        let isoPlugins = (try? fm.contentsOfDirectory(atPath: ctx1.homeURL.appendingPathComponent(".gemini/config/plugins").path)) ?? ["err"]
        let isoWork = (try? fm.contentsOfDirectory(atPath: ctx1.workingDirectoryURL.path)) ?? ["err"]
        let keychainDest = try? fm.destinationOfSymbolicLink(atPath: ctx1.homeURL.appendingPathComponent("Library/Keychains").path)
        let tsAttrs = try? fm.attributesOfItem(atPath: ctx1.homeURL.appendingPathComponent(".gemini/antigravity-cli/last_check.timestamp").path)
        let tsDate = tsAttrs?[.modificationDate] as? Date

        check("isolation uses dedicated HOME and empty work dir",
              ctx1.homeURL != fakeRealHome && ctx1.workingDirectoryURL != fakeRealHome && isoWork.isEmpty)
        check("isolation writes empty mcp_config.json",
              isoMCP == Data("{\"mcpServers\":{}}\n".utf8) && isoAppMCP == Data("{\"mcpServers\":{}}\n".utf8))
        check("isolation keeps plugins empty and strips hooks/settings",
              isoPlugins.isEmpty
                && !fm.fileExists(atPath: ctx1.homeURL.appendingPathComponent(".gemini/config/hooks.json").path)
                && !fm.fileExists(atPath: ctx1.homeURL.appendingPathComponent(".gemini/antigravity-cli/settings.json").path))
        check("isolation does not copy oauth token file",
              !fm.fileExists(atPath: ctx1.homeURL.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token").path))
        check("isolation symlinks Library/Keychains",
              keychainDest == fakeRealHome.appendingPathComponent("Library/Keychains").path)
        check("isolation syncs unified session marker when present",
              fm.fileExists(atPath: ctx1.homeURL.appendingPathComponent(".gemini/antigravity-unified-session").path))
        check("isolation touches fresh last_check.timestamp",
              tsDate.map { abs($0.timeIntervalSinceNow) < 10 } == true)
        check("isolation preserves user mcp_config.json untouched",
              (try? Data(contentsOf: realMCPURL)) == originalMCP)

        let ctx2 = try AntigravityRuntime.prepareContext(realHome: fakeRealHome, baseDirectory: runtimeBase)
        let ephemeralPath = ctx2.homeURL.path
        check("concurrent isolation falls back to ephemeral dir", ctx2.isEphemeral && ctx2.homeURL != ctx1.homeURL)
        ctx2.cleanup()
        check("ephemeral isolation dir cleaned on release", !fm.fileExists(atPath: ephemeralPath))
        ctx1.cleanup()

        try fm.removeItem(at: realUnified)
        let ctx3 = try AntigravityRuntime.prepareContext(realHome: fakeRealHome, baseDirectory: runtimeBase)
        check("isolation removes unified marker when user marker absent",
              !fm.fileExists(atPath: ctx3.homeURL.appendingPathComponent(".gemini/antigravity-unified-session").path))
        ctx3.cleanup()
    } catch {
        check("isolation setup succeeded (\(error))", false)
    }

    // 进程生命周期回归测试：超时回收孙进程、正常退出不留孤儿与不阻塞管道、取消回收、退出回收、大输出防死锁
    let procWorkDir = isolationRoot.appendingPathComponent("proc-work", isDirectory: true)
    try? fm.createDirectory(at: procWorkDir, withIntermediateDirectories: true)
    let procEnv = ["PATH": "/usr/bin:/bin", "HOME": procWorkDir.path]
    let testRegistry = ActiveProcessRegistry()

    // 1. 超时回收进程组（包括后台孙进程）
    do {
        let pidFile = procWorkDir.appendingPathComponent("timeout-grandchild.pid")
        let t0 = Date()
        let result = runBlockingAsync {
            await ManagedProcessRunner.run(
                executable: "/bin/sh",
                arguments: ["-c", "sleep 60 & echo $! > '\(pidFile.path)'; wait"],
                environment: procEnv,
                workingDirectory: procWorkDir,
                timeout: 0.35,
                gracePeriod: 0.2,
                registry: testRegistry)
        }
        let elapsed = Date().timeIntervalSince(t0)
        let grandchildPID = waitForPIDFile(pidFile, timeout: 0.2) ?? 0
        usleep(50_000)
        check("process timeout marks timedOut and finishes promptly", result.timedOut && elapsed < 2.5)
        check("process timeout kills grandchild in process group", grandchildPID > 0 && !processAlive(grandchildPID))
        check("process timeout unregisters active group", testRegistry.activeCount == 0)
    }

    // 2. 父进程正常退出但孙进程仍占用 stdout/stderr 管道：不挂死且不留孤儿
    do {
        let pidFile = procWorkDir.appendingPathComponent("orphan-grandchild.pid")
        let t0 = Date()
        let result = runBlockingAsync {
            await ManagedProcessRunner.run(
                executable: "/bin/sh",
                arguments: ["-c", "sleep 60 & echo $! > '\(pidFile.path)'; echo done"],
                environment: procEnv,
                workingDirectory: procWorkDir,
                timeout: 5.0,
                gracePeriod: 0.2,
                registry: testRegistry)
        }
        let elapsed = Date().timeIntervalSince(t0)
        let grandchildPID = waitForPIDFile(pidFile, timeout: 0.2) ?? 0
        usleep(50_000)
        check("normal exit with leaky grandchild does not hang on pipe EOF",
              !result.timedOut && result.exitCode == 0 && result.stdout.contains("done") && elapsed < 2.5)
        check("normal exit cleans up surviving grandchild", grandchildPID > 0 && !processAlive(grandchildPID))
        check("normal exit unregisters active group", testRegistry.activeCount == 0)
    }

    // 3. Task 取消立即回收子进程组
    do {
        let pidFile = procWorkDir.appendingPathComponent("cancel-grandchild.pid")
        let t0 = Date()
        let result = runBlockingAsync {
            let task = Task {
                await ManagedProcessRunner.run(
                    executable: "/bin/sh",
                    arguments: ["-c", "sleep 60 & echo $! > '\(pidFile.path)'; sleep 60"],
                    environment: procEnv,
                    workingDirectory: procWorkDir,
                    timeout: 10.0,
                    gracePeriod: 0.2,
                    registry: testRegistry)
            }
            _ = waitForPIDFile(pidFile, timeout: 2.0)
            task.cancel()
            return await task.value
        }
        let elapsed = Date().timeIntervalSince(t0)
        let grandchildPID = waitForPIDFile(pidFile, timeout: 0.2) ?? 0
        usleep(50_000)
        check("task cancellation aborts process promptly", result.cancelled && elapsed < 2.5)
        check("task cancellation kills grandchild", grandchildPID > 0 && !processAlive(grandchildPID))
        check("task cancellation unregisters active group", testRegistry.activeCount == 0)
    }

    // 4. 应用退出（ActiveProcessRegistry.terminateAll）立即回收全部子进程组
    do {
        let pidFile = procWorkDir.appendingPathComponent("quit-grandchild.pid")
        let t0 = Date()
        let result = runBlockingAsync {
            let task = Task {
                await ManagedProcessRunner.run(
                    executable: "/bin/sh",
                    arguments: ["-c", "sleep 60 & echo $! > '\(pidFile.path)'; sleep 60"],
                    environment: procEnv,
                    workingDirectory: procWorkDir,
                    timeout: 10.0,
                    gracePeriod: 0.2,
                    registry: testRegistry)
            }
            _ = waitForPIDFile(pidFile, timeout: 2.0)
            let regDeadline = Date().addingTimeInterval(1.0)
            while testRegistry.activeCount == 0 && Date() < regDeadline {
                usleep(10_000)
            }
            testRegistry.terminateAll(gracePeriod: 0.2)
            return await task.value
        }
        let elapsed = Date().timeIntervalSince(t0)
        let grandchildPID = waitForPIDFile(pidFile, timeout: 0.2) ?? 0
        usleep(50_000)
        check("registry terminateAll stops active process tree", elapsed < 2.5 && result.exitCode != 0)
        check("registry terminateAll kills grandchild", grandchildPID > 0 && !processAlive(grandchildPID))
        check("registry empty after terminateAll", testRegistry.activeCount == 0)
    }

    // 5. 大量 stdout + stderr 并发输出不发生管道死锁
    do {
        let result = runBlockingAsync {
            await ManagedProcessRunner.run(
                executable: "/bin/sh",
                arguments: ["-c", "head -c 262144 /dev/zero | tr '\\0' 'A'; head -c 262144 /dev/zero | tr '\\0' 'B' >&2"],
                environment: procEnv,
                workingDirectory: procWorkDir,
                timeout: 5.0,
                registry: testRegistry)
        }
        check("large stdout and stderr do not deadlock",
              !result.timedOut && result.exitCode == 0 && result.stdout.count == 262_144 && result.stderr.count == 262_144)
    }

    // Single-flight 并发合并、指数退避、手动绕过退避、过期数据保留回归测试
    do {
        let clock = LockedBox(Date(timeIntervalSince1970: 1_800_000_000))
        let coordinator = ProviderFetchCoordinator(baseBackoff: 360, maxBackoff: 1_800, now: { clock.get() })
        let calls = LockedBox(0)

        let concurrentResults = runBlockingAsync {
            await withTaskGroup(of: ProviderReading.self) { group in
                for _ in 0..<10 {
                    group.addTask {
                        await coordinator.fetch(provider: .antigravity, manual: false) {
                            calls.mutate { $0 += 1 }
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            return ProviderReading(
                                name: "Antigravity",
                                plan: nil,
                                meters: [Meter(label: "Gemini 5h", remainingPercent: 80)],
                                notes: [],
                                error: nil)
                        }
                    }
                }
                var out: [ProviderReading] = []
                for await item in group { out.append(item) }
                return out
            }
        }
        check("single-flight coalesces 10 concurrent fetches into 1",
              calls.get() == 1 && concurrentResults.count == 10 && concurrentResults.allSatisfy { $0.meters.first?.remainingPercent == 80 })

        // 第 1 次失败：保留上次 80% 额度并标记 staleAt
        let successTime = clock.get()
        clock.set(successTime.addingTimeInterval(180))
        let failedFirst = runBlockingAsync {
            await coordinator.fetch(provider: .antigravity, manual: false) {
                calls.mutate { $0 += 1 }
                return .failed("Antigravity", "读取用量超时")
            }
        }
        check("failure retains previous meters and marks stale",
              failedFirst.isStale
                && failedFirst.staleAt == successTime
                && failedFirst.meters.first?.remainingPercent == 80
                && failedFirst.error == "读取用量超时")
        check("stale tooltip includes stale reason",
              BarTitle.tooltip(for: [failedFirst]).contains("数据已过期"))

        // 退避窗口内（+180s < 360s）的自动刷新应跳过底层调用
        clock.set(successTime.addingTimeInterval(360))
        let skipped = runBlockingAsync {
            await coordinator.fetch(provider: .antigravity, manual: false) {
                calls.mutate { $0 += 1 }
                return .failed("Antigravity", "不应调用")
            }
        }
        check("automatic refresh honors backoff window", calls.get() == 2 && skipped.isStale && skipped.error == "读取用量超时")

        // 手动刷新绕过退避窗口，若仍失败则退避翻倍至 720s
        let manualFail = runBlockingAsync {
            await coordinator.fetch(provider: .antigravity, manual: true) {
                calls.mutate { $0 += 1 }
                return .failed("Antigravity", "网络请求失败")
            }
        }
        check("manual refresh bypasses backoff", calls.get() == 3 && manualFail.isStale && manualFail.error == "网络请求失败")

        // 500s 后仍处于 720s 退避内，自动刷新跳过
        clock.set(successTime.addingTimeInterval(360 + 500))
        _ = runBlockingAsync {
            await coordinator.fetch(provider: .antigravity, manual: false) {
                calls.mutate { $0 += 1 }
                return .failed("Antigravity", "不应调用")
            }
        }
        check("exponential backoff doubles after consecutive failure", calls.get() == 3)

        // 721s 后退避到期，恢复成功并清除 stale 状态
        clock.set(successTime.addingTimeInterval(360 + 721))
        let recovered = runBlockingAsync {
            await coordinator.fetch(provider: .antigravity, manual: false) {
                calls.mutate { $0 += 1 }
                return ProviderReading(
                    name: "Antigravity",
                    plan: nil,
                    meters: [Meter(label: "Gemini 5h", remainingPercent: 75)],
                    notes: [],
                    error: nil)
            }
        }
        let finalState = runBlockingAsync { await coordinator.stateSnapshot(for: .antigravity) }
        check("recovery clears stale flag and resets backoff",
              calls.get() == 4
                && !recovered.isStale
                && recovered.error == nil
                && recovered.meters.first?.remainingPercent == 75
                && finalState.consecutiveFailures == 0
                && finalState.nextAllowedAttempt == nil)
    }

    var visibility = ProviderVisibility()
    check("visibility default all visible", visibility.visibleProviders == Provider.allCases && !visibility.hasHidden)
    let kimiVisibleAfterToggle = visibility.toggle(.kimi)
    check("visibility hide kimi", !kimiVisibleAfterToggle && !visibility.isVisible(.kimi) && visibility.hasHidden)
    check("visibility excludes kimi", visibility.visibleProviders == [.cursor, .grokBot, .codex, .qoder, .antigravity])
    let filteredReadings = visibility.filter([cursor, grok, codex, kimiCode, qoder, antigravity])
    check("visibility filter readings", filteredReadings.map(\.name) == ["Cursor", "Grok Bot", "Codex", "Qoder", "Antigravity"])

    let testSuite = "com.hanzhang.quotabar.selftest.\(UUID().uuidString)"
    if let defaults = UserDefaults(suiteName: testSuite) {
        visibility.save(to: defaults)
        var loaded = ProviderVisibility.load(from: defaults)
        check("visibility persistence roundtrip", loaded == visibility)
        defaults.set(["kimi", "unknown_provider"], forKey: ProviderVisibility.defaultsKey)
        loaded = ProviderVisibility.load(from: defaults)
        check("visibility ignores unknown ids", loaded.hidden == [.kimi])
        loaded.showAll()
        loaded.save(to: defaults)
        check("visibility showAll clears hidden", ProviderVisibility.load(from: defaults).visibleProviders == Provider.allCases)
        defaults.removePersistentDomain(forName: testSuite)
    } else {
        check("visibility test suite created", false)
    }

    var allHidden = ProviderVisibility(hidden: Set(Provider.allCases))
    check("visibility all hidden", allHidden.visibleProviders.isEmpty && allHidden.hasHidden)
    allHidden.toggle(.kimi)
    check("visibility restore single provider", allHidden.visibleProviders == [.kimi])

    let styleSuite = "com.hanzhang.quotabar.styletest.\(UUID().uuidString)"
    if let defaults = UserDefaults(suiteName: styleSuite) {
        check("display style defaults to icon", BarDisplayStyle.load(from: defaults) == .icon)
        BarDisplayStyle.text.save(to: defaults)
        check("display style persists text", BarDisplayStyle.load(from: defaults) == .text)
        BarDisplayStyle.icon.save(to: defaults)
        check("display style persists icon", BarDisplayStyle.load(from: defaults) == .icon)
        BarDisplayStyle.compact.save(to: defaults)
        check("display style persists compact", BarDisplayStyle.load(from: defaults) == .compact)
        defaults.set("invalid", forKey: BarDisplayStyle.defaultsKey)
        check("display style ignores invalid value", BarDisplayStyle.load(from: defaults) == .icon)
        defaults.removePersistentDomain(forName: styleSuite)
    } else {
        check("display style test suite created", false)
    }

    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let iconsDir = executable
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Resources/Icons")
    for provider in Provider.allCases {
        let iconURL = iconsDir.appendingPathComponent("\(provider.rawValue).png")
        let image = NSImage(contentsOf: iconURL)
        check("bundled icon \(provider.rawValue)", image != nil && (image?.size.width ?? 0) > 0)
    }

    if failed == 0 {
        print("self-test passed")
        return 0
    }
    print("\(failed) failed")
    return 1
}
