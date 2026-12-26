import AppKit
import Darwin
import SwiftUI

private final class TerminationSignalGuard {
    static let shared = TerminationSignalGuard()
    private var sources: [DispatchSourceSignal] = []

    func install(onSignal: @escaping () -> Void) {
        guard sources.isEmpty else { return }
        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global(qos: .userInitiated))
            source.setEventHandler {
                onSignal()
            }
            source.resume()
            sources.append(source)
        }
    }
}

@main
struct QuotaBarMain {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            exit(runSelfTest())
        }
        if CommandLine.arguments.contains("--once") {
            TerminationSignalGuard.shared.install {
                ActiveProcessRegistry.shared.terminateAll(gracePeriod: 0.4)
                _exit(128 + SIGTERM)
            }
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
        TerminationSignalGuard.shared.install {
            ActiveProcessRegistry.shared.terminateAll(gracePeriod: 0.5)
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                ActiveProcessRegistry.shared.terminateAll(gracePeriod: 0.2)
                _exit(0)
            }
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
    private let service = UsageService()

    init(includeAll: Bool) {
        self.includeAll = includeAll
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            let providers = includeAll ? Provider.allCases : ProviderVisibility.load().visibleProviders
            let readings = await service.fetch(providers: providers, manual: true)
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

    func applicationWillTerminate(_ notification: Notification) {
        ActiveProcessRegistry.shared.terminateAll(gracePeriod: 0.4)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let model = UsageModel()
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        popover.behavior = .transient
        popover.delegate = self
        model.onStatusChange = { [weak self] in self?.applyTitle() }
        model.refresh()
        timer?.invalidate()
        let refreshTimer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.model.refresh() }
        }
        refreshTimer.tolerance = 5
        timer = refreshTimer
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(machineDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil)
        if CommandLine.arguments.contains("--show-panel") {
            DispatchQueue.main.async { [weak self] in self?.togglePanel() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        model.cancelInFlight()
        ActiveProcessRegistry.shared.terminateAll(gracePeriod: 0.5)
    }

    @objc private func machineDidWake() { model.refresh() }

    @objc private func togglePanel() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem.button else { return }
        model.updateLoginStatus()
        if let date = model.updatedAt, !model.refreshing, Date().timeIntervalSince(date) > 30 {
            model.refresh()
        }
        let available = button.window?.screen?.visibleFrame.height ?? 800
        let panel = UsagePanel(model: model, maxHeight: min(710, available - 40))
        let host = NSHostingController(rootView: panel)
        popover.contentViewController = host
        popover.contentSize = host.view.fittingSize
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        host.view.window?.makeKey()
        button.highlight(true)
    }

    func popoverDidClose(_ notification: Notification) {
        statusItem.button?.highlight(false)
        popover.contentViewController = nil
    }

    private func applyTitle() {
        guard let button = statusItem.button else { return }
        defer { button.setAccessibilityLabel("AI 用量，" + (button.toolTip ?? "")) }
        let readings = model.readings
        let nameFont = NSFont.systemFont(ofSize: 13)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        if model.visibility.visibleProviders.isEmpty {
            button.attributedTitle = NSAttributedString(string: "用量", attributes: [
                .font: nameFont,
                .foregroundColor: NSColor.labelColor,
            ])
            button.toolTip = "已隐藏全部工具，点击选择要显示的工具"
            return
        }
        if readings.isEmpty {
            button.attributedTitle = NSAttributedString(string: model.refreshing ? "用量 …" : "用量", attributes: [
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
                title.append(NSAttributedString(string: "  ", attributes: [.font: nameFont]))
            }
            let pieces = BarTitle.pieces(for: reading, style: model.displayStyle)
            let icon = model.displayStyle != .text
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
        button.toolTip = "剩余额度  " + BarTitle.tooltip(for: readings)
    }

    private func iconAttachment(_ image: NSImage, pointSize: CGFloat) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -2.5, width: pointSize, height: pointSize)
        return NSAttributedString(attachment: attachment)
    }

    private func percentColor(_ remaining: Double) -> NSColor {
        switch QuotaLevel(remaining: remaining) {
        case .critical: return .systemRed
        case .low: return .systemOrange
        case .normal: return .labelColor
        }
    }
}
