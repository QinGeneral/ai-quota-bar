import Combine
import Foundation
import ServiceManagement

@MainActor
final class UsageModel: ObservableObject {
    @Published private(set) var visibility = ProviderVisibility.load()
    @Published private(set) var displayStyle = BarDisplayStyle.load()
    @Published private(set) var readings: [ProviderReading] = []
    @Published private(set) var refreshing = false
    @Published private(set) var updatedAt: Date?
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginNote: String?

    var onStatusChange: (() -> Void)?
    private let service = UsageService()
    private var refreshTask: Task<Void, Never>?
    private var pendingVisibilityRefresh = false
    private var lastCompletedAt: Date?

    func refresh() {
        refresh(manual: false, visibilityChange: false)
    }

    func refreshManually() {
        refresh(manual: true, visibilityChange: false)
    }

    func cancelInFlight() {
        pendingVisibilityRefresh = false
        refreshTask?.cancel()
        refreshTask = nil
        let service = self.service
        Task.detached(priority: .utility) {
            await service.cancelAll()
        }
    }

    private func refresh(manual: Bool, visibilityChange: Bool) {
        let providers = visibility.visibleProviders
        guard !providers.isEmpty else {
            pendingVisibilityRefresh = false
            updatedAt = nil
            onStatusChange?()
            return
        }
        if refreshing {
            if visibilityChange {
                pendingVisibilityRefresh = true
            }
            return
        }
        if !manual, !visibilityChange, let last = lastCompletedAt, Date().timeIntervalSince(last) < 5 {
            return
        }
        refreshing = true
        onStatusChange?()
        let service = self.service
        refreshTask = Task { [weak self] in
            let next = await service.fetch(providers: providers, manual: manual)
            guard let self, !Task.isCancelled else { return }
            self.readings = self.visibility.filter(next)
            self.updatedAt = self.readings.isEmpty ? nil : Date()
            self.lastCompletedAt = Date()
            self.refreshing = false
            self.refreshTask = nil
            self.onStatusChange?()
            if self.pendingVisibilityRefresh {
                self.pendingVisibilityRefresh = false
                self.refresh(manual: false, visibilityChange: true)
            }
        }
    }

    func setVisible(_ provider: Provider, _ visible: Bool) {
        guard visibility.isVisible(provider) != visible else { return }
        visibility.setVisible(provider, visible)
        visibility.save()
        readings = visibility.filter(readings)
        if visible || visibility.visibleProviders.isEmpty {
            refresh(manual: false, visibilityChange: true)
        } else {
            onStatusChange?()
        }
    }

    func showAll() {
        guard visibility.hasHidden else { return }
        visibility.showAll()
        visibility.save()
        refresh(manual: false, visibilityChange: true)
    }

    func setStyle(_ style: BarDisplayStyle) {
        displayStyle = style
        style.save()
        onStatusChange?()
    }

    func updateLoginStatus() {
        let status = SMAppService.mainApp.status
        loginEnabled = status == .enabled
        loginNote = status == .requiresApproval ? "请到系统设置 → 通用 → 登录项里允许「AI 用量」" : nil
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            updateLoginStatus()
        } catch {
            updateLoginStatus()
            if loginNote == nil { loginNote = "没能修改登录项，请稍后重试" }
        }
    }
}
