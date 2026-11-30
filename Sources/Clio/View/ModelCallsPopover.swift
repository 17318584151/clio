import AppKit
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
                        cacheWrite: "缓存写", cost: "费用", duration: "耗时", speed: "速度")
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
    var time, input, output, cacheRead, cacheWrite, cost, duration, speed: String

    init(time: String, input: String, output: String, cacheRead: String,
         cacheWrite: String, cost: String, duration: String, speed: String) {
        (self.time, self.input, self.output, self.cacheRead) = (time, input, output, cacheRead)
        (self.cacheWrite, self.cost, self.duration, self.speed) = (cacheWrite, cost, duration, speed)
    }

    init(_ call: ModelCall) {
        self.init(time: Format.callTime(call.timestamp),
                  input: Format.callTokens(call.counts.input),
                  output: Format.callTokens(call.counts.output),
                  cacheRead: Format.callTokens(call.counts.cacheRead),
                  cacheWrite: Format.callTokens(call.counts.cacheWrite),
                  cost: Format.callCost(call.cost),
                  duration: Format.callDuration(call.duration),
                  speed: Format.callSpeed(call.outputSpeed))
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
            cell(speed, 52)
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
    }

    private func cell(_ text: String, _ width: CGFloat) -> some View {
        Text(text).frame(width: width, alignment: .trailing)
    }
}

/// One floating card shared by every model row. Moving between rows swaps its
/// content in place instead of closing one popover and opening another.
@MainActor
final class HoverCard {
    static let shared = HoverCard()

    private var window: NSPanel?
    private var hosting: NSHostingView<AnyView>?
    private weak var anchor: NSView?
    private var isOverCard = false
    private var pending: Task<Void, Never>?

    /// The pointer entered `anchor`. The first card waits a moment so a
    /// pointer passing through does not flash it; later rows switch at once.
    func enter(_ anchor: NSView, content: AnyView) {
        pending?.cancel()
        self.anchor = anchor
        if window?.isVisible == true {
            present(content, beside: anchor)
            return
        }
        pending = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, self.anchor === anchor else { return }
            present(content, beside: anchor)
        }
    }

    func leave(_ anchor: NSView) {
        guard self.anchor === anchor else { return }
        self.anchor = nil
        scheduleHide()
    }

    func hide() {
        pending?.cancel()
        anchor = nil
        isOverCard = false
        guard let window, window.isVisible else { return }
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    /// Leaves time for the pointer to cross from the row onto the card.
    private func scheduleHide() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, anchor == nil, !isOverCard else { return }
            hide()
        }
    }

    private func present(_ content: AnyView, beside anchor: NSView) {
        guard let parent = anchor.window, let screen = parent.screen else { return }
        let window = self.window ?? makeWindow()
        let card = AnyView(content.onHover { [weak self] inside in
            self?.isOverCard = inside
            if inside { self?.pending?.cancel() } else { self?.scheduleHide() }
        })
        hosting?.rootView = card
        let size = hosting?.fittingSize ?? .zero

        // Beside the panel, level with the row, kept on screen.
        let row = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let visible = screen.visibleFrame
        let gap: CGFloat = 8
        var x = parent.frame.minX - gap - size.width
        if x < visible.minX { x = parent.frame.maxX + gap }
        let y = min(max(row.midY - size.height / 2, visible.minY), visible.maxY - size.height)
        let frame = NSRect(x: x, y: y, width: size.width, height: size.height)

        if window.isVisible {
            window.setFrame(frame, display: true)
        } else {
            window.setFrame(frame, display: false)
            window.alphaValue = 0
            parent.addChildWindow(window, ordered: .above)
            window.orderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                window.animator().alphaValue = 1
            }
        }
        window.invalidateShadow()
    }

    private func makeWindow() -> NSPanel {
        let hosting = NSHostingView(rootView: AnyView(EmptyView()))
        self.hosting = hosting
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.contentView = hosting
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isMovable = false
        self.window = window
        return window
    }
}

/// The card's rounded, opaque chrome in the panel's colors.
private struct HoverCardChrome<Content: View>: View {
    @Environment(\.theme) private var theme
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
        content
            .background(theme.menuFill, in: shape)
            .overlay(shape.strokeBorder(theme.panelStroke, lineWidth: 0.5))
    }
}

/// Holds the row's backing view, which places the card on screen.
private final class AnchorBox {
    weak var view: NSView?
}

private struct AnchorReader: NSViewRepresentable {
    let box: AnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        box.view = view
    }
}

/// Shows the model's recent calls in the shared hover card.
private struct ModelCallsHover: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelIsOpen) private var panelIsOpen
    let model: ModelUsage
    let period: String
    let color: Color

    @State private var anchor = AnchorBox()

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background(AnchorReader(box: anchor))
            .onHover { inside in
                guard let view = anchor.view, !model.recentCalls.isEmpty else { return }
                if inside {
                    HoverCard.shared.enter(view, content: AnyView(
                        HoverCardChrome { ModelCallsList(model: model, period: period, color: color) }
                            .environment(\.theme, theme)
                            .environment(\.colorScheme, colorScheme)))
                } else {
                    HoverCard.shared.leave(view)
                }
            }
            .onChange(of: panelIsOpen) { _, isOpen in
                if !isOpen { HoverCard.shared.hide() }
            }
    }
}

extension View {
    func modelCallsPopover(_ model: ModelUsage, period: String, color: Color) -> some View {
        modifier(ModelCallsHover(model: model, period: period, color: color))
    }
}
