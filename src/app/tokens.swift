// tokens.swift - every colour, font, radius and spacing step the app uses. Nothing else in src/app names a raw colour
// or font size. Values are the shadcn/ui neutral theme (https://ui.shadcn.com/docs/theming), written in oklch as
// published there and converted to sRGB at launch.
import AppKit
import SwiftUI

struct OKLCH {
    let l: Double, c: Double, h: Double, a: Double
    init(_ l: Double, _ c: Double = 0, _ h: Double = 0, a: Double = 1) { self.l = l; self.c = c; self.h = h; self.a = a }

    /// linear-light sRGB, may be outside 0...1 (Björn Ottosson's OKLab matrices, as in CSS Color 4)
    private func linear(_ chroma: Double) -> (Double, Double, Double) {
        let r = h * .pi / 180, A = chroma * cos(r), B = chroma * sin(r)
        let l1 = l + 0.3963377774 * A + 0.2158037573 * B
        let m1 = l - 0.1055613458 * A - 0.0638541728 * B
        let s1 = l - 0.0894841775 * A - 1.2914855480 * B
        let L = l1 * l1 * l1, M = m1 * m1 * m1, S = s1 * s1 * s1
        return (4.0767416621 * L - 3.3077115913 * M + 0.2309699292 * S,
                -1.2684380046 * L + 2.6097574011 * M - 0.3413193965 * S,
                -0.0041960863 * L - 0.7034186147 * M + 1.7076147010 * S)
    }
    /// gamma-encoded sRGB. Colours outside sRGB lose chroma until they fit, so hue and lightness stay put.
    var srgb: (r: Double, g: Double, b: Double) {
        let eps = 0.0005
        func fits(_ v: (Double, Double, Double)) -> Bool { [v.0, v.1, v.2].allSatisfy { $0 >= -eps && $0 <= 1 + eps } }
        var v = linear(c)
        if !fits(v) {
            var lo = 0.0, hi = c
            for _ in 0..<24 { let mid = (lo + hi) / 2; if fits(linear(mid)) { lo = mid } else { hi = mid } }
            v = linear(lo)
        }
        func enc(_ x: Double) -> Double {
            let x = min(1, max(0, x))
            return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
        }
        return (enc(v.0), enc(v.1), enc(v.2))
    }
    var hex: String { let c = srgb; return String(format: "#%02x%02x%02x", Int((c.r * 255).rounded()), Int((c.g * 255).rounded()), Int((c.b * 255).rounded())) }
    var nsColor: NSColor { let c = srgb; return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: a) }
}

enum Tok {
    static func pair(_ light: OKLCH, _ dark: OKLCH) -> Color {
        let l = light.nsColor, d = dark.nsColor
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? d : l })
    }
    // surfaces and text
    static let background = pair(OKLCH(1), OKLCH(0.145))
    static let foreground = pair(OKLCH(0.145), OKLCH(0.985))
    static let card = pair(OKLCH(1), OKLCH(0.205))
    static let sidebar = pair(OKLCH(0.985), OKLCH(0.205))
    static let muted = pair(OKLCH(0.97), OKLCH(0.269))
    static let mutedForeground = pair(OKLCH(0.556), OKLCH(0.708))
    static let accent = pair(OKLCH(0.97), OKLCH(0.269))
    static let border = pair(OKLCH(0.922), OKLCH(1, a: 0.10))
    static let input = pair(OKLCH(0.922), OKLCH(1, a: 0.15))
    static let ring = pair(OKLCH(0.708), OKLCH(0.556))
    // actions and states
    static let primary = pair(OKLCH(0.205), OKLCH(0.922))
    static let primaryForeground = pair(OKLCH(0.985), OKLCH(0.205))
    static let destructive = pair(OKLCH(0.577, 0.245, 27.325), OKLCH(0.704, 0.191, 22.216))
    static let warning = pair(OKLCH(0.84, 0.16, 84), OKLCH(0.41, 0.11, 46))
    static let warningForeground = pair(OKLCH(0.28, 0.07, 46), OKLCH(0.99, 0.02, 95))
    // charts: light uses chart-1..3 (4 and 5 are too pale on white for a 2 pt line). Dark uses chart-2, 3 and 4,
    // because dark chart-1 has less than 3:1 contrast on the card. tests/ checks the contrast of all six.
    static let chart1 = pair(OKLCH(0.646, 0.222, 41.116), OKLCH(0.696, 0.17, 162.48))
    static let chart2 = pair(OKLCH(0.6, 0.118, 184.704), OKLCH(0.769, 0.188, 70.08))
    static let chart3 = pair(OKLCH(0.398, 0.07, 227.392), OKLCH(0.627, 0.265, 303.9))
    static func cluster(_ t: Int) -> Color { t == 0 ? chart1 : t == 1 ? chart2 : t == 2 ? chart3 : mutedForeground }

    // radius: base 10, sm x0.6, md x0.8, xl x1.4
    static let radiusSm: CGFloat = 6, radiusMd: CGFloat = 8, radius: CGFloat = 10, radiusXl: CGFloat = 14
    // spacing steps
    static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16, s6: CGFloat = 24
    static let control: CGFloat = 32
    // type
    static let pageTitle = Font.system(size: 20, weight: .semibold)
    static let cardTitle = Font.system(size: 14, weight: .semibold)
    static let body = Font.system(size: 13)
    static let bodyMedium = Font.system(size: 13, weight: .medium)
    static let small = Font.system(size: 12)
    static let axis = Font.system(size: 11).monospacedDigit()
    static let mono = Font.system(size: 11, design: .monospaced)
    static let figure = Font.system(size: 22, weight: .semibold).monospacedDigit()
}
