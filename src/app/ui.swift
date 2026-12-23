// ui.swift - the shared controls, drawn from tokens.swift only. Shapes and states follow shadcn/ui (card, button, switch,
// tabs, input, alert, table) translated to SwiftUI.
import AppKit
import SwiftUI

private struct WideKey: EnvironmentKey { static let defaultValue = true }
private struct NoScrollKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var wide: Bool { get { self[WideKey.self] } set { self[WideKey.self] = newValue } }
    var noScroll: Bool { get { self[NoScrollKey.self] } set { self[NoScrollKey.self] = newValue } }   // render modes only
}

// MARK: - containers

struct Card<Content: View, Trailing: View>: View {
    let title: String
    var note: String? = nil
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: Tok.s3) {
            HStack(alignment: .center, spacing: Tok.s2) {
                Text(title).font(Tok.cardTitle).accessibilityAddTraits(.isHeader)
                Spacer(minLength: Tok.s2)
                trailing
            }
            if let note { Note(note) }
            content
        }
        .padding(Tok.s4)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: Tok.radiusXl, style: .continuous).fill(Tok.card))
        .overlay(RoundedRectangle(cornerRadius: Tok.radiusXl, style: .continuous).strokeBorder(Tok.border))
    }
}
extension Card where Trailing == EmptyView {
    init(title: String, note: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, note: note, trailing: { EmptyView() }, content: content)
    }
}

/// Two columns when there is room, one below the other when there is not.
struct Split<A: View, B: View>: View {
    @Environment(\.wide) private var wide
    @ViewBuilder var a: A
    @ViewBuilder var b: B
    var body: some View {
        if wide {
            HStack(alignment: .top, spacing: Tok.s4) { VStack(spacing: Tok.s4) { a }; VStack(spacing: Tok.s4) { b } }
        } else {
            VStack(spacing: Tok.s4) { a; b }
        }
    }
}

struct Note: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(verbatim: text).font(Tok.small).foregroundStyle(Tok.mutedForeground).fixedSize(horizontal: false, vertical: true)
    }
}
struct Rule: View { var body: some View { Rectangle().fill(Tok.border).frame(height: 1) } }

/// label on the left, value on the right edge
struct Row: View {
    let label: String, value: String
    var bad = false
    init(_ l: String, _ v: String, bad: Bool = false) { label = l; value = v; self.bad = bad }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tok.s3) {
            Text(label).font(Tok.body).foregroundStyle(Tok.mutedForeground).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Tok.s2)
            Text(verbatim: value).font(Tok.bodyMedium.monospacedDigit()).foregroundStyle(bad ? Tok.destructive : value == "unavailable" ? Tok.mutedForeground : Tok.foreground)
                .multilineTextAlignment(.trailing).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct Meter: View {
    let value: Double          // percent
    var color: Color = Tok.primary
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Tok.muted)
                Capsule().fill(color).frame(width: max(0, min(1, value / 100)) * g.size.width)
            }
        }
        .frame(height: 6).accessibilityHidden(true)
    }
}

// MARK: - controls

struct AppButton: ButtonStyle {
    enum Kind { case primary, outline, ghost, destructive }
    var kind: Kind = .outline
    var compact = false
    func makeBody(configuration c: Configuration) -> some View { Inner(c: c, kind: kind, compact: compact) }
    private struct Inner: View {
        let c: ButtonStyle.Configuration, kind: Kind, compact: Bool
        @Environment(\.isEnabled) private var on
        @State private var hover = false
        var fill: Color {
            switch kind {
            case .primary: return Tok.primary.opacity(hover ? 0.9 : 1)
            case .destructive: return Tok.destructive.opacity(hover ? 0.9 : 1)
            case .outline: return hover ? Tok.accent : Tok.card
            case .ghost: return hover ? Tok.accent : .clear
            }
        }
        var body: some View {
            c.label.font(compact ? Tok.small.weight(.medium) : Tok.bodyMedium).lineLimit(1)
                .foregroundStyle(kind == .primary ? Tok.primaryForeground : kind == .destructive ? Color.white : Tok.foreground)
                .padding(.horizontal, compact ? 10 : 14).frame(height: compact ? 26 : Tok.control)
                .background(RoundedRectangle(cornerRadius: Tok.radiusMd).fill(fill))
                .overlay(RoundedRectangle(cornerRadius: Tok.radiusMd).strokeBorder(kind == .outline ? Tok.input : .clear))
                .contentShape(Rectangle()).contentShape(.focusEffect, RoundedRectangle(cornerRadius: Tok.radiusMd))
                .opacity(on ? (c.isPressed ? 0.8 : 1) : 0.5)
                .onHover { hover = $0 && on }
        }
    }
}

struct AppSwitch: ToggleStyle {
    var bare = false            // only the track; the label stays for VoiceOver
    func makeBody(configuration c: Configuration) -> some View { Inner(c: c, bare: bare) }
    private struct Inner: View {
        let c: ToggleStyle.Configuration, bare: Bool
        @Environment(\.isEnabled) private var on
        @Environment(\.accessibilityReduceMotion) private var still
        var body: some View {
            Button { c.isOn.toggle() } label: {
                HStack(spacing: Tok.s3) {
                    if !bare {
                        c.label.font(Tok.body).foregroundStyle(Tok.foreground).multilineTextAlignment(.leading)
                        Spacer(minLength: Tok.s2)
                    }
                    ZStack(alignment: c.isOn ? .trailing : .leading) {
                        Capsule().fill(c.isOn ? Tok.primary : Tok.input)
                        Circle().fill(c.isOn ? Tok.primaryForeground : Tok.background).padding(2)
                    }
                    .frame(width: 34, height: 20)
                    .animation(still ? nil : .easeOut(duration: 0.15), value: c.isOn)
                }
                .contentShape(Rectangle()).contentShape(.focusEffect, RoundedRectangle(cornerRadius: Tok.radiusSm))
            }
            .buttonStyle(.plain).opacity(on ? 1 : 0.5)
            .accessibilityRepresentation { Toggle(isOn: c.$isOn) { c.label } }
        }
    }
}

/// switch with an explanation under its label
struct SwitchRow: View {
    let title: String
    var detail: String? = nil
    @Binding var isOn: Bool
    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Tok.bodyMedium)
                if let detail { Text(verbatim: detail).font(Tok.small).foregroundStyle(Tok.mutedForeground).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .toggleStyle(AppSwitch())
    }
}

struct Tabs<T: Hashable>: View {
    let label: String
    let options: [(T, String)]
    @Binding var selection: T
    var fill = false
    @Environment(\.isEnabled) private var on
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                let o = options[i], sel = o.0 == selection
                Button { selection = o.0 } label: {
                    Text(o.1).font(Tok.small.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(sel ? Tok.foreground : Tok.mutedForeground)
                        .padding(.horizontal, 10).frame(maxWidth: fill ? .infinity : nil).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: Tok.radiusSm).fill(sel ? Tok.background : .clear))
                        .overlay(RoundedRectangle(cornerRadius: Tok.radiusSm).strokeBorder(sel ? Tok.border : .clear))
                        .contentShape(Rectangle()).contentShape(.focusEffect, RoundedRectangle(cornerRadius: Tok.radiusSm))
                }
                .buttonStyle(.plain).accessibilityAddTraits(sel ? .isSelected : [])
            }
        }
        .padding(3).background(RoundedRectangle(cornerRadius: Tok.radiusMd).fill(Tok.muted))
        .opacity(on ? 1 : 0.5)
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

/// Integer field. Out-of-range input is clamped when it is committed, as before.
struct NumInput: View {
    let label: String, unit: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    @FocusState private var focus: Bool
    var body: some View {
        HStack(spacing: Tok.s1) {
            TextField(label, value: Binding(get: { value }, set: { let v = min(max($0, range.lowerBound), range.upperBound); if v != value { value = v } }),
                      format: .number.grouping(.never))
                .textFieldStyle(.plain).font(Tok.body.monospacedDigit()).multilineTextAlignment(.trailing).focused($focus).labelsHidden()
                .padding(.horizontal, Tok.s2).frame(width: 64, height: 28)
                .overlay(RoundedRectangle(cornerRadius: Tok.radiusMd).strokeBorder(focus ? Tok.ring : Tok.input, lineWidth: focus ? 2 : 1))
            Text(unit).font(Tok.small).foregroundStyle(Tok.mutedForeground)
        }
        .accessibilityLabel(label)
    }
}

/// alert box: only for something that is true right now
struct Banner<Action: View>: View {
    enum Kind { case info, warning, error }
    let kind: Kind, text: String
    @ViewBuilder var action: Action
    var body: some View {
        HStack(alignment: .center, spacing: Tok.s3) {
            Text(verbatim: text).font(Tok.body).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .foregroundStyle(kind == .warning ? Tok.warningForeground : kind == .error ? Tok.destructive : Tok.foreground)
            Spacer(minLength: 0)
            action
        }
        .padding(.horizontal, Tok.s3).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Tok.radius).fill(kind == .warning ? Tok.warning : Tok.card))
        .overlay(RoundedRectangle(cornerRadius: Tok.radius).strokeBorder(kind == .error ? Tok.destructive : Tok.border))
    }
}
extension Banner where Action == EmptyView {
    init(kind: Kind, text: String) { self.init(kind: kind, text: text, action: { EmptyView() }) }
}

// MARK: - history chart

struct Series: Identifiable {
    let metric: Metric, name: String, color: Color
    var scale = 1.0
    var id: Int { metric.rawValue }
}

/// One unit, one axis. Hover reads values at that time. A gap in the line means nothing was recorded.
struct HistoryChart: View {
    @ObservedObject var store: Store
    let series: [Series]
    let unit: String
    var top: Double? = nil
    var digits = 0
    var height: CGFloat = 130
    @State private var hover: CGFloat? = nil
    private let axisW: CGFloat = 40, xH: CGFloat = 16

    static func ticks(_ mx: Double) -> [Double] {
        guard mx > 0 else { return [0, 1] }
        let raw = mx / 3, p = pow(10, floor(log10(raw))), f = raw / p
        let step = (f <= 1 ? 1 : f <= 2 ? 2 : f <= 2.5 ? 2.5 : f <= 5 ? 5 : 10) * p
        return Array(stride(from: 0, through: (mx / step).rounded(.up) * step + step / 1000, by: step))
    }
    private func text(_ v: Double?) -> String { v.map { String(format: "%.\(digits)f", $0) + (unit == "%" ? "" : " ") + unit } ?? "unavailable" }

    var body: some View {
        let now = Date().timeIntervalSince1970, range = Double(store.range.rawValue)
        let runs = series.map { s in store.history.runs(s.metric, range: range, now: now).map { $0.map { (t: $0.t, v: $0.v * s.scale) } } }
        // a rate axis covers at least 0.1 MB/s, so background noise does not fill the chart
        let mx = max(top ?? (unit == "MB/s" ? 0.1 : 0), runs.joined().joined().map(\.v).max() ?? 0)
        let ticks = Self.ticks(mx > 0 ? mx : 1), hi = top.map { mx <= $0 ? $0 : ticks.last! } ?? ticks.last!
        VStack(alignment: .leading, spacing: Tok.s2) {
            GeometryReader { g in
                let plotW = g.size.width - axisW
                let ht = hover.map { now - range + Double(max(0, min(1, ($0 - axisW) / plotW))) * range }
                VStack(alignment: .leading, spacing: Tok.s2) {
                    HStack(spacing: Tok.s4) {
                        ForEach(series.indices, id: \.self) { i in
                            let v = ht.map { nearest(runs[i], $0, within: max(range / 60, 20)) } ?? store.last(series[i].metric).map { $0 * series[i].scale }
                            HStack(spacing: 6) {
                                if series.count > 1 {
                                    RoundedRectangle(cornerRadius: 1).fill(series[i].color).frame(width: 12, height: 3)
                                    Text(series[i].name).foregroundStyle(Tok.mutedForeground)
                                }
                                Text(verbatim: text(v)).fontWeight(.medium).monospacedDigit()
                            }
                        }
                        Spacer(minLength: 0)
                        if let ht { Text(Self.clock(ht, range)).foregroundStyle(Tok.mutedForeground).monospacedDigit() }
                    }
                    .font(Tok.small).lineLimit(1).frame(height: 16)
                    Canvas { c, sz in
                        let h = sz.height - xH
                        func y(_ v: Double) -> CGFloat { h - CGFloat(v / hi) * (h - 6) }
                        func x(_ t: Double) -> CGFloat { axisW + CGFloat((t - now + range) / range) * plotW }
                        for t in ticks where t <= hi * 1.001 {
                            c.stroke(Path { $0.move(to: CGPoint(x: axisW, y: y(t))); $0.addLine(to: CGPoint(x: sz.width, y: y(t))) }, with: .color(Tok.border), lineWidth: 1)
                            c.draw(Text(verbatim: t == t.rounded() ? String(format: "%.0f", t) : String(format: "%g", (t * 100).rounded() / 100)).font(Tok.axis).foregroundColor(Tok.mutedForeground),
                                   at: CGPoint(x: axisW - 6, y: y(t)), anchor: .trailing)
                        }
                        for (i, a) in [(0.0, UnitPoint.bottomLeading), (0.5, .bottom), (1.0, .bottomTrailing)].enumerated() {
                            c.draw(Text(i == 2 ? "now" : Self.clock(now - range * (1 - a.0), range)).font(Tok.axis).foregroundColor(Tok.mutedForeground),
                                   at: CGPoint(x: axisW + CGFloat(a.0) * plotW, y: sz.height), anchor: a.1)
                        }
                        for (i, rs) in runs.enumerated() { for r in rs {
                            if r.count == 1 { c.fill(Path(ellipseIn: CGRect(x: x(r[0].t) - 1.5, y: y(r[0].v) - 1.5, width: 3, height: 3)), with: .color(series[i].color)); continue }
                            c.stroke(Path { p in p.move(to: CGPoint(x: x(r[0].t), y: y(r[0].v))); for q in r.dropFirst() { p.addLine(to: CGPoint(x: x(q.t), y: y(q.v))) } },
                                     with: .color(series[i].color), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        } }
                        if let ht { c.stroke(Path { $0.move(to: CGPoint(x: x(ht), y: 0)); $0.addLine(to: CGPoint(x: x(ht), y: h)) }, with: .color(Tok.ring), lineWidth: 1) }
                    }
                    .frame(height: height)
                    .onContinuousHover { if case .active(let p) = $0, p.x >= axisW { hover = p.x } else { hover = nil } }
                }
            }
            .frame(height: height + 16 + Tok.s2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(series.map { s in "\(s.name): \(text(store.last(s.metric).map { $0 * s.scale }))" }.joined(separator: ", ") + ", last \(store.range.label)")
    }
    private func nearest(_ runs: [[(t: Double, v: Double)]], _ t: Double, within w: Double) -> Double? {
        guard let p = runs.joined().min(by: { abs($0.t - t) < abs($1.t - t) }), abs(p.t - t) <= w else { return nil }
        return p.v
    }
    private static let hm: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
    private static let hms: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    static func clock(_ t: Double, _ range: Double) -> String { (range <= 900 ? hms : hm).string(from: Date(timeIntervalSince1970: t)) }
}

struct RangePicker: View {
    @ObservedObject var store: Store
    var body: some View { Tabs(label: "History range", options: HistRange.allCases.map { ($0, $0.label) }, selection: $store.range) }
}
