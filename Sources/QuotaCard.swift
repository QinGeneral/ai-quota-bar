import SwiftUI

struct ProviderIcon: View {
    let provider: Provider
    var size: CGFloat = 22

    var body: some View {
        Group {
            if let image = ProviderIcons.image(for: provider, pointSize: size) {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                Image(systemName: "app.dashed")
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct QuotaCard: View {
    let reading: ProviderReading
    let mode: MeterMode
    let now: Date

    // 同一工具下的进度条共用起点，超长名称交给 MeterRow 换行。
    private var labelWidth: CGFloat {
        let widths = reading.meters.map { meter in
            ceil((meter.label as NSString).size(withAttributes: [.font: MeterRow.labelFont]).width) + 2
        }
        return max(58, widths.filter { $0 <= 100 }.max() ?? 0)
    }

    var body: some View {
        let sharedReset = reading.sharedReset
        let width = labelWidth
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                if let provider = Provider(displayName: reading.name) {
                    ProviderIcon(provider: provider)
                }
                Text(reading.name)
                    .font(.system(size: 14, weight: .semibold))
                    .fixedSize()
                if let plan = reading.plan, !plan.isEmpty, !plan.localizedCaseInsensitiveContains(reading.name) {
                    Text(plan)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(.primary.opacity(0.64))
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                        .help(plan)
                }
                if reading.isStale {
                    Text("已过期")
                        .font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .foregroundStyle(.orange)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                }
                Spacer(minLength: 0)
                if let sharedReset {
                    ResetLabel(date: sharedReset, now: now)
                        .foregroundStyle(.primary.opacity(0.68))
                        .layoutPriority(1)
                }
            }

            if let error = reading.error {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(reading.isStale ? "数据可能已过期" : "读取失败")
                    if let staleAt = reading.staleAt {
                        Text("上次更新 \(staleAt.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))) · \(error)")
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(error).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.system(size: 12))
            }
            ForEach(reading.meters.indices, id: \.self) { index in
                MeterRow(meter: reading.meters[index], mode: mode, now: now, showReset: sharedReset == nil, labelWidth: width)
            }
            ForEach(reading.notes.indices, id: \.self) { index in
                Text(reading.notes[index])
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.64))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .panelCard()
    }
}

private struct ResetLabel: View {
    let date: Date
    let now: Date

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "clock").accessibilityHidden(true)
            Text(UsageFormat.resetText(date, now: now))
        }
        .font(.system(size: 11.5))
        .fixedSize()
        .help(date.formatted(date: .complete, time: .standard))
    }
}

private struct MeterRow: View {
    static let labelFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    let meter: Meter
    let mode: MeterMode
    let now: Date
    let showReset: Bool
    let labelWidth: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var level: QuotaLevel { QuotaLevel(remaining: meter.remainingPercent) }

    private var tint: Color {
        switch level {
        case .normal: return .blue
        case .low: return .orange
        case .critical: return .red
        }
    }

    private var textColor: Color {
        switch level {
        case .normal: return .primary
        case .low: return scheme == .light ? Color(red: 0.71, green: 0.34, blue: 0.02) : .orange
        case .critical: return scheme == .light ? Color(red: 0.83, green: 0.14, blue: 0.16) : .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let value = mode.percent(for: meter) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        label.fixedSize().frame(minWidth: labelWidth, alignment: .leading)
                        bar(value).frame(minWidth: 150)
                        percentage(value)
                    }
                    // 资源包名称较长时，单独一行显示进度条。
                    VStack(spacing: 5) {
                        HStack {
                            label.fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 6)
                            percentage(value)
                        }
                        bar(value)
                    }
                }
                .help("剩余 \(UsageFormat.percent(meter.remainingPercent)) · 已用 \(UsageFormat.percent(UsageFormat.used(remainingPercent: meter.remainingPercent)))")
            } else {
                HStack {
                    label
                    Spacer()
                    Text(meter.footnote ?? "").font(.callout).foregroundStyle(.secondary)
                }
            }
            let reset = showReset ? meter.resetAt : nil
            let note = meter.isUnmetered ? nil : meter.footnote
            if reset != nil || note != nil {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let reset {
                        ResetLabel(date: reset, now: now)
                    }
                    if let note {
                        if reset != nil { Text("·") }
                        Text(note).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(.primary.opacity(0.68))
                .font(.system(size: 11.5))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var label: some View {
        Text(meter.label).font(Font(Self.labelFont))
    }

    private func percentage(_ value: Double) -> some View {
        Text(UsageFormat.percent(value))
            .font(.system(size: 14, weight: .semibold).monospacedDigit())
            .foregroundStyle(textColor)
            .frame(width: 50, alignment: .trailing)
            .accessibilityLabel(mode.title + UsageFormat.percent(value))
    }

    private func bar(_ value: Double) -> some View {
        Capsule()
            .fill(.primary.opacity(0.09))
            .frame(height: 6)
            .overlay {
                GeometryReader { geometry in
                    Capsule()
                        .fill(tint.gradient)
                        .frame(width: geometry.size.width * value / 100)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: value)
                }
            }
            .accessibilityHidden(true)
    }
}
