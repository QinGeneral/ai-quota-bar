import AppKit
import ServiceManagement

@main
struct QuotaBarMain {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            exit(runSelfTest())
        }
        if CommandLine.arguments.contains("--once") {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let includeAll = CommandLine.arguments.contains("--all")
            let runner = OnceRunner(includeAll: includeAll)
            app.delegate = runner
            app.run()
            exit(EXIT_SUCCESS)
        }
        let already = NSRunningApplication.runningApplications(withBundleIdentifier: "com.hanzhang.quotabar")
        if already.count > 1 {
            exit(EXIT_SUCCESS)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class OnceRunner: NSObject, NSApplicationDelegate {
    private let includeAll: Bool

    init(includeAll: Bool) {
        self.includeAll = includeAll
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            let providers = includeAll ? Provider.allCases : ProviderVisibility.load().visibleProviders
            let readings = await UsageService().fetch(providers: providers)
            let payload = readings.map { reading -> [String: Any] in
                [
                    "name": reading.name,
                    "plan": reading.plan ?? "",
                    "error": reading.error ?? "",
                    "notes": reading.notes,
                    "meters": reading.meters.map { meter -> [String: Any] in
                        [
                            "label": meter.label,
                            "remaining": UsageFormat.percent(meter.remainingPercent),
                            "reset": meter.resetAt.map { UsageFormat.resetText($0) } ?? "",
                            "footnote": meter.footnote ?? "",
                        ]
                    },
                ]
            }
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            NSApp.terminate(nil)
        }
    }
}

@MainActor
enum ProviderIcons {
    private static var cache: [Provider: NSImage] = [:]

    static func image(for provider: Provider, pointSize: CGFloat = 15) -> NSImage? {
        let base: NSImage?
        if let cached = cache[provider] {
            base = cached
        } else if let url = iconURL(for: provider), let loaded = NSImage(contentsOf: url) {
            cache[provider] = loaded
            base = loaded
        } else {
            base = nil
        }
        guard let copy = base?.copy() as? NSImage else { return nil }
        copy.size = NSSize(width: pointSize, height: pointSize)
        return copy
    }

    static func iconURL(for provider: Provider) -> URL? {
        if let url = Bundle.main.url(forResource: provider.rawValue, withExtension: "png", subdirectory: "Icons") {
            return url
        }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let candidate = executable
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Icons/\(provider.rawValue).png")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var readings: [ProviderReading] = []
    private var visibility = ProviderVisibility.load()
    private var displayStyle = BarDisplayStyle.load()
    private var updatedAt: Date?
    private var refreshing = false
    private var pendingRefresh = false
    private var loginNote: String?
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "用量"
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        applyTitle()
        rebuildMenu()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(machineDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil)
    }

    @objc private func machineDidWake() { refresh() }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
        if let updatedAt, Date().timeIntervalSince(updatedAt) > 30 {
            refresh()
        }
    }

    func refresh() {
        let providers = visibility.visibleProviders
        if providers.isEmpty {
            readings = []
            pendingRefresh = false
            applyTitle()
            if menu.highlightedItem == nil {
                rebuildMenu()
            }
            return
        }
        guard !refreshing else {
            pendingRefresh = true
            return
        }
        refreshing = true
        if readings.isEmpty { applyTitle() }
        Task {
            let next = await UsageService().fetch(providers: providers)
            self.readings = self.visibility.filter(next)
            self.updatedAt = Date()
            self.refreshing = false
            self.applyTitle()
            if self.menu.highlightedItem == nil {
                self.rebuildMenu()
            }
            if self.pendingRefresh {
                self.pendingRefresh = false
                self.refresh()
            }
        }
    }

    private func applyTitle() {
        guard let button = statusItem.button else { return }
        let nameFont = NSFont.systemFont(ofSize: 13)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        if visibility.visibleProviders.isEmpty {
            button.attributedTitle = NSAttributedString(string: "用量", attributes: [
                .font: nameFont,
                .foregroundColor: NSColor.labelColor,
            ])
            button.toolTip = "已隐藏全部工具，点击菜单重新显示"
            return
        }
        if readings.isEmpty {
            button.attributedTitle = NSAttributedString(string: refreshing ? "用量 …" : "用量", attributes: [
                .font: nameFont,
                .foregroundColor: NSColor.labelColor,
            ])
            button.toolTip = "正在读取用量…"
            return
        }
        let title = NSMutableAttributedString()
        let iconSpaceFont = NSFont.systemFont(ofSize: 10)
        for (index, reading) in readings.enumerated() {
            if index > 0 {
                title.append(NSAttributedString(string: "   ", attributes: [.font: nameFont]))
            }
            let pieces = BarTitle.pieces(for: reading)
            let icon = displayStyle == .icon
                ? Provider(displayName: reading.name).flatMap { ProviderIcons.image(for: $0, pointSize: 15) }
                : nil
            for (pieceIndex, piece) in pieces.enumerated() {
                if pieceIndex == 0, let icon {
                    title.append(iconAttachment(icon, pointSize: 15))
                    continue
                }
                if pieceIndex > 0 {
                    let separatorFont = (pieceIndex == 1 && icon != nil) ? iconSpaceFont : nameFont
                    title.append(NSAttributedString(string: " ", attributes: [.font: separatorFont]))
                }
                let color = piece.remaining.map(percentColor) ?? NSColor.labelColor
                let font = piece.remaining == nil ? nameFont : valueFont
                title.append(NSAttributedString(string: piece.text, attributes: [
                    .font: font,
                    .foregroundColor: color,
                ]))
            }
        }
        button.attributedTitle = title
        button.toolTip = BarTitle.tooltip(for: readings)
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        if visibility.visibleProviders.isEmpty {
            menu.addItem(plain("已隐藏全部工具", color: .secondaryLabelColor))
        } else if readings.isEmpty {
            menu.addItem(plain("正在读取用量…", color: .secondaryLabelColor))
        }
        for reading in readings {
            if menu.items.count > 0 { menu.addItem(.separator()) }
            menu.addItem(header(reading))
            if let error = reading.error, reading.meters.isEmpty {
                menu.addItem(plain(error, color: .systemOrange))
                continue
            }
            let sharedReset = sharedResetDate(reading.meters)
            for meter in reading.meters {
                let resetText = sharedReset == nil ? meter.resetAt.map { UsageFormat.resetText($0) } : nil
                menu.addItem(meterItem(meter, resetText: resetText))
            }
            for note in reading.notes {
                menu.addItem(plain(note, color: .secondaryLabelColor))
            }
            if let sharedReset {
                menu.addItem(plain(UsageFormat.resetText(sharedReset), color: .secondaryLabelColor))
            }
        }
        menu.addItem(.separator())
        if let updatedAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = "HH:mm"
            menu.addItem(plain("更新于 \(formatter.string(from: updatedAt))", color: .tertiaryLabelColor))
        }
        if let loginNote {
            menu.addItem(plain(loginNote, color: .systemOrange))
        }
        let refreshItem = NSMenuItem(title: "立即刷新", action: #selector(refreshClicked), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)
        menu.addItem(visibilityMenuItem())
        menu.addItem(displayStyleMenuItem())
        let loginItem = NSMenuItem(title: "登录时打开", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(loginItem)
        let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func iconAttachment(_ image: NSImage, pointSize: CGFloat) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -2.5, width: pointSize, height: pointSize)
        return NSAttributedString(attachment: attachment)
    }

    private func header(_ reading: ProviderReading) -> NSMenuItem {
        let text = NSMutableAttributedString()
        if let provider = Provider(displayName: reading.name),
           let icon = ProviderIcons.image(for: provider, pointSize: 15) {
            text.append(iconAttachment(icon, pointSize: 15))
            text.append(NSAttributedString(string: "  ", attributes: [
                .font: NSFont.systemFont(ofSize: 10),
            ]))
        }
        text.append(NSAttributedString(string: reading.name, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ]))
        if let plan = reading.plan, !plan.lowercased().contains(reading.name.lowercased()) {
            text.append(NSAttributedString(string: "   \(plan)", attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        let item = NSMenuItem()
        item.attributedTitle = text
        item.isEnabled = false
        return item
    }

    private func meterItem(_ meter: Meter, resetText: String?) -> NSMenuItem {
        let item = NSMenuItem()
        let fill = meter.footnote == "没有包含额度"
            ? NSColor.tertiaryLabelColor
            : progressColor(meter.remainingPercent)
        item.view = MeterMenuView(
            meter: meter,
            resetText: resetText,
            fillColor: fill,
            remainingColor: percentColor(meter.remainingPercent))
        item.isEnabled = false
        return item
    }

    private func plain(_ string: String, color: NSColor) -> NSMenuItem {
        let item = NSMenuItem()
        item.attributedTitle = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: color,
        ])
        item.isEnabled = false
        return item
    }

    private func sharedResetDate(_ meters: [Meter]) -> Date? {
        let dates = meters.compactMap(\.resetAt)
        guard let first = dates.first, dates.count == meters.count else { return nil }
        let same = dates.allSatisfy { abs($0.timeIntervalSince(first)) < 1 }
        return same ? first : nil
    }

    private func percentColor(_ remaining: Double) -> NSColor {
        if remaining < 15 { return .systemRed }
        if remaining < 40 { return .systemOrange }
        return .labelColor
    }

    private func progressColor(_ remaining: Double) -> NSColor {
        if remaining < 15 { return .systemRed }
        if remaining < 40 { return .systemOrange }
        return .controlAccentColor
    }

    private func visibilityMenuItem() -> NSMenuItem {
        let submenu = NSMenu(title: "显示工具")
        submenu.autoenablesItems = false
        for provider in Provider.allCases {
            let item = NSMenuItem(title: provider.displayName, action: #selector(toggleProvider(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = provider.rawValue
            item.image = ProviderIcons.image(for: provider, pointSize: 14)
            item.state = visibility.isVisible(provider) ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let showAllItem = NSMenuItem(title: "全部显示", action: #selector(showAllProviders), keyEquivalent: "")
        showAllItem.target = self
        showAllItem.isEnabled = visibility.hasHidden
        submenu.addItem(showAllItem)

        let root = NSMenuItem(title: "显示工具", action: nil, keyEquivalent: "")
        root.submenu = submenu
        return root
    }

    private func displayStyleMenuItem() -> NSMenuItem {
        let submenu = NSMenu(title: "状态栏样式")
        submenu.autoenablesItems = false
        for style in BarDisplayStyle.allCases {
            let item = NSMenuItem(title: style.displayName, action: #selector(selectDisplayStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = displayStyle == style ? .on : .off
            submenu.addItem(item)
        }
        let root = NSMenuItem(title: "状态栏样式", action: nil, keyEquivalent: "")
        root.submenu = submenu
        return root
    }

    @objc private func selectDisplayStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = BarDisplayStyle(rawValue: raw),
              style != displayStyle else { return }
        displayStyle = style
        displayStyle.save()
        applyTitle()
        rebuildMenu()
    }

    @objc private func refreshClicked() { refresh() }

    @objc private func toggleProvider(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let provider = Provider(rawValue: raw) else { return }
        let nowVisible = visibility.toggle(provider)
        visibility.save()
        if nowVisible {
            applyTitle()
            rebuildMenu()
            refresh()
        } else {
            readings = visibility.filter(readings)
            applyTitle()
            rebuildMenu()
        }
    }

    @objc private func showAllProviders() {
        guard visibility.hasHidden else { return }
        visibility.showAll()
        visibility.save()
        applyTitle()
        rebuildMenu()
        refresh()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                loginNote = nil
            } else {
                try SMAppService.mainApp.register()
                loginNote = SMAppService.mainApp.status == .requiresApproval
                    ? "请到系统设置 → 通用 → 登录项里允许「AI 用量」"
                    : nil
            }
        } catch {
            loginNote = "没能修改登录项"
        }
        rebuildMenu()
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

private final class MeterMenuView: NSView {
    private let meter: Meter
    private let resetText: String?
    private let fillColor: NSColor
    private let remainingColor: NSColor

    private static let horizontalPadding: CGFloat = 16
    private static let defaultWidth: CGFloat = 290
    private static let barHeight: CGFloat = 6

    init(meter: Meter, resetText: String?, fillColor: NSColor, remainingColor: NSColor) {
        self.meter = meter
        self.resetText = resetText
        self.fillColor = fillColor
        self.remainingColor = remainingColor
        let hasSubtitle = (resetText != nil) || (meter.footnote != nil)
        let height: CGFloat = hasSubtitle ? 52 : 36
        super.init(frame: NSRect(x: 0, y: 0, width: Self.defaultWidth, height: height))
        autoresizingMask = [.width]
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let pad = Self.horizontalPadding
        let contentWidth = max(120, bounds.width - pad * 2)

        let labelAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]
        let usedPercent = UsageFormat.used(remainingPercent: meter.remainingPercent)
        let stats = NSMutableAttributedString(string: "已用 \(UsageFormat.percent(usedPercent))", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        stats.append(NSAttributedString(string: " · 剩 ", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]))
        stats.append(NSAttributedString(string: UsageFormat.percent(meter.remainingPercent), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: remainingColor,
        ]))

        let statsSize = stats.size()
        let maxLabelWidth = max(40, contentWidth - statsSize.width - 8)
        let label = NSAttributedString(string: meter.label, attributes: labelAttr)
        label.draw(
            with: NSRect(x: pad, y: 4, width: maxLabelWidth, height: 17),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        stats.draw(at: NSPoint(x: pad + contentWidth - statsSize.width, y: 4.5))

        let barY: CGFloat = 24
        let barRect = NSRect(x: pad, y: barY, width: contentWidth, height: Self.barHeight)
        let radius = Self.barHeight / 2
        let trackPath = NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        trackPath.fill()

        let fraction = CGFloat(UsageFormat.usedFraction(remainingPercent: meter.remainingPercent))
        if fraction > 0 {
            let fillWidth = max(Self.barHeight, contentWidth * fraction)
            let fillRect = NSRect(x: pad, y: barY, width: min(contentWidth, fillWidth), height: Self.barHeight)
            let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
            fillColor.setFill()
            fillPath.fill()
        }

        let subtitleParts = [resetText, meter.footnote].compactMap { $0 }.filter { !$0.isEmpty }
        if !subtitleParts.isEmpty {
            let subtitle = NSAttributedString(
                string: subtitleParts.joined(separator: " · "),
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ])
            subtitle.draw(
                with: NSRect(x: pad, y: 34, width: contentWidth, height: 15),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}
