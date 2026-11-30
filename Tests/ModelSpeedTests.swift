import AppKit
import SwiftUI

@main @MainActor enum ModelSpeedTests {
    private static var scale: CGFloat = 1
    private static func expect(_ value: Bool, _ message: String) { precondition(value, message) }

    private static func render(_ usage: UsageSummary, prefs: Preferences, into path: URL, diagnostic: Bool = true) throws -> NSBitmapImageRep {
        var theme = Theme.light
        if diagnostic {
            theme.textPrimary = Color(hex: 0xFF0000)
            theme.textSecondary = Color(hex: 0x0000FF)
            theme.cardFill = .white
            theme.cardStroke = .clear
            theme.cardInnerStroke = .clear
            theme.modelPalette = [.clear]
            theme.shareTrack = .clear
        }
        let host = NSHostingView(rootView: ModelBreakdownCard(usage: usage, granularity: .day, basis: .constant(.tokens))
            .environmentObject(prefs)
            .environment(\.theme, theme)
            .environment(\.colorScheme, .light)
            .frame(width: Metrics.panelContentWidth))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        scale = CGFloat(bitmap.pixelsWide) / Metrics.panelContentWidth
        withExtendedLifetime(window) {}
        try bitmap.representation(using: .png, properties: [:])!.write(to: path)
        return bitmap
    }

    private final class NameLayout: ObservableObject {
        @Published var width: CGFloat = 220
        @Published var size: CGFloat = 12
        @Published var showSpeed = false
    }

    private struct NameFixture: View {
        @ObservedObject var layout: NameLayout
        var measure: (ModelNameWidths) -> Void
        var body: some View {
            HStack(spacing: 6) {
                ModelName(text: "deepseek-v4.1-flash", font: .system(size: layout.size, weight: .medium))
                if layout.showSpeed { Text("20 t/s").frame(width: 44) }
            }
            .frame(width: layout.width, alignment: .leading)
            .onPreferenceChange(ModelNameWidthsKey.self, perform: measure)
        }
    }

    private static func testModelTokens() {
        let cases: [(Int, String)] = [
            (0, "0"), (999, "999"), (1_000, "1K"), (999_994, "1000K"),
            (999_995, "1.00M"), (1_000_000, "1.00M"),
            (103_390_000, "103.39M"), (999_990_000, "999.99M"),
            (999_994_999, "999.99M"), (999_995_000, "1.00B"),
            (1_000_000_000, "1.00B"), (2_252_100_000, "2.25B"),
            (1_536_200_000, "1.54B"), (999_995_000_000, "1.00T"),
            (1_000_000_000_000_000, "1.00P"), (Int.max, "9.22E")
        ]
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        for (value, expected) in cases {
            let result = Format.modelTokens(value)
            expect(result == expected, "model tokens \(value): \(result) != \(expected)")
            expect((result as NSString).size(withAttributes: [.font: font]).width <= 54,
                   "model token text must fit its fixed column without ellipsis")
        }
        expect(Format.grouped(2_252_100_000) == "2,252,100,000", "tooltip preserves the full count")
        expect(Format.grouped(Int.max) == "9,223,372,036,854,775,807", "tooltip preserves integer precision")
        expect(Format.compact(2_252_100_000) == "2252.10M", "menu formatting remains unchanged")
        expect(Format.usageHeadline(2_252_100_000) == "2,252.10M", "headline formatting remains unchanged")
        print("Model token formatting checks passed (units, rounding, column width, exact tooltip, unchanged summaries)")
    }

    private static func testModelNameLayout() {
        let layout = NameLayout()
        var measured = ModelNameWidths()
        let host = NSHostingView(rootView: NameFixture(layout: layout) { measured = $0 })
        host.frame = NSRect(x: 0, y: 0, width: 260, height: 40)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
        }
        settle()
        expect(measured.natural > 0 && !measured.isTruncated, "full names have no tooltip")
        layout.width = 50
        settle()
        expect(measured.isTruncated, "actual allocated width enables the name tooltip")
        layout.width = 220
        settle()
        expect(!measured.isTruncated, "widening hides the name tooltip again")
        layout.width = 135
        layout.showSpeed = true
        settle()
        expect(measured.isTruncated, "showing the speed column can enable the tooltip")
        layout.showSpeed = false
        settle()
        expect(!measured.isTruncated, "hiding the speed column restores the full name")
        layout.width = 220
        layout.size = 30
        settle()
        expect(measured.isTruncated, "font changes update natural text width")
        layout.size = 12
        settle()
        expect(!measured.isTruncated, "restoring the font removes the tooltip")
        withExtendedLifetime(window) {}
    }

    private static func inkRows(_ image: NSBitmapImageRep, x: Range<Int>, blue: Bool, y: Range<Int>) -> Set<Int> {
        Set(y.filter { py in
            x.contains { px in
                guard let c = image.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else { return false }
                return blue ? c.blueComponent > 0.6 && c.redComponent < 0.4 && c.greenComponent < 0.4
                    : c.redComponent > 0.6 && c.blueComponent < 0.4 && c.greenComponent < 0.4
            }
        })
    }

    private static func footerIcons(dark: Bool, into path: URL) throws {
        let theme = dark ? Theme.dark : Theme.light
        let host = NSHostingView(rootView: VStack(spacing: 12) {
            ForEach([false, true], id: \.self) { active in
                HStack(spacing: 16) {
                    ForEach(UsageScope.allCases, id: \.self) { scope in
                        VStack {
                            IconMenu(symbol: scope.footerSymbol,
                                     tint: active ? scope.category.map { theme.categorySeries($0) } ?? theme.textPrimary : theme.textPrimary,
                                     tool: scope.tool, action: {})
                                .frame(width: 22, height: 22)
                                .accessibilityLabel("用量范围：\(scope.title)")
                            Text(scope.title).font(.system(size: 11)).foregroundStyle(theme.textPrimary)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(theme.panelFill)
        .background(dark ? Color.black : Color.white)
        .environment(\.theme, theme)
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.isSnapshot, true))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0, "all four footer icons render in both themes")
        try bitmap.representation(using: .png, properties: [:])!.write(to: path)
        withExtendedLifetime(window) {}
    }

    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        expect(UsageScope.combined.footerSymbol == "square.stack.3d.up", "combined keeps its stacked symbol")
        expect(UsageScope.other.footerSymbol == "ellipsis.circle", "other has its own symbol")
        expect(UsageScope.combined.footerSymbol != UsageScope.other.footerSymbol, "non-brand scope symbols must differ")
        expect(UsageScope.claudeCode.tool == .claudeCode && UsageScope.codex.tool == .codex,
               "Claude and Codex retain their brand icons")
        expect(UsageScope.combined.tool == nil && UsageScope.other.tool == nil,
               "combined and other use system symbols")
        for scope in UsageScope.allCases {
            expect(NSImage(systemSymbolName: scope.footerSymbol, accessibilityDescription: scope.title) != nil,
                   "each footer symbol exists on the running macOS")
        }
        let prefs = Preferences(defaults: UserDefaults(suiteName: "Clio.ModelSpeedTests.\(UUID())")!)
        let speed = OutputSpeed(outputTokens: 800, duration: 40, samples: 2)
        let model = "deepseek-v4.1-flash-preview-long-version"
        let detail = ModelSourceUsage(tool: .codex, model: "gateway/" + model, tokens: 12_345, cost: 1.23, outputSpeed: speed)
        let rows = [ModelUsage(model: model, displayName: model, tokens: 12_345, cost: 1.23, outputSpeed: speed, sources: [detail]),
                    ModelUsage(model: model + "-2", displayName: model + "-2", tokens: 12_345, cost: 1.23, outputSpeed: speed, sources: [detail])]
        let usage = UsageSummary(totals: [.day: .init(input: 24_690)], previousTotals: [:], costs: [.day: 2.46],
                                 buckets: [:], models: [.day: rows], dailyTokens: [:], activity: .empty,
                                 outputSpeeds: [.day: speed + speed])
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        try footerIcons(dark: false, into: folder.appending(path: "footer-light.png"))
        try footerIcons(dark: true, into: folder.appending(path: "footer-dark.png"))
        let card = try render(usage, prefs: prefs, into: folder.appending(path: "speed.png"))
        let rowBand = Int(40 * scale)..<(card.pixelsHigh - Int(9 * scale))
        expect(!inkRows(card, x: Int(265 * scale)..<Int(309 * scale), blue: true, y: rowBand).isEmpty,
               "the speed column is always shown")
        expect(!inkRows(card, x: Int(150 * scale)..<Int(205 * scale), blue: false, y: rowBand).isEmpty,
               "token figures keep their column beside the speed")
        let header = 0..<Int(29 * scale)
        let centers = [(12, 112), (269, 309)].map { left, right -> Double in
            let ink = inkRows(card, x: Int(CGFloat(left) * scale)..<Int(CGFloat(right) * scale), blue: true, y: header)
            expect(!ink.isEmpty, "each header label must be visible")
            return Double(ink.min()! + ink.max()!) / 2 / Double(scale)
        }
        expect(centers.max()! - centers.min()! <= 1.25, "title and basis button have aligned visual centers")
        _ = try render(usage, prefs: prefs, into: folder.appending(path: "aligned-speed.png"), diagnostic: false)
        expect(usage.models[.day]?.allSatisfy { $0.outputSpeed.tokensPerSecond == 20 && $0.sources.first?.outputSpeed.samples == 2 } == true,
               "speed calculation and source details remain available")
        testModelTokens()
        testModelNameLayout()
        print("Model name truncation checks passed (allocated width, speed column, widening and font changes)")
        print("Model speed checks passed (speed column always shown, header centers, token column and speed details)")
        print("Rendered card: \(Double(card.pixelsWide) / Double(scale)) x \(Double(card.pixelsHigh) / Double(scale)) points")
    }
}
