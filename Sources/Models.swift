import Foundation

enum Provider: String, CaseIterable, Hashable {
    case cursor
    case grokBot = "grok_bot"
    case codex
    case kimi
    case qoder
    case antigravity

    var displayName: String {
        switch self {
        case .cursor: return "Cursor"
        case .grokBot: return "Grok Bot"
        case .codex: return "Codex"
        case .kimi: return "Kimi"
        case .qoder: return "Qoder"
        case .antigravity: return "Antigravity"
        }
    }

    init?(displayName: String) {
        guard let match = Self.allCases.first(where: { $0.displayName == displayName }) else {
            return nil
        }
        self = match
    }
}

struct ProviderVisibility: Equatable {
    static let defaultsKey = "hiddenProviders"

    private(set) var hidden: Set<Provider>

    init(hidden: Set<Provider> = []) {
        self.hidden = hidden
    }

    static func load(from defaults: UserDefaults = .standard) -> ProviderVisibility {
        let raw = defaults.stringArray(forKey: defaultsKey) ?? []
        return ProviderVisibility(hidden: Set(raw.compactMap(Provider.init(rawValue:))))
    }

    func save(to defaults: UserDefaults = .standard) {
        let raw = Provider.allCases.filter { hidden.contains($0) }.map(\.rawValue)
        defaults.set(raw, forKey: Self.defaultsKey)
    }

    func isVisible(_ provider: Provider) -> Bool {
        !hidden.contains(provider)
    }

    var visibleProviders: [Provider] {
        Provider.allCases.filter { !hidden.contains($0) }
    }

    var hasHidden: Bool {
        !hidden.isEmpty
    }

    mutating func setVisible(_ provider: Provider, _ visible: Bool) {
        if visible {
            hidden.remove(provider)
        } else {
            hidden.insert(provider)
        }
    }

    @discardableResult
    mutating func toggle(_ provider: Provider) -> Bool {
        let nowVisible = !isVisible(provider)
        setVisible(provider, nowVisible)
        return nowVisible
    }

    mutating func showAll() {
        hidden.removeAll()
    }

    func filter(_ readings: [ProviderReading]) -> [ProviderReading] {
        readings.filter { reading in
            guard let provider = Provider(displayName: reading.name) else { return true }
            return isVisible(provider)
        }
    }
}

enum BarDisplayStyle: String, CaseIterable, Equatable {
    case icon
    case text
    case compact

    static let defaultsKey = "barDisplayStyle"

    var displayName: String {
        switch self {
        case .icon: return "图标"
        case .text: return "文字"
        case .compact: return "精简"
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> BarDisplayStyle {
        guard let raw = defaults.string(forKey: defaultsKey),
              let parsed = BarDisplayStyle(rawValue: raw) else {
            return .icon
        }
        return parsed
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

struct Meter: Equatable {
    var label: String
    /// 剩余比例，0...100。
    var remainingPercent: Double
    var resetAt: Date?
    var footnote: String?

    // 无配额或不限量时，不能用 100 - 剩余量推断消耗。
    var isUnmetered: Bool {
        footnote == "没有包含额度" || footnote == "不限量"
    }
}

enum QuotaLevel {
    case normal, low, critical

    init(remaining: Double) {
        self = remaining < 15 ? .critical : (remaining < 40 ? .low : .normal)
    }
}

enum MeterMode: String, CaseIterable {
    case remaining, used

    var title: String { self == .remaining ? "剩余" : "已用" }

    func percent(for meter: Meter) -> Double? {
        guard !meter.isUnmetered else { return nil }
        return self == .remaining ? meter.remainingPercent : UsageFormat.used(remainingPercent: meter.remainingPercent)
    }
}

struct ProviderReading: Equatable {
    var name: String
    var plan: String?
    var meters: [Meter]
    var notes: [String]
    var error: String?
    var staleAt: Date? = nil

    var isStale: Bool {
        staleAt != nil
    }

    var sharedReset: Date? {
        guard let first = meters.first?.resetAt,
              meters.allSatisfy({ meter in
                  guard let date = meter.resetAt else { return false }
                  return abs(date.timeIntervalSince(first)) < 1
              }) else { return nil }
        return first
    }

    static func failed(_ name: String, _ error: String) -> ProviderReading {
        ProviderReading(name: name, plan: nil, meters: [], notes: [], error: error, staleAt: nil)
    }

    static func stale(from previous: ProviderReading, updatedAt: Date, error: String) -> ProviderReading {
        ProviderReading(
            name: previous.name,
            plan: previous.plan,
            meters: previous.meters,
            notes: previous.notes,
            error: error,
            staleAt: updatedAt)
    }
}

enum UsageFormat {
    static func remaining(usedPercent: Double) -> Double {
        min(100, max(0, 100 - usedPercent))
    }

    static func used(remainingPercent: Double) -> Double {
        min(100, max(0, 100 - remainingPercent))
    }

    static func usedFraction(remainingPercent: Double) -> Double {
        used(remainingPercent: remainingPercent) / 100.0
    }

    static func percent(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        if abs(rounded - rounded.rounded()) < 0.001 {
            return "\(Int(rounded.rounded()))%"
        }
        return String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), rounded)
    }

    static func count(_ value: Double) -> String {
        if abs(value - value.rounded()) < 0.001 {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.usesGroupingSeparator = true
            formatter.groupingSeparator = ","
            formatter.groupingSize = 3
            return formatter.string(from: NSNumber(value: Int(value.rounded()))) ?? "\(Int(value.rounded()))"
        }
        return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    static func windowLabel(seconds: Double) -> String {
        switch Int(seconds.rounded()) {
        case 18_000: return "5 小时"
        case 604_800: return "7 天"
        default:
            if seconds >= 86_400 { return "\(max(1, Int((seconds / 86_400).rounded()))) 天" }
            if seconds >= 3_600 { return "\(max(1, Int((seconds / 3_600).rounded()))) 小时" }
            return "\(max(1, Int((seconds / 60).rounded()))) 分钟"
        }
    }

    static func resetText(_ date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 60 { return "即将重置" }
        if seconds < 3_600 {
            return "\(Int(ceil(seconds / 60))) 分钟后重置"
        }
        if seconds < 48 * 3_600 {
            let hours = Int(seconds / 3_600)
            let minutes = Int(seconds.truncatingRemainder(dividingBy: 3_600) / 60)
            if hours < 24 {
                return minutes > 0 ? "\(hours) 小时 \(minutes) 分后重置" : "\(hours) 小时后重置"
            }
            let days = hours / 24
            let rest = hours % 24
            return rest > 0 ? "\(days) 天 \(rest) 小时后重置" : "\(days) 天后重置"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = .current
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date) + " 重置"
    }

    static func expiryText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = .current
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date) + " 到期"
    }

    static func planName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "premium": return "Premium"
        case "pro", "pro_plus", "proplus": return raw.lowercased().contains("plus") ? "Pro+" : "Pro"
        case "plus": return "Plus"
        case "ultra": return "Ultra"
        case "free": return "Free"
        case "team": return "Team"
        case "enterprise", "business": return "Enterprise"
        default: return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }
}

enum JSONValue {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        return number.doubleValue
    }

    static func flag(_ value: Any?) -> Bool? {
        value as? Bool
    }

    static func string(_ value: Any?) -> String? {
        value as? String
    }

    /// 数字，或接口里用字符串表示的数字。
    static func quantity(_ value: Any?) -> Double? {
        if let number = number(value) { return number }
        if let text = string(value)?.trimmingCharacters(in: .whitespaces), let parsed = Double(text) {
            return parsed
        }
        return nil
    }

    static func object(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    static func date(_ value: Any?) -> Date? {
        guard var text = string(value) else { return nil }
        // 有的接口给出纳秒。ISO8601 只接受毫秒，多出来的小数位要先截掉。
        if let dot = text.firstIndex(of: ".") {
            let afterDot = text.index(after: dot)
            if let zone = text[afterDot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }),
               text.distance(from: afterDot, to: zone) > 3 {
                let keep = text.index(dot, offsetBy: 4)
                text = String(text[..<keep]) + String(text[zone...])
            }
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}

enum UsageParsers {
    static func cursorSummary(_ json: [String: Any]) -> ProviderReading {
        let plan = UsageFormat.planName(JSONValue.string(json["membershipType"]))
        let reset = JSONValue.date(json["billingCycleEnd"])
        if JSONValue.flag(json["isUnlimited"]) == true {
            return ProviderReading(
                name: "Cursor",
                plan: plan,
                meters: [Meter(label: "额度", remainingPercent: 100, resetAt: reset, footnote: "不限量")],
                notes: [],
                error: nil)
        }

        var meters: [Meter] = []
        var notes: [String] = []
        let planUsage = JSONValue.object(JSONValue.object(json["individualUsage"])?["plan"])
        if let auto = JSONValue.number(planUsage?["autoPercentUsed"]) {
            meters.append(Meter(label: "模型", remainingPercent: UsageFormat.remaining(usedPercent: auto), resetAt: reset, footnote: nil))
        }
        if let api = JSONValue.number(planUsage?["apiPercentUsed"]) {
            meters.append(Meter(label: "API", remainingPercent: UsageFormat.remaining(usedPercent: api), resetAt: reset, footnote: nil))
        }
        if meters.isEmpty {
            if let auto = percent(in: JSONValue.string(json["autoModelSelectedDisplayMessage"])) {
                meters.append(Meter(label: "模型", remainingPercent: UsageFormat.remaining(usedPercent: auto), resetAt: reset, footnote: nil))
            }
            if let api = percent(in: JSONValue.string(json["namedModelSelectedDisplayMessage"])) {
                meters.append(Meter(label: "API", remainingPercent: UsageFormat.remaining(usedPercent: api), resetAt: reset, footnote: nil))
            }
        }
        if let limit = JSONValue.number(planUsage?["limit"]), limit > 0,
           let left = JSONValue.number(planUsage?["remaining"]) {
            notes.append("包含额度剩余 \(UsageFormat.count(left)) / \(UsageFormat.count(limit))")
        }
        let onDemand = JSONValue.object(JSONValue.object(json["individualUsage"])?["onDemand"])
        if JSONValue.flag(onDemand?["enabled"]) == true, let used = JSONValue.number(onDemand?["used"]), used > 0 {
            notes.append("按量已用 \(UsageFormat.count(used))")
        }
        guard !meters.isEmpty else {
            return .failed("Cursor", "用量接口没有返回可用的额度")
        }
        return ProviderReading(name: "Cursor", plan: plan, meters: meters, notes: notes, error: nil)
    }

    static func grokBot(_ json: [String: Any]) -> ProviderReading {
        let plan = UsageFormat.planName(JSONValue.string(json["grokPlanLabel"])) ?? "Grok Bot"
        if JSONValue.flag(json["usesPooledEnterpriseAllowance"]) == true {
            return .failed("Grok Bot", "当前是企业共享额度，没有个人余量")
        }
        if JSONValue.flag(json["includedLimitZero"]) == true || JSONValue.flag(json["hasNonZeroIncludedLimit"]) == false {
            return .failed("Grok Bot", "这个账号没有 Grok Bot 包含额度")
        }
        guard let used = JSONValue.number(json["usagePercent"]) else {
            return .failed("Grok Bot", "用量接口没有返回本周额度")
        }
        var notes: [String] = []
        if used >= 100, JSONValue.flag(json["hasAvailableUsage"]) == true {
            notes.append("包含额度已用尽，按量仍可用")
        }
        return ProviderReading(
            name: "Grok Bot",
            plan: plan,
            meters: [Meter(
                label: "本周",
                remainingPercent: UsageFormat.remaining(usedPercent: used),
                resetAt: JSONValue.date(json["nextResetTimestampUtc"]),
                footnote: used >= 100 ? "已用尽" : nil)],
            notes: notes,
            error: nil)
    }

    static func codex(_ json: [String: Any]) -> ProviderReading {
        let plan = UsageFormat.planName(JSONValue.string(json["plan_type"]))
        let rate = JSONValue.object(json["rate_limit"]) ?? [:]
        var meters: [Meter] = []
        if let window = JSONValue.object(rate["primary_window"]), let meter = codexMeter(window, fallback: "当前窗口") {
            meters.append(meter)
        }
        if let window = JSONValue.object(rate["secondary_window"]), let meter = codexMeter(window, fallback: "更长窗口") {
            meters.append(meter)
        }
        guard !meters.isEmpty else {
            return .failed("Codex", "用量接口没有返回额度窗口")
        }
        var notes: [String] = []
        if JSONValue.flag(rate["allowed"]) == false, meters.allSatisfy({ $0.remainingPercent > 0 }) {
            notes.append("账号当前不可用")
        }
        if let credits = JSONValue.object(json["credits"]),
           JSONValue.flag(credits["has_credits"]) == true,
           JSONValue.flag(credits["unlimited"]) != true,
           let balance = JSONValue.string(credits["balance"]),
           let amount = Double(balance), amount > 0 {
            notes.append("充值余额 \(balance)")
        }
        return ProviderReading(name: "Codex", plan: plan, meters: meters, notes: notes, error: nil)
    }

    private static func codexMeter(_ window: [String: Any], fallback: String) -> Meter? {
        guard let used = JSONValue.number(window["used_percent"]) else { return nil }
        let seconds = JSONValue.number(window["limit_window_seconds"]) ?? 0
        let label = seconds > 0 ? UsageFormat.windowLabel(seconds: seconds) : fallback
        let reset = JSONValue.number(window["reset_at"]).map { Date(timeIntervalSince1970: $0) }
        return Meter(
            label: label,
            remainingPercent: UsageFormat.remaining(usedPercent: used),
            resetAt: reset,
            footnote: used >= 100 ? "已用尽" : nil)
    }

    static func kimi(_ payloads: [[String: Any]], planHint: String?, now: Date = Date()) -> ProviderReading {
        struct Candidate {
            var meter: Meter
            var hollow: Bool
        }
        var candidates: [Candidate] = []
        var membership: String?
        for json in payloads {
            if membership == nil {
                membership = JSONValue.string(JSONValue.object(JSONValue.object(json["user"])?["membership"])?["level"])
            }
            if let limits = json["limits"] as? [Any] {
                for item in limits {
                    guard let entry = JSONValue.object(item), let detail = JSONValue.object(entry["detail"]) else { continue }
                    let window = JSONValue.object(entry["window"])
                    let label = kimiWindowLabel(window) ?? "窗口"
                    if let parsed = kimiCountMeter(label: label, detail: detail) {
                        candidates.append(Candidate(meter: parsed.meter, hollow: parsed.hollow))
                    }
                }
            }
            if let usage = JSONValue.object(json["usage"]),
               let parsed = kimiCountMeter(label: kimiUsageLabel(usage, now: now), detail: usage) {
                candidates.append(Candidate(meter: parsed.meter, hollow: parsed.hollow))
            }
            if let total = JSONValue.object(json["totalQuota"]),
               let parsed = kimiCountMeter(label: "额度", detail: total) {
                candidates.append(Candidate(meter: parsed.meter, hollow: parsed.hollow))
            }
        }
        if candidates.contains(where: { !$0.hollow }) {
            candidates.removeAll { $0.hollow }
        }
        var meters: [Meter] = []
        for candidate in candidates {
            let meter = candidate.meter
            let duplicate = meters.contains { existing in
                existing.label == meter.label
                    && abs(existing.remainingPercent - meter.remainingPercent) < 0.2
                    && abs((existing.resetAt?.timeIntervalSince1970 ?? 0) - (meter.resetAt?.timeIntervalSince1970 ?? 0)) < 2
            }
            if !duplicate { meters.append(meter) }
        }
        guard !meters.isEmpty else {
            return .failed("Kimi", "用量接口没有返回可用的额度")
        }
        let plan = UsageFormat.planName(planHint) ?? kimiMembershipName(membership)
        return ProviderReading(name: "Kimi", plan: plan, meters: meters, notes: [], error: nil)
    }

    /// 会员统计里的赠送额度。`amountUsedRatio` 是已用比例，过期的不再显示。
    static func kimiGifts(_ json: [String: Any], now: Date = Date()) -> [Meter] {
        guard let items = json["giftBalances"] as? [Any] else { return [] }
        struct Gift {
            var name: String?
            var remainingPercent: Double
            var expiry: Date?
        }
        var gifts: [Gift] = []
        for item in items {
            guard let gift = JSONValue.object(item) else { continue }
            if let type = JSONValue.string(gift["type"]), type != "GIFT" { continue }
            guard let used = JSONValue.quantity(gift["amountUsedRatio"]) else { continue }
            let expiry = JSONValue.date(gift["expireTime"])
            if let expiry, expiry <= now { continue }
            let usedPercent = min(100, max(0, used <= 1 ? used * 100 : used))
            let name = JSONValue.string(gift["displayName"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            gifts.append(Gift(
                name: (name?.isEmpty == false) ? name : nil,
                remainingPercent: UsageFormat.remaining(usedPercent: usedPercent),
                expiry: expiry))
        }
        return gifts.map { gift in
            var parts: [String] = []
            if gifts.count == 1, let name = gift.name, name != "赠送" {
                parts.append(name)
            }
            if let expiry = gift.expiry {
                parts.append(UsageFormat.expiryText(expiry))
            }
            let label = gifts.count > 1 ? (gift.name ?? "赠送") : "赠送"
            return Meter(
                label: label,
                remainingPercent: gift.remainingPercent,
                resetAt: nil,
                footnote: parts.isEmpty ? nil : parts.joined(separator: "，"))
        }
    }

    private static func kimiCountMeter(label: String, detail: [String: Any]) -> (meter: Meter, hollow: Bool)? {
        let limit = JSONValue.quantity(detail["limit"])
        let remaining = JSONValue.quantity(detail["remaining"])
        let used = JSONValue.quantity(detail["used"])
        guard let percent = kimiRemainingPercent(limit: limit, remaining: remaining, used: used) else { return nil }
        var footnote: String?
        if percent <= 0 {
            footnote = "已用尽"
        } else if let limit, let remaining, abs(limit - 100) > 0.001 {
            footnote = "剩余 \(UsageFormat.count(remaining)) / \(UsageFormat.count(limit))"
        }
        let meter = Meter(
            label: label,
            remainingPercent: percent,
            resetAt: JSONValue.date(detail["resetTime"]),
            footnote: footnote)
        let hollow = used == nil && percent >= 99.95
        return (meter, hollow)
    }

    private static func kimiRemainingPercent(limit: Double?, remaining: Double?, used: Double?) -> Double? {
        if let limit, limit > 0, let remaining {
            return min(100, max(0, remaining / limit * 100))
        }
        if let limit, limit > 0, let used {
            return min(100, max(0, (limit - used) / limit * 100))
        }
        return nil
    }

    private static func kimiUsageLabel(_ usage: [String: Any], now: Date) -> String {
        guard let reset = JSONValue.date(usage["resetTime"]) else { return "每周" }
        let distance = reset.timeIntervalSince(now)
        return distance > 0 && distance < 8 * 3_600 ? "短时" : "每周"
    }

    private static func kimiWindowLabel(_ window: [String: Any]?) -> String? {
        guard let duration = JSONValue.quantity(window?["duration"]), duration > 0 else { return nil }
        let unit = JSONValue.string(window?["timeUnit"]) ?? "TIME_UNIT_MINUTE"
        let seconds: Double
        switch unit {
        case "TIME_UNIT_SECOND": seconds = duration
        case "TIME_UNIT_HOUR": seconds = duration * 3_600
        case "TIME_UNIT_DAY": seconds = duration * 86_400
        default: seconds = duration * 60
        }
        return UsageFormat.windowLabel(seconds: seconds)
    }

    private static func kimiMembershipName(_ level: String?) -> String? {
        switch level {
        case "LEVEL_TRIAL": return "试用"
        case "LEVEL_FREE": return "免费"
        case nil: return nil
        default:
            let trimmed = level?.replacingOccurrences(of: "LEVEL_", with: "") ?? ""
            return trimmed.isEmpty ? nil : trimmed.prefix(1).uppercased() + trimmed.dropFirst().lowercased()
        }
    }

    static func qoder(_ json: [String: Any], plan: [String: Any]? = nil) -> ProviderReading {
        let mode = JSONValue.string(json["displayMode"])
        let payload = JSONValue.object(json["qoderUsage"])
            ?? (JSONValue.object(json["userQuota"]) != nil || JSONValue.number(json["totalUsagePercentage"]) != nil ? json : nil)
        guard let payload else {
            if mode == "enterprise" {
                return .failed("Qoder", "当前是企业共享额度，没有个人余量")
            }
            return .failed("Qoder", "用量接口没有返回可用的额度")
        }

        let reset = qoderTimestamp(payload["refreshAt"]) ?? qoderTimestamp(payload["expiresAt"])
        var meters: [Meter] = []
        if let quota = JSONValue.object(payload["userQuota"]) {
            meters.append(qoderBucket("额度", quota, reset: reset, emptyFootnote: "没有包含额度"))
        }
        if let addOn = JSONValue.object(payload["addOnQuota"]),
           let total = JSONValue.quantity(addOn["total"]), total > 0 {
            meters.append(qoderBucket("资源包", addOn, reset: qoderTimestamp(addOn["expiresAt"]), emptyFootnote: nil))
        }
        if let items = payload["dedicatedResourcePackages"] as? [Any] {
            for item in items {
                guard let pack = JSONValue.object(item), qoderPackageVisible(pack) else { continue }
                meters.append(qoderBucket(
                    qoderPackageTitle(pack),
                    pack,
                    reset: qoderTimestamp(pack["expiresAt"]),
                    emptyFootnote: nil))
            }
        }
        if let org = JSONValue.object(payload["orgResourcePackage"]),
           JSONValue.flag(org["available"]) != false,
           let cap = JSONValue.quantity(org["cap"]) ?? JSONValue.quantity(org["total"]), cap > 0 {
            meters.append(qoderBucket("组织", org, reset: reset, emptyFootnote: nil))
        }
        guard !meters.isEmpty else {
            return .failed("Qoder", "用量接口没有返回可用的额度")
        }
        var notes: [String] = []
        if JSONValue.flag(payload["isPlanQuotaProrated"]) == true {
            notes.append("套餐额度按剩余天数折算")
        }
        let planName = UsageFormat.planName(JSONValue.string(plan?["plan_tier_name"]))
        return ProviderReading(name: "Qoder", plan: planName, meters: meters, notes: notes, error: nil)
    }

    /// 过期、停用、退款，或总量为 0 的专属包不显示。用尽的仍保留，避免把它当成没有这个包。
    private static func qoderPackageVisible(_ pack: [String: Any]) -> Bool {
        if JSONValue.flag(pack["available"]) == false { return false }
        let status = (JSONValue.string(pack["status"]) ?? "").uppercased()
        if status.contains("EXPIRED") || status.contains("SUSPENDED") || status.contains("REFUND") {
            return false
        }
        let total = JSONValue.quantity(pack["total"]) ?? JSONValue.quantity(pack["cap"]) ?? 0
        return total > 0
    }

    private static func qoderPackageTitle(_ pack: [String: Any]) -> String {
        if let labels = pack["displayLabels"] as? [Any] {
            for item in labels {
                guard let label = JSONValue.object(item),
                      JSONValue.string(label["dimension"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "title" else { continue }
                let i18n = JSONValue.object(label["valueI18n"])
                for key in ["zh-CN", "zh-Hans", "zh"] {
                    if let text = JSONValue.string(i18n?[key])?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        return text
                    }
                }
                if let text = JSONValue.string(label["value"])?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    return text
                }
            }
        }
        if let name = JSONValue.string(pack["name"])?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return "专属"
    }

    /// `percentage` 在 Qoder 界面里会再乘 100，所以不大于 1 时按比例；大于 1 时按百分数。有剩余和总量时以这两个数为准。
    private static func qoderBucket(_ label: String, _ detail: [String: Any], reset: Date?, emptyFootnote: String?) -> Meter {
        let total = JSONValue.quantity(detail["total"]) ?? JSONValue.quantity(detail["cap"])
        let remaining = JSONValue.quantity(detail["remaining"])
        if let total, total <= 0 {
            return Meter(label: label, remainingPercent: 0, resetAt: reset, footnote: emptyFootnote ?? "没有包含额度")
        }
        let percent: Double
        if let total, total > 0, let remaining {
            percent = min(100, max(0, remaining / total * 100))
        } else if let used = JSONValue.quantity(detail["percentage"]) {
            let usedPercent = used <= 1 ? used * 100 : used
            percent = UsageFormat.remaining(usedPercent: usedPercent)
        } else {
            percent = 0
        }
        var footnote: String?
        if percent <= 0 {
            footnote = "已用尽"
        } else if let total, let remaining {
            footnote = "剩余 \(UsageFormat.count(remaining)) / \(UsageFormat.count(total))"
        }
        return Meter(label: label, remainingPercent: percent, resetAt: reset, footnote: footnote)
    }

    /// 毫秒或秒。`0` 和 2100 年之后的占位时间不当成重置点。
    private static func qoderTimestamp(_ value: Any?) -> Date? {
        guard let raw = JSONValue.quantity(value), raw > 1_000_000_000 else { return nil }
        let seconds = raw > 10_000_000_000 ? raw / 1000 : raw
        let date = Date(timeIntervalSince1970: seconds)
        let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(secondsFromGMT: 0)!, from: date).year ?? 0
        if year < 2000 || year > 2100 { return nil }
        return date
    }

    private static func percent(in message: String?) -> Double? {
        guard let message else { return nil }
        guard let match = message.range(of: #"(\d+(?:\.\d+)?)%"#, options: .regularExpression) else { return nil }
        return Double(message[match].dropLast())
    }

    /// 解析 `agy usage --json` 的输出。跳过 `disabled: true` 的窗口，每组内把短周期窗口排在前面。
    static func antigravity(_ json: [String: Any]) -> ProviderReading {
        if let status = JSONValue.string(json["status"]), status.uppercased() != "SUCCESS" {
            let detail = JSONValue.string(json["error"]) ?? JSONValue.string(json["response"]) ?? ""
            if antigravityLooksUnauthenticated(detail) {
                return .failed("Antigravity", "Antigravity 未登录，请先运行 agy 登录")
            }
            return .failed("Antigravity", detail.isEmpty ? "用量接口返回失败（\(status)）" : detail)
        }
        let data = JSONValue.object(JSONValue.object(json["command"])?["data"]) ?? json
        guard let rawGroups = data["groups"] as? [Any], !rawGroups.isEmpty else {
            return .failed("Antigravity", "用量接口没有返回可用的额度")
        }
        let groups = rawGroups.compactMap(JSONValue.object)
        let multipleGroups = groups.count > 1
        var meters: [Meter] = []
        for group in groups {
            let groupName = JSONValue.string(group["name"]) ?? ""
            let groupShort = antigravityGroupShortName(groupName)
            let rawBuckets = (group["buckets"] as? [Any])?.compactMap(JSONValue.object) ?? []
            let activeBuckets = rawBuckets.filter { JSONValue.flag($0["disabled"]) != true }
            let sortedBuckets = activeBuckets.enumerated().sorted { lhs, rhs in
                let leftRank = antigravityWindowRank(lhs.element)
                let rightRank = antigravityWindowRank(rhs.element)
                if leftRank != rightRank { return leftRank < rightRank }
                return lhs.offset < rhs.offset
            }.map(\.element)
            for bucket in sortedBuckets {
                guard let fraction = JSONValue.quantity(bucket["remaining_fraction"]) else { continue }
                let remaining = min(100, max(0, fraction <= 1 ? fraction * 100 : fraction))
                let label = antigravityBucketLabel(
                    groupShort: groupShort,
                    bucket: bucket,
                    includeGroup: multipleGroups)
                meters.append(Meter(
                    label: label,
                    remainingPercent: remaining,
                    resetAt: JSONValue.date(bucket["reset_time"]),
                    footnote: remaining <= 0 ? "已用尽" : nil))
            }
        }
        guard !meters.isEmpty else {
            return .failed("Antigravity", "用量接口没有返回可用的额度")
        }
        return ProviderReading(name: "Antigravity", plan: nil, meters: meters, notes: [], error: nil)
    }

    private static func antigravityLooksUnauthenticated(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("unauthenticated")
            || lower.contains("not logged in")
            || lower.contains("sign in")
            || lower.contains("login")
            || lower.contains("auth")
    }

    private static func antigravityGroupShortName(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("claude") && lower.contains("gpt") { return "Claude/GPT" }
        if lower.contains("claude") { return "Claude" }
        if lower.contains("gpt") { return "GPT" }
        let cleaned = raw
            .replacingOccurrences(of: " Models", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: " Model", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "额度" : cleaned
    }

    private static func antigravityWindowRank(_ bucket: [String: Any]) -> Int {
        let window = (JSONValue.string(bucket["window"]) ?? "").lowercased()
        let id = (JSONValue.string(bucket["id"]) ?? "").lowercased()
        if window == "5h" || id.hasSuffix("-5h") { return 0 }
        if window == "daily" || id.hasSuffix("-daily") { return 1 }
        if window == "weekly" || id.hasSuffix("-weekly") { return 2 }
        if window == "monthly" || id.hasSuffix("-monthly") { return 3 }
        return 4
    }

    private static func antigravityBucketLabel(groupShort: String, bucket: [String: Any], includeGroup: Bool) -> String {
        let window = (JSONValue.string(bucket["window"]) ?? "").lowercased()
        let id = (JSONValue.string(bucket["id"]) ?? "").lowercased()
        let name = (JSONValue.string(bucket["name"]) ?? "").lowercased()
        let windowText: String
        if window == "5h" || id.hasSuffix("-5h") || name.contains("five hour") {
            windowText = includeGroup ? "5h" : "5 小时"
        } else if window == "weekly" || id.hasSuffix("-weekly") || name.contains("weekly") {
            windowText = includeGroup ? "周" : "7 天"
        } else if window == "daily" || id.hasSuffix("-daily") || name.contains("daily") {
            windowText = includeGroup ? "日" : "每日"
        } else if window == "monthly" || id.hasSuffix("-monthly") || name.contains("monthly") {
            windowText = includeGroup ? "月" : "每月"
        } else if !window.isEmpty {
            windowText = window
        } else {
            windowText = "额度"
        }
        return includeGroup ? "\(groupShort) \(windowText)" : windowText
    }
}

enum ProcessEnvironment {
    private static let strippedKeys: Set<String> = [
        "HTTP_PROXY", "http_proxy",
        "HTTPS_PROXY", "https_proxy",
        "ALL_PROXY", "all_proxy",
        "NO_PROXY", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR",
        "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE",
    ]

    /// 剥离可能从临时终端继承的失效代理与证书变量，并注入当前 macOS 系统代理设置。
    static func sanitized(
        base: [String: String],
        systemProxySettings: [String: Any],
        home: String
    ) -> [String: String] {
        var env = base.filter { !strippedKeys.contains($0.key) }
        env["HOME"] = env["HOME"] ?? home
        let extraPaths = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let existingPath = env["PATH"] ?? ""
        let merged = (extraPaths + existingPath.split(separator: ":").map(String.init))
            .reduce(into: [String]()) { acc, item in
                if !item.isEmpty && !acc.contains(item) { acc.append(item) }
            }
        env["PATH"] = merged.joined(separator: ":")

        for (key, value) in proxyVariables(from: systemProxySettings) {
            env[key] = value
        }
        return env
    }

    private static let minimalPassthroughKeys: [String] = [
        "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR", "TZ", "__CF_USER_TEXT_ENCODING",
    ]

    /// 为隔离模式下的 `agy usage --json` 构造最小环境变量：
    /// 指向独立 HOME、极简系统 PATH（不包含 Homebrew / npm / Docker 路径），并仅注入当前 macOS 系统代理。
    static func isolatedAntigravity(
        base: [String: String],
        systemProxySettings: [String: Any],
        isolatedHome: String
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in minimalPassthroughKeys {
            if let value = base[key], !value.isEmpty {
                env[key] = value
            }
        }
        env["HOME"] = isolatedHome
        env["XDG_CONFIG_HOME"] = "\(isolatedHome)/.config"
        env["XDG_CACHE_HOME"] = "\(isolatedHome)/.cache"
        env["PATH"] = "/usr/bin:/bin"
        env["NO_COLOR"] = "1"
        env["AGY_CLI_GRAPHICS"] = "off"
        env["AGY_CLI_OSC94"] = "off"

        for (key, value) in proxyVariables(from: systemProxySettings) {
            env[key] = value
        }
        return env
    }

    static func proxyVariables(from settings: [String: Any]) -> [String: String] {
        var vars: [String: String] = [:]
        if let enabled = JSONValue.quantity(settings["HTTPEnable"]), enabled != 0,
           let host = JSONValue.string(settings["HTTPProxy"]), !host.isEmpty,
           let port = JSONValue.quantity(settings["HTTPPort"]), port > 0 {
            let url = "http://\(host):\(Int(port))"
            vars["HTTP_PROXY"] = url
            vars["http_proxy"] = url
        }
        if let enabled = JSONValue.quantity(settings["HTTPSEnable"]), enabled != 0,
           let host = JSONValue.string(settings["HTTPSProxy"]), !host.isEmpty,
           let port = JSONValue.quantity(settings["HTTPSPort"]), port > 0 {
            let url = "http://\(host):\(Int(port))"
            vars["HTTPS_PROXY"] = url
            vars["https_proxy"] = url
        }
        if let enabled = JSONValue.quantity(settings["SOCKSEnable"]), enabled != 0,
           let host = JSONValue.string(settings["SOCKSProxy"]), !host.isEmpty,
           let port = JSONValue.quantity(settings["SOCKSPort"]), port > 0 {
            let url = "socks5://\(host):\(Int(port))"
            vars["ALL_PROXY"] = url
            vars["all_proxy"] = url
        }
        if !vars.isEmpty, let exceptions = settings["ExceptionsList"] as? [String], !exceptions.isEmpty {
            let joined = exceptions.joined(separator: ",")
            vars["NO_PROXY"] = joined
            vars["no_proxy"] = joined
        }
        return vars
    }
}

enum BarTitle {
    struct Piece: Equatable {
        var text: String
        var remaining: Double?
    }

    static func pieces(for reading: ProviderReading, style: BarDisplayStyle = .icon) -> [Piece] {
        if reading.error != nil, reading.meters.isEmpty {
            return [Piece(text: reading.name, remaining: nil), Piece(text: "!", remaining: 0)]
        }
        var pieces = [Piece(text: reading.name, remaining: nil)]
        var meters = reading.meters
        if style == .compact {
            // 空套餐的 0% 不应该盖过仍可用的资源包。
            let lowest = meters.filter { !$0.isUnmetered }.min { $0.remainingPercent < $1.remainingPercent }
            meters = (lowest ?? meters.first).map { [$0] } ?? []
        }
        for (index, meter) in meters.enumerated() {
            if index > 0 { pieces.append(Piece(text: "·", remaining: nil)) }
            pieces.append(Piece(text: UsageFormat.percent(meter.remainingPercent), remaining: meter.remainingPercent))
        }
        if reading.meters.isEmpty {
            pieces.append(Piece(text: "—", remaining: nil))
        }
        return pieces
    }

    static func tooltip(for readings: [ProviderReading]) -> String {
        readings.map { reading in
            if let error = reading.error, reading.meters.isEmpty {
                return "\(reading.name)：\(error)"
            }
            let body = reading.meters.map { "\($0.label) \(UsageFormat.percent($0.remainingPercent))" }.joined(separator: "，")
            if reading.isStale {
                let suffix = reading.error.map { "（数据已过期：\($0)）" } ?? "（数据已过期）"
                return "\(reading.name) \(body)\(suffix)"
            }
            return "\(reading.name) \(body)"
        }.joined(separator: "；")
    }
}
