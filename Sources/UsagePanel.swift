import SwiftUI

struct UsagePanel: View {
    @ObservedObject var model: UsageModel
    let maxHeight: CGFloat
    private let headerHeight: CGFloat = 56
    private let footerHeight: CGFloat = 46
    @AppStorage("quotaPanelMode") private var mode = MeterMode.remaining
    @State var showingSettings = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let listHeight = max(100, maxHeight - headerHeight - footerHeight)
        VStack(spacing: 0) {
            header
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content }
                    .frame(height: listHeight)
                    .overlay(alignment: .bottom) { Divider() }
            }
            .frame(maxHeight: listHeight)
            .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .frame(width: 384)
        .background {
            Color(nsColor: .windowBackgroundColor).opacity(0.84)
                .overlay(scheme == .light ? Color.indigo.opacity(0.055) : Color.black.opacity(0.20))
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: showingSettings ? "gearshape.fill" : "gauge.medium")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Color.blue.gradient, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            Text(showingSettings ? "设置" : "AI 用量")
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if showingSettings {
                Button("完成") { showingSettings = false }
                    .keyboardShortcut(.defaultAction)
            } else {
                Picker("进度条和百分比", selection: $mode) {
                    ForEach(MeterMode.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 124)
                .disabled(model.readings.isEmpty)
            }
        }
        .frame(height: headerHeight)
        .padding(.horizontal, 17)
    }

    private var content: some View {
        VStack(spacing: 9) {
            if showingSettings {
                PanelSettings(model: model)
            } else if model.visibility.visibleProviders.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "eye.slash").font(.system(size: 26)).foregroundStyle(.secondary)
                    Text("已隐藏全部工具").font(.headline)
                    Button("选择要显示的工具") { showingSettings = true }
                }
                .frame(maxWidth: .infinity, minHeight: 120)
                .panelCard()
            } else if model.readings.isEmpty {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在读取用量…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
                .panelCard()
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    VStack(spacing: 9) {
                        ForEach(model.readings, id: \.name) { reading in
                            QuotaCard(reading: reading, mode: mode, now: context.date)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if showingSettings {
                Text("显示 \(model.visibility.visibleProviders.count) / \(Provider.allCases.count) 个工具")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                if !model.visibility.visibleProviders.isEmpty {
                    Button(action: model.refreshManually) {
                        HStack(spacing: 6) {
                            if model.refreshing {
                                ProgressView().controlSize(.small)
                                Text("刷新中…")
                            } else {
                                Label("刷新", systemImage: "arrow.clockwise")
                            }
                        }
                    }
                    .disabled(model.refreshing)
                    .keyboardShortcut("r")
                    .help("立即刷新 (⌘R)")
                    if let updated = model.updatedAt {
                        Text("更新于 \(updated.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)))")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Button { showingSettings = true } label: { Label("设置", systemImage: "gearshape") }
                    .keyboardShortcut(",")
                Divider().frame(height: 14)
            }
            Button { NSApp.terminate(nil) } label: {
                Image(systemName: "power").frame(width: 18, height: 22)
            }
            .keyboardShortcut("q")
            .accessibilityLabel("退出 AI 用量")
            .help("退出 AI 用量 (⌘Q)")
        }
        .buttonStyle(PanelActionStyle())
        .font(.system(size: 12.5))
        .padding(.horizontal, 12)
        .frame(height: footerHeight)
    }
}

private struct PanelActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.medium)
            .foregroundStyle(.primary.opacity(enabled ? 0.82 : 0.55))
            .padding(.horizontal, 7)
            .frame(height: 28)
            .contentShape(Rectangle())
            .background(.primary.opacity(configuration.isPressed ? 0.13 : (hovering && enabled ? 0.07 : 0)),
                        in: RoundedRectangle(cornerRadius: 7))
            .onHover { hovering = $0 }
    }
}

private struct PanelSettings: View {
    @ObservedObject var model: UsageModel

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("显示工具").font(.headline)
                Spacer()
                Button("全部显示", action: model.showAll)
                    .buttonStyle(.link)
                    .disabled(!model.visibility.hasHidden)
            }
            ForEach(Provider.allCases, id: \.self) { provider in
                HStack(spacing: 9) {
                    ProviderIcon(provider: provider, size: 20)
                    Text(provider.displayName)
                    Spacer()
                    Toggle(provider.displayName, isOn: Binding(
                        get: { model.visibility.isVisible(provider) },
                        set: { model.setVisible(provider, $0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
            }
            Text("隐藏后将停止查询该工具的用量。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .panelCard()

        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("状态栏样式")
                    Spacer()
                    Picker("状态栏样式", selection: Binding(get: { model.displayStyle }, set: model.setStyle)) {
                        ForEach(BarDisplayStyle.allCases, id: \.self) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                }
                Text("精简模式只显示每个工具的图标和最低剩余比例。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text("登录时打开")
                Spacer()
                Toggle("登录时打开", isOn: Binding(get: { model.loginEnabled }, set: model.setLogin))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            if let note = model.loginNote {
                Text(note).font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .panelCard()
    }
}

extension View {
    func panelCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                shape.fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.045), radius: 2, y: 1)
            }
            .overlay(shape.strokeBorder(.primary.opacity(0.055), lineWidth: 1))
    }
}
