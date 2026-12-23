// pages.swift - the monitoring pages. They only read; everything that changes the machine is in control.swift.
import AppKit
import SwiftUI
import SystemConfiguration

func fmtMinutes(_ m: Int) -> String { m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(m) min" }
func mhz(_ v: Int) -> String { v > 0 ? "\(v) MHz" : "unavailable" }

/// What holds the CPU back right now, in plain words. Residency, RATL and turbo-ceiling bits are normal operation, so
/// they are left to the register view.
func limitReasons(_ L: PerfLive) -> [String] {
    var r: [String] = []
    let pl1 = L.effectivePl1 > 0 ? " (\(L.effectivePl1) W)" : "", pl2 = L.effectivePl2 > 0 ? " (\(L.effectivePl2) W)" : ""
    if L.thermalNow { r.append("The CPU reached its temperature limit (\(L.tjmax) °C) and is lowering its clock.") }
    if L.prochotNow { r.append("A PROCHOT signal is active: the CPU, its voltage regulator or the embedded controller asked for lower clocks.") }
    if L.perfLimit & 0x400 != 0 { r.append("The sustained power limit PL1\(pl1) is holding the clock down.") }
    if L.perfLimit & 0x800 != 0 { r.append("The burst power limit PL2\(pl2) is holding the clock down.") }
    if L.perfLimit & 0x100 != 0 { r.append("The peak-current or platform limit (EDP, PL4 or PSys) is holding the clock down.") }
    if L.perfLimit & 0x40 != 0 { r.append("The voltage regulator is too hot.") }
    if L.perfLimit & 0x80 != 0 { r.append("The voltage regulator reached its current limit.") }
    return r
}
func limitSentence(_ L: PerfLive) -> String {
    if !L.haveStatus { return "Limit reasons are unavailable: ThinkBookHWPFix is not loaded." }
    let r = limitReasons(L)
    return r.isEmpty ? "Nothing is limiting the CPU right now." : r.joined(separator: " ")
}
func batteryLine(_ b: BatteryInfo) -> String {
    if !b.present { return "No battery found" }
    if b.full { return "Fully charged" }
    if b.charging { return b.minutesLeft.map { "Charging, full in \(fmtMinutes($0))" } ?? "Charging" }
    if b.external { return "Plugged in, not charging" }
    return b.minutesLeft.map { "On battery, \(fmtMinutes($0)) left" } ?? "On battery"
}

// MARK: - overview

/// Every core as a column that fills with its load, grouped the way the chip is built.
struct CoreMap: View {
    let snap: Snapshot
    @Environment(\.wide) private var wide
    var body: some View {
        HStack(alignment: .top, spacing: Tok.s4) {
            ForEach(snap.clusters) { c in
                VStack(alignment: .leading, spacing: Tok.s2) {
                    HStack(spacing: Tok.s1) {
                        ForEach(c.cores) { k in
                            GeometryReader { g in
                                ZStack(alignment: .bottom) {
                                    Rectangle().fill(Tok.muted)
                                    Rectangle().fill(Tok.cluster(c.id)).frame(height: max(0, min(1, k.util / 100)) * g.size.height)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: Tok.s1))
                            }
                            .frame(height: 72)
                            .help("CPU \(k.id): \(Int(k.util))%, \(fmtMHz(k.mhz))")
                        }
                    }
                    Text(kClusterNames[c.id]).font(Tok.small.weight(.medium)).fit()
                    Text(verbatim: String(format: "%.0f%%", c.util) + (wide ? "  " : "\n") + fmtMHz(c.avgMHz)).font(Tok.small.monospacedDigit())
                        .foregroundStyle(Tok.mutedForeground).lineLimit(2).minimumScaleFactor(0.75)
                }
                .layoutPriority(Double(c.cores.count))
                .frame(maxWidth: CGFloat(c.cores.count) * 60 + 40, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(kClusterNames[c.id]) \(Int(c.util)) percent, \(fmtMHz(c.avgMHz))")
            }
        }
    }
}

struct OverviewPage: View {
    @ObservedObject var store: Store
    @ObservedObject var perf: PerfModel
    @State private var chart = Metric.power
    var body: some View {
        let s = store.snap, b = store.bat, L = perf.live
        Card(title: "Processor", trailing: { Text(String(format: "%.0f%%", s.totalUtil)).font(Tok.figure) }) {
            CoreMap(snap: s)
            Text(verbatim: limitSentence(L)).font(Tok.body)
                .foregroundStyle(L.prochotNow || L.thermalNow ? Tok.destructive : Tok.foreground).fixedSize(horizontal: false, vertical: true)
        }
        Split {
            QuickControls(perf: perf)
        } b: {
            Card(title: "Now") {
                VStack(spacing: Tok.s2) {
                    Row("CPU temperature", fmtNow(s.tempPkg, "%.0f °C"), bad: (s.tempPkg ?? 0) >= 95)
                    Row("CPU package power", fmtNow(s.pkgW, "%.1f W"))
                    Row("GPU clock", gpuClock(store))
                    Row("Fan", store.fan?.rpm.map { "\($0) rpm" } ?? "unavailable")
                    Rule()
                    Row("Battery", b.present ? "\(b.percent)%" : "unavailable")
                    Row(b.external ? "Into battery" : "From battery", b.present && b.volts > 0 ? String(format: "%.1f W", b.external ? max(0, b.watts) : max(0, -b.watts)) : "unavailable")
                    Row("Battery temperature", fmtNow(b.tempC, "%.1f °C"))
                    if b.external, let w = s.pkgW, b.present {
                        // not measured: the adapter reports no input power on this machine
                        Row("Charger input, at least", String(format: "%.0f W (battery + CPU package)", max(0, b.watts) + w))
                    }
                }
            }
        }
        Card(title: "History", trailing: { RangePicker(store: store) }) {
            Tabs(label: "Chart", options: [(Metric.power, "Power"), (.cpu, "CPU"), (.temp, "Temperature")], selection: $chart)
            switch chart {
            case .cpu: HistoryChart(store: store, series: [Series(metric: .cpu, name: "CPU load", color: Tok.chart1)], unit: "%", top: 100)
            case .temp: HistoryChart(store: store, series: [Series(metric: .temp, name: "CPU package", color: Tok.chart1)], unit: "°C", top: 105)
            default: HistoryChart(store: store, series: [Series(metric: .power, name: "CPU package", color: Tok.chart1)], unit: "W", digits: 1)
            }
        }
    }
}
func fmtNow(_ v: Double?, _ f: String) -> String { orUnavailable(v, f) }
/// The same sample the chart draws. The driver reports 0 while the GPU is powered down between frames.
func gpuClock(_ s: Store) -> String { s.last(.gpuMHz).map { $0 > 0 ? String(format: "%.0f MHz", $0) : "idle" } ?? "unavailable" }

// MARK: - processor

struct ProcessorPage: View {
    @ObservedObject var store: Store
    @ObservedObject var perf: PerfModel
    var body: some View {
        let s = store.snap, L = perf.live
        Split {
            Card(title: "Cores") {
                VStack(alignment: .leading, spacing: Tok.s4) { ForEach(s.clusters) { CoreRows(c: $0) } }
                Note(s.haveFreq ? "MHz is the effective clock while a core is active. Grey means the core is mostly idle."
                                : "Per-core frequency is unavailable (IOReport pmtelemetry_cpu not found).")
            }
        } b: {
            Card(title: "What limits the CPU") {
                Text(verbatim: limitSentence(L)).font(Tok.body).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: Tok.s2) {
                    Row("Sustained limit PL1", L.haveStatus ? watts(L.effectivePl1) : "unavailable")
                    Row("Burst limit PL2", L.haveStatus ? watts(L.effectivePl2) : "unavailable")
                    Row("Peak limit PL4", L.pl4W > 0 ? "\(L.pl4W) W" : "unavailable")
                    Row("Seen since boot", L.haveStatus ? L.limitText(L.perfLimit, log: true) : "unavailable")
                    if !s.limits.isEmpty { Row("Limit flags from macOS", s.limits) }
                }
            }
            Card(title: "Clusters") {
                Grid(alignment: .trailing, horizontalSpacing: Tok.s3, verticalSpacing: Tok.s2) {
                    GridRow { Text("Cluster").gridColumnAlignment(.leading); Text("Load"); Text("Average"); Text("Highest") }
                        .font(Tok.small).foregroundStyle(Tok.mutedForeground)
                    Rule()
                    ForEach(s.clusters) { c in
                        GridRow { Text(kClusterNames[c.id]); Text(String(format: "%.0f%%", c.util)); Text(fmtMHz(c.avgMHz)); Text(fmtMHz(c.maxMHz)) }
                    }
                }
                .font(Tok.body.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
            }
            Card(title: "Power") {
                VStack(spacing: Tok.s2) {
                    Row("Package", fmtNow(s.pkgW, "%.1f W")); Row("CPU cores", fmtNow(s.coresW, "%.1f W")); Row("Graphics", fmtNow(s.gtW, "%.1f W"))
                }
            }
        }
        Card(title: "Load", trailing: { RangePicker(store: store) }) {
            HistoryChart(store: store, series: [Series(metric: .cpu, name: "CPU load", color: Tok.chart1)], unit: "%", top: 100)
        }
        Split {
            Card(title: "Average clock") {
                HistoryChart(store: store, series: [Series(metric: .pMHz, name: "P-cores", color: Tok.cluster(0), scale: 0.001),
                                                    Series(metric: .eMHz, name: "E-cores", color: Tok.cluster(1), scale: 0.001)], unit: "GHz", digits: 2)
            }
        } b: {
            Card(title: "Package power") {
                HistoryChart(store: store, series: [Series(metric: .power, name: "Package", color: Tok.chart1)], unit: "W", digits: 1)
            }
        }
    }
}
func watts(_ w: Int) -> String { w >= 1024 ? "unlimited" : w > 0 ? "\(w) W" : "off" }

// MARK: - graphics

struct GraphicsPage: View {
    @ObservedObject var store: Store
    @ObservedObject var perf: PerfModel
    var body: some View {
        let g = perf.live.gt
        Split {
            Card(title: "Arc 140T") {
                VStack(spacing: Tok.s2) {
                    Row("Load", fmtNow(store.gpu.load, "%.0f%%"))
                    Row("Clock now", gpuClock(store))
                    Row("Clock requested", g.ok ? "\(g.req) MHz" : "unavailable")
                    Row("Temperature", fmtNow(store.gpu.tempC, "%.0f °C"))
                    Row("Power", fmtNow(store.snap.gtW, "%.1f W"))
                    Row("Memory in use", fmtBytes(store.gpu.memUsed))
                }
            }
        } b: {
            Card(title: "Clock range") {
                VStack(spacing: Tok.s2) {
                    Row("Minimum set", mhz(g.min)); Row("Maximum set", mhz(g.max))
                    Row("Hardware range", g.ok ? "\(g.rpn) to \(g.rp0) MHz" : "unavailable")
                }
                Note("The minimum is part of the AC and battery profiles on the Performance page.")
            }
            ClampCard(perf: perf)
        }
        Card(title: "Clock", trailing: { RangePicker(store: store) }) {
            HistoryChart(store: store, series: [Series(metric: .gpuMHz, name: "GPU clock", color: Tok.chart1)], unit: "MHz", top: g.ok && g.rp0 > 0 ? Double(g.rp0) : nil)
        }
        Card(title: "Load") {
            HistoryChart(store: store, series: [Series(metric: .gpuLoad, name: "GPU load", color: Tok.chart1)], unit: "%", top: 100)
        }
    }
}

// MARK: - cooling

struct CoolingPage: View {
    @ObservedObject var store: Store
    @ObservedObject var perf: PerfModel
    @State private var raw = false
    var body: some View {
        let L = perf.live, s = store.snap, f = store.fan
        Split {
            Card(title: "Temperatures") {
                VStack(spacing: Tok.s2) {
                    Row("CPU package", fmtNow(s.tempPkg, "%.0f °C"), bad: (s.tempPkg ?? 0) >= 95)
                    Row("Hottest core", fmtNow(s.tempCoreMax, "%.0f °C"), bad: (s.tempCoreMax ?? 0) >= 95)
                    Row("CPU sensor (DTS)", L.pkgTempC.map { "\($0) °C" } ?? "unavailable")
                    Row("CPU limit (TjMax)", L.haveStatus ? "\(L.tjmax) °C" : "unavailable")
                    Row("Graphics", fmtNow(store.gpu.tempC, "%.0f °C"))
                    Row("Battery", fmtNow(store.bat.tempC, "%.1f °C"))
                }
            }
        } b: {
            Card(title: "Fan") {
                VStack(spacing: Tok.s2) {
                    Row("Speed", f?.rpm.map { "\($0) rpm" } ?? "unavailable")
                    Row("Controller target", f?.targetRpm.map { "\($0) rpm" } ?? "unavailable")
                    Row("Estimated maximum", f?.maxRpm.map { "\($0) rpm" } ?? "unavailable")
                    Row("Driver", f.map { $0.driver + ($0.mode.isEmpty ? "" : ", \($0.mode) mode") } ?? "unavailable")
                    Row("Fault", f.map { $0.fault.isEmpty ? "unavailable" : $0.fault } ?? "unavailable", bad: !(f?.fault ?? "none").hasPrefix("none") && f?.fault != "")
                }
                Note("The laptop's embedded controller sets the fan speed. There is no fan switch here because it does not work on this machine: the controller ignores speed writes, and in testing its second fan table did not spin the fan faster than the normal one.")
                if !store.fanRaw.isEmpty {
                    Button(raw ? "Hide driver report" : "Show driver report") { raw.toggle() }.buttonStyle(AppButton(compact: true))
                    if raw { Text(verbatim: store.fanRaw).font(Tok.mono).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                }
            }
        }
        Card(title: "Temperature", trailing: { RangePicker(store: store) }) {
            HistoryChart(store: store, series: [Series(metric: .temp, name: "CPU package", color: Tok.chart1), Series(metric: .gpuTemp, name: "Graphics", color: Tok.chart2)], unit: "°C", top: 105)
        }
        Card(title: "Fan speed") {
            HistoryChart(store: store, series: [Series(metric: .fan, name: "Fan", color: Tok.chart1)], unit: "rpm")
        }
    }
}

// MARK: - battery

struct BatteryPage: View {
    @ObservedObject var store: Store
    @ObservedObject var perf: PerfModel
    var body: some View {
        let b = store.bat
        Split {
            Card(title: batteryLine(b), trailing: { Text(verbatim: b.present ? "\(b.percent)%" : "").font(Tok.figure) }) {
                if b.present { Meter(value: Double(b.percent), color: b.percent <= 10 && !b.external ? Tok.destructive : Tok.primary) }
                VStack(spacing: Tok.s2) {
                    Row(b.watts >= 0 ? "Charging at" : "Draining at", b.volts > 0 ? String(format: "%.1f W", abs(b.watts)) : "unavailable")
                    Row("Voltage", b.volts > 0 ? String(format: "%.2f V", b.volts) : "unavailable")
                    Row("Current", b.volts > 0 ? String(format: "%.2f A", b.amps) : "unavailable")
                    Row("Charger rating", b.adapterW.map { "\($0) W" } ?? (b.external ? "unavailable" : "not plugged in"))
                }
            }
        } b: {
            Card(title: "Battery health") {
                VStack(spacing: Tok.s2) {
                    Row("Full charge against design", b.healthPct.map { "\($0)%" } ?? "unavailable")
                    Row("Charge cycles", b.cycles.map(String.init) ?? "unavailable")
                    Row("Temperature", fmtNow(b.tempC, "%.1f °C"))
                }
                Note("AlDente Pro sets the charge limit on this laptop. HP does not add a second one, because two limiters would fight.")
            }
            LowPowerCard(perf: perf)
        }
        Card(title: "Charge", trailing: { RangePicker(store: store) }) {
            HistoryChart(store: store, series: [Series(metric: .charge, name: "Charge", color: Tok.chart1)], unit: "%", top: 100)
        }
    }
}

// MARK: - memory and disk

struct MemoryPage: View {
    @ObservedObject var store: Store
    var body: some View {
        let m = store.mem
        Split {
            Card(title: "Memory", trailing: { Text(verbatim: m.map { "\(fmtBytes($0.total)) installed" } ?? "").font(Tok.small).foregroundStyle(Tok.mutedForeground) }) {
                VStack(spacing: Tok.s2) {
                    Row("Pressure", m.map { [1: "normal", 2: "warning", 4: "critical"][$0.pressure] ?? "unavailable" } ?? "unavailable", bad: (m?.pressure ?? 0) >= 2)
                    Row("Used by apps", fmtBytes(m?.app)); Row("Wired", fmtBytes(m?.wired)); Row("Compressed", fmtBytes(m?.compressed))
                    Row("Cached files", fmtBytes(m?.cached)); Row("Free", fmtBytes(m?.freeb))
                    Row("Swap used", fmtBytes(m?.swapUsed))
                }
            }
        } b: {
            Card(title: "Startup disk") {
                if let d = store.disk { Meter(value: Double(d.total - d.free) / Double(max(1, d.total)) * 100) }
                VStack(spacing: Tok.s2) {
                    Row("Free", fmtBytes(store.disk?.free)); Row("Size", fmtBytes(store.disk?.total))
                    Row("Reading, all disks", fmtRate(store.last(.diskR))); Row("Writing, all disks", fmtRate(store.last(.diskW)))
                }
            }
        }
        Card(title: "Memory used", trailing: { RangePicker(store: store) }) {
            HistoryChart(store: store, series: [Series(metric: .mem, name: "Memory", color: Tok.chart1)], unit: "%", top: 100)
        }
        Card(title: "Disk traffic") {
            HistoryChart(store: store, series: [Series(metric: .diskR, name: "Read", color: Tok.chart1, scale: 1e-6), Series(metric: .diskW, name: "Write", color: Tok.chart2, scale: 1e-6)], unit: "MB/s", digits: 1)
        }
    }
}

// MARK: - network

/// "en1" -> "Wi-Fi", from System Configuration (names never change while running, so once is enough)
let kNetNames: [String: String] = {
    var d: [String: String] = [:]
    for i in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
        if let b = SCNetworkInterfaceGetBSDName(i) as String?, let n = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? { d[b] = n }
    }
    return d
}()

struct NetworkPage: View {
    @ObservedObject var store: Store
    var body: some View {
        let up = store.nets.filter { $0.up && ($0.rx > 0 || $0.tx > 0) }
        let list = up.filter { !$0.id.hasPrefix("utun") || $0.rx + $0.tx >= 1_000_000 }, quiet = up.count - list.count
        Card(title: "Traffic", trailing: { RangePicker(store: store) }) {
            HistoryChart(store: store, series: [Series(metric: .netRx, name: "Received", color: Tok.chart1, scale: 1e-6), Series(metric: .netTx, name: "Sent", color: Tok.chart2, scale: 1e-6)], unit: "MB/s", digits: 2, height: 180)
        }
        Card(title: "Interfaces", note: "Totals since the interface came up. Tunnel traffic (VPN and macOS services) is also counted on the interface that carries it." + (quiet > 0 ? " \(quiet) tunnel\(quiet == 1 ? "" : "s") with less than 1 MB not listed." : "")) {
            if list.isEmpty { Text("No active interface.").font(Tok.body).foregroundStyle(Tok.mutedForeground) } else {
                Grid(alignment: .trailing, horizontalSpacing: Tok.s4, verticalSpacing: Tok.s2) {
                    GridRow { Text("Interface").gridColumnAlignment(.leading); Text("Received"); Text("Sent") }.font(Tok.small).foregroundStyle(Tok.mutedForeground)
                    Rule()
                    ForEach(list) { n in
                        GridRow {
                            Text((kNetNames[n.id] ?? (n.id.hasPrefix("utun") ? "Tunnel" : "Interface")) + " (\(n.id))").frame(maxWidth: .infinity, alignment: .leading)
                            Text(fmtBytes(n.rx)); Text(fmtBytes(n.tx))
                        }
                    }
                }
                .font(Tok.body.monospacedDigit()).lineLimit(1)
            }
        }
    }
}

// MARK: - processes

struct ProcessesPage: View {
    @ObservedObject var store: Store
    @State private var byMem = false
    var body: some View {
        let ready = store.procs.contains { $0.cpu != nil }
        let rows = store.procs.sorted { byMem || !ready ? $0.rss > $1.rss : ($0.cpu ?? -1) > ($1.cpu ?? -1) }.prefix(20)
        Card(title: "Top processes", note: "100% is one core fully used. Updated every 3 seconds while this page is open.", trailing: {
            Tabs(label: "Sort by", options: [(false, "CPU"), (true, "Memory")], selection: $byMem)
        }) {
            if rows.isEmpty { Text("Reading the process list.").font(Tok.body).foregroundStyle(Tok.mutedForeground) } else {
                Grid(alignment: .trailing, horizontalSpacing: Tok.s4, verticalSpacing: Tok.s2) {
                    GridRow { Text("Process").gridColumnAlignment(.leading); Text("PID"); Text("CPU"); Text("Memory") }.font(Tok.small).foregroundStyle(Tok.mutedForeground)
                    Rule()
                    ForEach(rows) { p in
                        GridRow {
                            Text(verbatim: p.name).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: "\(p.id)").foregroundStyle(Tok.mutedForeground)
                            Text(p.cpu.map { String(format: "%.1f%%", $0) } ?? "measuring")
                            Text(fmtBytes(p.rss))
                        }
                    }
                }
                .font(Tok.body.monospacedDigit()).lineLimit(1)
            }
        }
    }
}

// MARK: - system

struct SystemPage: View {
    @ObservedObject var store: Store
    @ObservedObject var perf: PerfModel
    private static let df: DateFormatter = { let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f }()
    @Environment(\.wide) private var wide
    private func info(_ k: String) -> String { Bundle.main.infoDictionary?[k] as? String ?? "unavailable" }
    private func when(_ d: Date?) -> String { d.map { Self.df.string(from: $0) } ?? "unavailable" }
    private func table(_ d: [DriverRow]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: Tok.s4, verticalSpacing: 6) {
            ForEach(d) { r in
                GridRow {
                    Text(verbatim: r.name).frame(maxWidth: .infinity, alignment: .leading).help(r.id)
                    Text(verbatim: r.version.isEmpty ? "unavailable" : r.version).foregroundStyle(Tok.mutedForeground).textSelection(.enabled).gridColumnAlignment(.trailing)
                }
            }
        }
    }
    var body: some View {
        let z = store.sleep
        Split {
            Card(title: "Sleep and wake") {
                VStack(spacing: Tok.s2) {
                    Row("Running since", when(z?.boot))
                    Row("Up for", z?.boot.map { fmtDur(Date().timeIntervalSince($0)) } ?? "unavailable")
                    Row("Last sleep", z?.slept == nil && z != nil ? "not since boot" : when(z?.slept))
                    Row("Last wake", z?.woke == nil && z != nil ? "not since boot" : when(z?.woke))
                    Row("Sleeps and wakes since boot", z?.sleeps.flatMap { a in z?.wakes.map { "\(a) and \($0)" } } ?? "unavailable", bad: z?.sleeps != nil && z?.sleeps != z?.wakes)
                    Row("Cancelled sleep attempts", z?.cancelled.map(String.init) ?? "unavailable")
                }
                if let b = z?.blockers {
                    Note(b.isEmpty ? "No app is keeping the Mac awake." : "Keeping the Mac awake now: \(b.joined(separator: ", ")).")
                }
            }
        } b: {
            Card(title: "This app") {
                VStack(spacing: Tok.s2) {
                    Row("Version", "\(info("CFBundleShortVersionString")) (\(info("CFBundleVersion")))")
                    Row("Privileged helper", perf.helperOK ? "\(perf.helperVersion), connected" : "not connected", bad: !perf.helperOK)
                    Row("Core map from", store.snap.typeSource.isEmpty ? "unavailable" : store.snap.typeSource)
                }
            }
        }
        Card(title: "Loaded drivers", note: "Third-party kernel extensions and the version that is running.") {
            if let d = store.drivers, !d.isEmpty {
                let half = wide ? (d.count + 1) / 2 : d.count
                HStack(alignment: .top, spacing: Tok.s6 * 2) {
                    table(Array(d.prefix(half)))
                    if half < d.count { table(Array(d.dropFirst(half))) }
                }
                .font(Tok.body.monospacedDigit()).lineLimit(1)
            } else {
                Text(store.drivers == nil ? "Reading the driver list." : "The driver list is unavailable.").font(Tok.body).foregroundStyle(Tok.mutedForeground)
            }
        }
    }
}
