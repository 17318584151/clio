import AppKit
import SwiftUI

@main
@MainActor
enum MenuBarQuotaTests {
    // Without percentages the label is 26×13 points: 4-point horizontal and
    // 2-point vertical padding around two 18×3 bars spaced 3 points apart.
    static let scale = 8.0
    static let barStart = 4.0
    static let barWidth = 18.0
    static let fiveHourY = 3.5
    static let weekY = 9.5

    static func render(_ label: MenuBarQuotaLabel, background: Color) -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: label.background(background))
        renderer.scale = scale
        return NSBitmapImageRep(cgImage: renderer.cgImage!)
    }

    static func color(_ bitmap: NSBitmapImageRep, fraction: Double, y: Double) -> NSColor {
        let x = Int(((barStart + barWidth * fraction) * scale).rounded())
        return bitmap.colorAt(x: x, y: Int((y * scale).rounded()))!.usingColorSpace(.deviceRGB)!
    }

    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let bitmap = render(MenuBarQuotaLabel(fiveHourFraction: 0.30, weekFraction: 0.12,
                                              isDark: true, showsPercentages: false),
                            background: .black)
        for (used, y) in [(0.30, fiveHourY), (0.12, weekY)] {
            let filled = color(bitmap, fraction: used - 0.04, y: y).brightnessComponent
            let gap = color(bitmap, fraction: used + 0.04, y: y).brightnessComponent
            guard filled > 0.7, gap < 0.4 else {
                print("\(Int(used * 100))% used bar is inaccurate: filled=\(filled), gap=\(gap)")
                exit(1)
            }
        }
        for isDark in [false, true] {
            let cases: [(used: Int, hex: UInt32)] = [
                (0, isDark ? 0x409CFF : 0x0A84FF), (19, isDark ? 0x409CFF : 0x0A84FF),
                (20, isDark ? 0x30D158 : 0x28B446), (39, isDark ? 0x30D158 : 0x28B446),
                (40, isDark ? 0xFFD60A : 0xE5A900), (59, isDark ? 0xFFD60A : 0xE5A900),
                (60, isDark ? 0xFF8F1F : 0xFF7A00), (79, isDark ? 0xFF8F1F : 0xFF7A00),
                (80, isDark ? 0xFF453A : 0xFF3B30), (100, isDark ? 0xFF453A : 0xFF3B30),
            ]
            for (used, hex) in cases {
                let usedFraction = Double(used) / 100
                // For 0% the fill width is 0, so test 0% via Theme.quotaColor and sample bar pixels when > 0.
                let theme = isDark ? Theme.dark : Theme.light
                if used == 0 {
                    guard theme.quotaColor(0.0) == theme.quotaSteps[0] else {
                        print("Theme 0% quota color mismatch: dark=\(isDark)")
                        exit(1)
                    }
                    continue
                }
                let colors = render(MenuBarQuotaLabel(fiveHourFraction: usedFraction, weekFraction: usedFraction,
                                                      isDark: isDark, showsPercentages: false),
                                    background: isDark ? .black : .white)
                let expected = [Double((hex >> 16) & 0xFF) / 255,
                                Double((hex >> 8) & 0xFF) / 255,
                                Double(hex & 0xFF) / 255]
                let sample = min(0.15, usedFraction / 2)
                for y in [fiveHourY, weekY] {
                    let actual = color(colors, fraction: sample, y: y)
                    let components = [actual.redComponent, actual.greenComponent, actual.blueComponent]
                    guard zip(components, expected).allSatisfy({ abs($0 - $1) < 0.1 }) else {
                        print("Quota bar color is incorrect: dark=\(isDark), used=\(used), y=\(y), actual=\(components), expected=\(expected)")
                        exit(1)
                    }
                }
            }
        }
        // Hourly rotation steps through every preset, changing only on the local hour.
        let zone = TimeZone(secondsFromGMT: 5 * 3600 + 1800)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 9))!
        let hourly = (0..<ThemePreset.allCases.count).map {
            ThemePreset.hourly(at: start.addingTimeInterval(Double($0) * 3600), timeZone: zone)
        }
        guard Set(hourly).count == ThemePreset.allCases.count,
              ThemePreset.hourly(at: start.addingTimeInterval(3599), timeZone: zone) == hourly[0] else {
            print("Hourly theme rotation is incorrect: \(hourly)")
            exit(1)
        }
        print("Quota bar proportion and color checks passed")
    }
}
