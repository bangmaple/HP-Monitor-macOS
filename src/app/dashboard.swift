// HP app 2.0: main window (opened from Applications / Dock / Launchpad). Layout follows the card style of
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

struct Chip: View {
    let text: String
    var color: Color = kAccent
    var body: some View {
        Text(text).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(color))
    }
}

struct RowLink: View {
    let icon: String
    let title: String
    let detail: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Card {
                HStack(spacing: 10) {
                    Image(systemName: icon).foregroundStyle(kAccent).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 13, weight: .semibold))
                        Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }
            }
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
    let cpuTemp: Double?
    var glow: Color { bat.charging || bat.full ? kGood : bat.percent <= 20 ? .orange : kAccent }
    var body: some View {
        ZStack {
            Ellipse().fill(glow.opacity(0.35)).frame(width: 220, height: 26).blur(radius: 14).offset(y: 92)
            Image(systemName: "laptopcomputer")
                .font(.system(size: 190, weight: .ultraLight))
                .foregroundStyle(LinearGradient(colors: [Color(white: 0.55), Color(white: 0.30)], startPoint: .top, endPoint: .bottom))
            VStack(spacing: 2) {
                if bat.charging { Image(systemName: "bolt.fill").font(.system(size: 18, weight: .bold)).foregroundStyle(.white) }
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text(bat.present ? "\(bat.percent)" : "AC").font(.system(size: 40, weight: .bold, design: .rounded)).monospacedDigit()
                    if bat.present { Text("%").font(.system(size: 18, weight: .bold)) }
                }.foregroundStyle(.white)
                Text(cpuTemp.map { String(format: "CPU %.0f°C", $0) } ?? "").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
            }
            .frame(width: 150, height: 92)
            .background(RoundedRectangle(cornerRadius: 10).fill(LinearGradient(colors: [glow, glow.opacity(0.7)], startPoint: .top, endPoint: .bottom)))
            .offset(y: -14)
        }
        .frame(height: 210)
    }
}

// MARK: - main view

struct DashboardView: View {
    @ObservedObject var m: DashModel
    @ObservedObject var perf: PerfModel
    let openPerf: () -> Void
    let openCamera: () -> Void

    var stateText: String {
        let b = m.bat
        if !b.present { return "On AC power" }
        if b.full { return "Fully charged" }
        return b.charging ? "Charging" : b.external ? "Plugged in, not charging" : "On battery"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                header
                HeroView(bat: m.bat, cpuTemp: m.snap.tempPkg)
                RowLink(icon: "gauge.with.dots.needle.67percent", title: perf.live.onAC ? "AC profile" : "Battery profile",
                        detail: profileDetail, action: openPerf)
                timeCard
                inOutCards
                coreTiles
                chartCard
                RowLink(icon: "web.camera", title: "Camera", detail: "HP 5MP HD sharpening, noise, resolution", action: openCamera)
                infoCard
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

    var profileDetail: String {
        let L = perf.live
        func w(_ v: Int) -> String { v > 0 && v < 500 ? "\(v) W" : "--" }
        return "PL1 \(w(L.effectivePl1)) · PL2 \(w(L.msrPl2)) · PL4 \(w(L.pl4W)) · Low Power \((L.lpmNow ?? 0) != 0 ? "on" : "off")"
    }

    var timeCard: some View {
        Card {
            HStack {
                Text(m.bat.charging ? "Time to full" : "Remaining time").font(.system(size: 13))
                Spacer()
                Text(m.bat.full ? "--" : fmtMinutes(m.bat.minutesLeft)).font(.system(size: 17, weight: .bold, design: .rounded)).monospacedDigit()
            }
        }
    }

    var inOutCards: some View {
        let b = m.bat
        let into = max(0, b.watts), out = max(0, -b.watts)
        return HStack(alignment: .top, spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Input").font(.system(size: 13, weight: .semibold))
                    BigValue(value: b.external ? fmt1(into + (m.snap.pkgW ?? 0)) : "0", unit: "W")
                    Divider()
                    HStack { Text("Adapter"); if b.external { Image(systemName: "bolt.fill").foregroundStyle(kGood) } }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    BigValue(value: b.adapterW.map(String.init) ?? "--", unit: "W max", size: 15)
                    Text("Into battery").font(.system(size: 11)).foregroundStyle(.secondary)
                    BigValue(value: fmt1(into), unit: "W", size: 15)
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    HStack { Text("Output").font(.system(size: 13, weight: .semibold)); Spacer(); Text(stateText).font(.system(size: 10)).foregroundStyle(kAccent) }
                    BigValue(value: fmt1(m.snap.pkgW), unit: "W")
                    Divider()
                    Text("CPU cores / GPU").font(.system(size: 11)).foregroundStyle(.secondary)
                    BigValue(value: "\(fmt1(m.snap.coresW)) / \(fmt1(m.snap.gtW))", unit: "W", size: 15)
                    Text("From battery").font(.system(size: 11)).foregroundStyle(.secondary)
                    BigValue(value: fmt1(out), unit: "W", size: 15)
                }
            }
        }
    }

    var coreTiles: some View {
        let cl = m.snap.clusters
        return HStack(alignment: .top, spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Processor").font(.system(size: 13, weight: .semibold))
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 12) {
                        ForEach(cl.filter { $0.id < 3 }) { c in
                            VStack(alignment: .leading, spacing: 3) {
                                Chip(text: kClusterShort[min(c.id, 3)], color: clusterColor(c.id))
                                BigValue(value: String(format: "%.0f", c.util), unit: "%", size: 18)
                                Text("\(c.cores.count) cores · \(c.avgMHz.map { String(format: "%.0f MHz", $0) } ?? "--")")
                                    .font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Chip(text: "PKG", color: .gray)
                            BigValue(value: fmt0(m.snap.tempPkg), unit: "°C", size: 18)
                            Text("core max \(fmt0(m.snap.tempCoreMax)) °C").font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Graphics").font(.system(size: 13, weight: .semibold))
                    VStack(alignment: .leading, spacing: 3) {
                        Chip(text: "GT")
                        BigValue(value: perf.live.gt.ok ? "\(perf.live.gt.act)" : "--", unit: "MHz", size: 18)
                        Text("max \(perf.live.gt.max) MHz").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Chip(text: "BAT", color: kGood)
                        BigValue(value: fmt1(m.bat.tempC), unit: "°C", size: 18)
                        Text("\(m.bat.cycles) cycles · health \(m.bat.healthPct)%").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
            }.frame(width: 150)
        }
    }

    var chartCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Real-time Data").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Picker("", selection: $m.chart) { ForEach(ChartKind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 230)
                }
                BigValue(value: fmt1(m.series.last?.v), unit: m.unit, size: 20)
                Chart(m.series) { p in
                    AreaMark(x: .value("t", p.t), y: .value(m.unit, p.v))
                        .foregroundStyle(LinearGradient(colors: [kAccent.opacity(0.35), kAccent.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("t", p.t), y: .value(m.unit, p.v))
                        .foregroundStyle(kAccent).lineStyle(StrokeStyle(lineWidth: 1.6)).interpolationMethod(.monotone)
                }
                .chartXAxis { AxisMarks(values: .stride(by: .minute)) { _ in AxisGridLine(); AxisValueLabel(format: .dateTime.hour().minute()) } }
                .chartYScale(domain: .automatic(includesZero: true))
                .frame(height: 150)
                .animation(nil, value: m.series.count)
            }
        }
    }

    var infoCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Text("Limits").font(.system(size: 13, weight: .semibold))
                Text(m.snap.limits.isEmpty ? "none" : m.snap.limits).font(.system(size: 11)).foregroundStyle(.secondary)
                if let f = perf.live.fanStatus { Text("Fan: \(f)").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2) }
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
