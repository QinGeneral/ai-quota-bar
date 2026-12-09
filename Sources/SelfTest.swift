import AppKit
import Foundation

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
