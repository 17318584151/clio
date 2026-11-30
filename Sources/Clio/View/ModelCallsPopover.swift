import SwiftUI

/// A model's latest responses in the selected period, one row per call.
struct ModelCallsList: View {
    @Environment(\.theme) private var theme
    let model: ModelUsage
    let period: String

    private static let columns: [(title: String, width: CGFloat)] = [
        ("时间", 84), ("输入", 50), ("输出", 50), ("缓存读", 54), ("缓存写", 54), ("费用", 54), ("耗时", 50)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 12)
                Text("\(period) · 最近 \(model.recentCalls.count) 次调用")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textSecondary)
            }
            row(Self.columns.map(\.title))
                .foregroundStyle(theme.textSecondary)
            Divider()
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(model.recentCalls) { call in
                        row([Format.callTime(call.timestamp),
                             Format.callTokens(call.counts.input),
                             Format.callTokens(call.counts.output),
                             Format.callTokens(call.counts.cacheRead),
                             Format.callTokens(call.counts.cacheWrite),
                             Format.callCost(call.cost),
                             Format.callDuration(call.duration)])
                            .foregroundStyle(theme.textPrimary)
                    }
                }
            }
            .frame(height: min(CGFloat(model.recentCalls.count) * 18, 360))
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .padding(12)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func row(_ values: [String]) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(zip(Self.columns, values).enumerated()), id: \.offset) { index, item in
                Text(item.1)
                    .lineLimit(1)
                    .frame(width: item.0.width, alignment: index == 0 ? .leading : .trailing)
            }
        }
    }
}

/// Shows the model's recent calls in a popover while the pointer rests on
/// its row or on the popover itself.
private struct ModelCallsPopover: ViewModifier {
    @Environment(\.panelIsOpen) private var panelIsOpen
    let model: ModelUsage
    let period: String

    @State private var isPresented = false
    @State private var isOverRow = false
    @State private var isOverPopover = false
    @State private var pending: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { isOverRow = $0; update() }
            .popover(isPresented: $isPresented, arrowEdge: .leading) {
                ModelCallsList(model: model, period: period)
                    .onHover { isOverPopover = $0; update() }
            }
            .onChange(of: panelIsOpen) { _, isOpen in
                guard !isOpen else { return }
                pending?.cancel()
                isPresented = false
            }
    }

    /// Opens after a short rest and closes after a grace period, so the
    /// pointer can travel from the row into the popover.
    private func update() {
        pending?.cancel()
        let show = (isOverRow || isOverPopover) && !model.recentCalls.isEmpty
        guard show != isPresented else { return }
        pending = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(show ? 400 : 250))
            guard !Task.isCancelled else { return }
            isPresented = show
        }
    }
}

extension View {
    func modelCallsPopover(_ model: ModelUsage, period: String) -> some View {
        modifier(ModelCallsPopover(model: model, period: period))
    }
}
