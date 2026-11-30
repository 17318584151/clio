import SwiftUI

/// A model's latest responses in the selected period, one row per call.
struct ModelCallsList: View {
    @Environment(\.theme) private var theme
    let model: ModelUsage
    let period: String
    var color: Color

    private static let rowHeight: CGFloat = 20
    private static let visibleRows = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(model.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 16)
                Text("\(period) · 最近 \(model.recentCalls.count) 次")
                    .foregroundStyle(theme.textSecondary)
            }
            VStack(spacing: 2) {
                CallRow(time: "时间", input: "输入", output: "输出", cacheRead: "缓存读",
                        cacheWrite: "缓存写", cost: "费用", duration: "耗时")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(theme.textTertiary)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(model.recentCalls.enumerated()), id: \.element.id) { index, call in
                            CallRow(call)
                                .foregroundStyle(theme.textPrimary)
                                .frame(height: Self.rowHeight)
                                .background(index.isMultiple(of: 2) ? theme.textPrimary.opacity(0.04) : .clear,
                                            in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: CGFloat(min(model.recentCalls.count, Self.visibleRows)) * Self.rowHeight)
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .fixedSize()
    }
}

/// One line of the call table; the header uses the same columns.
private struct CallRow: View {
    var time, input, output, cacheRead, cacheWrite, cost, duration: String

    init(time: String, input: String, output: String, cacheRead: String,
         cacheWrite: String, cost: String, duration: String) {
        (self.time, self.input, self.output, self.cacheRead) = (time, input, output, cacheRead)
        (self.cacheWrite, self.cost, self.duration) = (cacheWrite, cost, duration)
    }

    init(_ call: ModelCall) {
        self.init(time: Format.callTime(call.timestamp),
                  input: Format.callTokens(call.counts.input),
                  output: Format.callTokens(call.counts.output),
                  cacheRead: Format.callTokens(call.counts.cacheRead),
                  cacheWrite: Format.callTokens(call.counts.cacheWrite),
                  cost: Format.callCost(call.cost),
                  duration: Format.callDuration(call.duration))
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(time).frame(width: 62, alignment: .leading)
            cell(input, 40)
            cell(output, 44)
            cell(cacheRead, 48)
            cell(cacheWrite, 44)
            cell(cost, 50)
            cell(duration, 42)
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
    }

    private func cell(_ text: String, _ width: CGFloat) -> some View {
        Text(text).frame(width: width, alignment: .trailing)
    }
}

/// Shows the model's recent calls in a popover while the pointer rests on
/// its row or on the popover itself.
private struct ModelCallsPopover: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.panelIsOpen) private var panelIsOpen
    let model: ModelUsage
    let period: String
    let color: Color

    @State private var isPresented = false
    @State private var isOverRow = false
    @State private var isOverPopover = false
    @State private var pending: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { isOverRow = $0; update() }
            .popover(isPresented: $isPresented, arrowEdge: .leading) {
                ModelCallsList(model: model, period: period, color: color)
                    .presentationBackground(theme.menuFill)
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
            try? await Task.sleep(for: .milliseconds(show ? 250 : 200))
            guard !Task.isCancelled else { return }
            isPresented = show
        }
    }
}

extension View {
    func modelCallsPopover(_ model: ModelUsage, period: String, color: Color) -> some View {
        modifier(ModelCallsPopover(model: model, period: period, color: color))
    }
}
