// HP app 2.1: main window (opened from Applications / Dock / Launchpad). Layout follows the card style of
// phone power-device apps: light gradient header, device hero with the battery level, white rounded cards,
// big numbers with small units, port-style tiles and a real-time chart. Data comes from the same read-only
// sources as the menu-bar popover (Sampler snapshot, gPerf live state) plus AppleSmartBattery in the IORegistry.
import SwiftUI
import AppKit
import Charts
import IOKit

var gOpenDashboard: () -> Void = {}
let kAccent = Color(red: 0.10, green: 0.76, blue: 0.85)
let kGood = Color(red: 0.20, green: 0.80, blue: 0.42)

// MARK: - battery

struct BatteryInfo {
    var present = false
    var percent: Int = 0
    var charging = false
    var external = false
    var full = false
    var volts: Double = 0
    var amps: Double = 0          // + into the battery, - out of it
    var tempC: Double? = nil
    var cycles: Int = 0
    var healthPct: Int = 0        // max / design capacity
    var minutesLeft: Int? = nil   // to empty or to full
    var adapterW: Int? = nil
    var watts: Double { volts * amps }
}

func readBattery() -> BatteryInfo {
    var b = BatteryInfo()
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard svc != 0 else { return b }
    defer { IOObjectRelease(svc) }
    var props: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let d = props?.takeRetainedValue() as? [String: Any] else { return b }
    func i(_ k: String) -> Int? { (d[k] as? NSNumber)?.intValue }
    func bool(_ k: String) -> Bool { (d[k] as? NSNumber)?.boolValue ?? false }
    b.present = true
    let cur = i("AppleRawCurrentCapacity") ?? i("CurrentCapacity") ?? 0
    let mx = i("AppleRawMaxCapacity") ?? i("MaxCapacity") ?? 0
    if mx > 100 { b.percent = max(0, min(100, Int((Double(cur) / Double(mx) * 100).rounded()))) }
    else { b.percent = cur }      // some batteries report percent directly
    if let design = i("DesignCapacity"), design > 0, mx > 100 { b.healthPct = min(100, mx * 100 / design) }
    b.charging = bool("IsCharging")
    b.external = bool("ExternalConnected")
    b.full = bool("FullyCharged")
    b.volts = Double(i("Voltage") ?? 0) / 1000
    var a = i("InstantAmperage") ?? i("Amperage") ?? 0
    if a > 0x7FFF_FFFF { a -= 1 << 64 }   // unsigned 64-bit form of a negative current
    b.amps = Double(Int64(truncatingIfNeeded: a)) / 1000
    if let t = i("Temperature"), t > 0 { b.tempC = Double(t) / 100 }   // centi-degrees C on this battery
    b.cycles = i("CycleCount") ?? 0
    let tl = b.charging ? i("AvgTimeToFull") : i("AvgTimeToEmpty")
    if let tl, tl > 0, tl < 24 * 60 { b.minutesLeft = tl }   // the gauge reports days-long values at trickle current

    if let ad = d["AdapterDetails"] as? [String: Any], let w = (ad["Watts"] as? NSNumber)?.intValue, w > 0 { b.adapterW = w }
    return b
}

// MARK: - model

enum ChartKind: String, CaseIterable { case power = "Power", cpu = "CPU", temp = "Temperature" }

struct HistPoint: Identifiable { let id: Int; let t: Date; let v: Double }

final class DashModel: ObservableObject {
    @Published var snap = Snapshot()
    @Published var bat = BatteryInfo()
    @Published var chart: ChartKind = .power
    @Published var power: [HistPoint] = []
    @Published var cpu: [HistPoint] = []
    @Published var temp: [HistPoint] = []
    private var n = 0
    static let keep = 180   // 3 minutes at 1 s

    func push(_ s: Snapshot) {
        snap = s
        bat = readBattery()
        n += 1
        let now = Date()
        func add(_ a: inout [HistPoint], _ v: Double?) {
            guard let v else { return }
            a.append(HistPoint(id: n, t: now, v: v))
            if a.count > Self.keep { a.removeFirst(a.count - Self.keep) }
        }
        add(&power, s.pkgW)
        add(&cpu, s.totalUtil)
        add(&temp, s.tempPkg)
    }

    var series: [HistPoint] { chart == .power ? power : chart == .cpu ? cpu : temp }
    var unit: String { chart == .power ? "W" : chart == .cpu ? "%" : "°C" }
}

// MARK: - building blocks
// 2.1 layout: one idea per card, labels of one or two words, numbers carry the screen.
// Switches are Control Center style tiles: the whole tile is the switch, the fill says on or off.

struct Card<Content: View>: View {
    var padding: CGFloat = 14
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
    }
}

struct BigValue: View {
    let value: String
    let unit: String
    var size: CGFloat = 22
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(value).font(.system(size: size, weight: .bold, design: .rounded)).monospacedDigit()
            Text(unit).font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(.secondary)
        }
    }
}

/// A switch drawn as a tile. Tap anywhere on it to flip; filled accent = on.
struct ToggleTile: View {
    let icon: String
    let title: String
    let isOn: Bool
    var tint: Color = kAccent
    var enabled = true
    let flip: () -> Void
    var body: some View {
        Button(action: flip) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isOn ? .white : .secondary)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(isOn ? tint : Color.secondary.opacity(0.15)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(isOn ? "On" : "Off").font(.system(size: 11)).foregroundStyle(isOn ? tint : .secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isOn ? tint.opacity(0.14) : Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isOn ? tint.opacity(0.5) : Color.secondary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct Stat: View {
    let title: String
    let value: String
    let unit: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            BigValue(value: value, unit: unit, size: 18)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RowLink: View {
    let icon: String
    let title: String
    let detail: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).foregroundStyle(kAccent).frame(width: 20)
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(.vertical, 11).padding(.horizontal, 14)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

func fmt1(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "--" }
func fmt0(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "--" }
func fmtMinutes(_ m: Int?) -> String {
    guard let m else { return "--" }
    return m >= 60 ? String(format: "%dh %02dm", m / 60, m % 60) : "\(m) min"
}

// MARK: - hero

struct HeroView: View {
    let bat: BatteryInfo
    let line: String
    var glow: Color { bat.charging || bat.full ? kGood : bat.percent <= 20 ? .orange : kAccent }
    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Ellipse().fill(glow.opacity(0.35)).frame(width: 200, height: 22).blur(radius: 14).offset(y: 70)
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 150, weight: .ultraLight))
                    .foregroundStyle(LinearGradient(colors: [Color(white: 0.55), Color(white: 0.30)], startPoint: .top, endPoint: .bottom))
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    if bat.charging { Image(systemName: "bolt.fill").font(.system(size: 16, weight: .bold)) }
                    Text(bat.present ? "\(bat.percent)" : "AC").font(.system(size: 36, weight: .bold, design: .rounded)).monospacedDigit()
                    if bat.present { Text("%").font(.system(size: 16, weight: .bold)) }
                }
                .foregroundStyle(.white)
                .frame(width: 118, height: 72)
                .background(RoundedRectangle(cornerRadius: 9).fill(LinearGradient(colors: [glow, glow.opacity(0.7)], startPoint: .top, endPoint: .bottom)))
                .offset(y: -11)
            }
            .frame(height: 165)
            Text(line).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

// MARK: - main view

struct DashboardView: View {
    @ObservedObject var m: DashModel
    @ObservedObject var perf: PerfModel
    let openPerf: () -> Void
    let openCamera: () -> Void

    var heroLine: String {
        let b = m.bat
        if !b.present { return "On AC power" }
        if b.full { return "Fully charged" }
        if b.charging { return b.minutesLeft.map { "Full in \(fmtMinutes($0))" } ?? "Charging" }
        if b.external { return "Plugged in, not charging" }
        return b.minutesLeft.map { "\(fmtMinutes($0)) left" } ?? "On battery"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                header
                HeroView(bat: m.bat, line: heroLine)
                controls
                powerCard
                chipCard
                chartCard
                Card(padding: 0) {
                    VStack(spacing: 0) {
                        RowLink(icon: "gauge.with.dots.needle.67percent", title: "Performance",
                                detail: perf.live.onAC ? "AC profile" : "Battery profile", action: openPerf)
                        Divider().padding(.leading, 44)
                        RowLink(icon: "web.camera", title: "Camera", detail: "HP 5MP", action: openCamera)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 18)
        }
        .background(
            LinearGradient(colors: [Color(red: 0.80, green: 0.97, blue: 0.95).opacity(0.9), Color(nsColor: .windowBackgroundColor)],
                           startPoint: .top, endPoint: .center).ignoresSafeArea()
        )
    }

    var header: some View {
        HStack {
            Text("HP ProBook 4 G1i").font(.system(size: 17, weight: .bold))
            Image(systemName: perf.helperOK ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(perf.helperOK ? kAccent : .orange).help(perf.helperOK ? "helper \(perf.helperVersion)" : "helper not connected")
            Spacer()
            Button(action: openPerf) { Image(systemName: "gearshape") }.buttonStyle(.plain).font(.system(size: 15))
        }.padding(.top, 30)
    }

    // The four switches people flip; everything else lives behind Performance.
    var controls: some View {
        let L = perf.live, ok = perf.helperOK
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ToggleTile(icon: "bolt.horizontal.circle", title: "Auto profile", isOn: perf.control, enabled: ok) {
                perf.setControl(!perf.control)
            }.help("CoreMonitor applies the AC or battery profile on plug, unplug and wake")
            ToggleTile(icon: "cpu", title: "GPU clamp fix", isOn: perf.autoclamp, enabled: ok) {
                perf.setAutoclamp(!perf.autoclamp)
            }.help("Clears the GPU 100 MHz clamp automatically")
            ToggleTile(icon: "leaf", title: "Low Power on AC", isOn: L.lpmAC == 1, tint: kGood, enabled: ok) {
                perf.setLPM(scope: "ac", on: L.lpmAC != 1)
            }
            ToggleTile(icon: "battery.50", title: "Low Power on battery", isOn: L.lpmBatt == 1, tint: kGood, enabled: ok) {
                perf.setLPM(scope: "battery", on: L.lpmBatt != 1)
            }
        }
    }

    var powerCard: some View {
        let b = m.bat
        let into = max(0, b.watts), out = max(0, -b.watts)
        return Card {
            HStack(alignment: .top) {
                Stat(title: "Input", value: b.external ? fmt1(into + (m.snap.pkgW ?? 0)) : "0", unit: "W")
                Stat(title: "Output", value: fmt1(m.snap.pkgW), unit: "W")
                Stat(title: b.external ? "Into battery" : "From battery", value: fmt1(b.external ? into : out), unit: "W")
            }
        }
    }

    var chipCard: some View {
        let cl = m.snap.clusters.filter { $0.id < 3 }
        return Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    ForEach(cl) { c in
                        Stat(title: ["Performance", "Efficiency", "Low power"][c.id], value: String(format: "%.0f", c.util), unit: "%")
                    }
                }
                Divider()
                HStack(alignment: .top) {
                    Stat(title: "Graphics", value: perf.live.gt.ok ? "\(perf.live.gt.act)" : "--", unit: "MHz")
                    Stat(title: "CPU", value: fmt0(m.snap.tempPkg), unit: "°C")
                    Stat(title: "Battery", value: fmt1(m.bat.tempC), unit: "°C")
                }
            }
        }
    }

    var chartCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    BigValue(value: fmt1(m.series.last?.v), unit: m.unit, size: 20)
                    Spacer()
                    Picker("", selection: $m.chart) { ForEach(ChartKind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 230)
                }
                Chart(m.series) { p in
                    AreaMark(x: .value("t", p.t), y: .value(m.unit, p.v))
                        .foregroundStyle(LinearGradient(colors: [kAccent.opacity(0.35), kAccent.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("t", p.t), y: .value(m.unit, p.v))
                        .foregroundStyle(kAccent).lineStyle(StrokeStyle(lineWidth: 1.6)).interpolationMethod(.monotone)
                }
                .chartXAxis { AxisMarks(values: .stride(by: .minute)) { _ in AxisGridLine(); AxisValueLabel(format: .dateTime.hour().minute()) } }
                .chartYScale(domain: .automatic(includesZero: true))
                .frame(height: 140)
                .animation(nil, value: m.series.count)
            }
        }
    }
}


// MARK: - window

final class DashboardWindowController: NSObject, NSWindowDelegate {
    let model = DashModel()
    var window: NSWindow?
    var openPerf: () -> Void = {}
    var openCamera: () -> Void = {}
    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 860),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "HP"
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.minSize = NSSize(width: 440, height: 520)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: DashboardView(m: model, perf: gPerf, openPerf: { [weak self] in self?.openPerf() },
                                                                 openCamera: { [weak self] in self?.openCamera() }))
            w.setFrameAutosaveName("HPDashboard")
            if !w.setFrameUsingName("HPDashboard") { w.center() }
            window = w
        }
        NSApp.setActivationPolicy(.regular)
        gPerf.refresh(full: true)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ n: Notification) {
        // Back to a menu-bar-only app once the main window is closed (the Dock icon goes away).
        DispatchQueue.main.async {
            if !NSApp.windows.contains(where: { $0.isVisible && $0.level == .normal && $0.styleMask.contains(.titled) && $0 !== self.window }) {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}

/// True when this launch came from the login item (no window then); a launch from Finder/Dock/Launchpad opens it.
func launchedAsLoginItem() -> Bool {
    if let ev = NSAppleEventManager.shared().currentAppleEvent,
       ev.eventID == kAEOpenApplication,
       ev.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem { return true }
    // SMAppService login launches do not always carry the property; a launch within 2 minutes of boot counts too.
    return ProcessInfo.processInfo.systemUptime < 120
}
