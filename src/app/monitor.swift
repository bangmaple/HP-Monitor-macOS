// CoreMonitor - menu-bar per-core utilization / frequency monitor for the HP ProBook 4 G1i hackintosh
// (Core Ultra 7 255H: 6 P + 8 E + 2 LP-E). Read-only: host_processor_info, IOReport pmtelemetry_cpu,
// VirtualSMC keys through AppleSMC, and (once, at start) debug.hphwp.status for the core-type map.
// 1.1.0: Performance section (perf.swift): live power/thermal state from exact-name sysctls, AC/battery profiles and
// Low Power Mode written through the privileged helper (XPC, local.hp.coremonitor.helper). Never debug.arlhwp.*.
import AppKit
import SwiftUI
import ServiceManagement

// MARK: - data

let kClusterNames = ["P-cores", "E-cores", "LP E-cores", "Other"]
let kClusterArch  = ["Lion Cove", "Skymont, compute tile", "Crestmont, SoC tile", ""]
let kClusterShort = ["P", "E", "LP", "?"]
let kPopoverWidth: CGFloat = 380     // popover content width incl. padding
let kPad: CGFloat = 16               // left/right padding

struct CoreInfo: Identifiable {
    let id: Int
    let type: Int
    let util: Double      // % (scheduler ticks)
    let c0: Double        // % C0 residency (hardware)
    let mhz: Double?      // effective MHz while active
}

struct ClusterInfo: Identifiable {
    let id: Int           // type
    let cores: [CoreInfo]
    let util: Double
    let avgMHz: Double?   // activity-weighted over the cores at or above 2 % C0, or over all cores when none is
    let maxMHz: Double?   // highest of the same cores
}

struct Snapshot {
    var cores: [CoreInfo] = []
    var clusters: [ClusterInfo] = []
    var totalUtil: Double = 0
    var haveFreq = false
    var pkgW: Double? = nil, coresW: Double? = nil, gtW: Double? = nil
    var tempPkg: Double? = nil, tempCoreMax: Double? = nil
    var limits = ""
    var typeSource = ""
    var date = Date()
}

private func tupleArray<T>(_ t: inout T, count: Int) -> [Double] {
    withUnsafeBytes(of: &t) { raw in Array(raw.bindMemory(to: Double.self).prefix(count)) }
}

final class Sampler {
    private(set) var types: [Int] = []
    private(set) var typeSource = ""
    private let smcOK: Bool

    init() {
        let n = Int(cm_init())
        var t = [Int32](repeating: Int32(CM_UNKNOWN), count: Int(CM_MAXCPU))
        var src = [CChar](repeating: 0, count: 160)
        let m = Int(cm_core_types(&t, Int32(CM_MAXCPU), &src, Int32(src.count)))
        types = t.prefix(max(n, m)).map { Int($0) }
        typeSource = String(cString: src)
        smcOK = cm_smc_open() == 0
        var s = cm_sample()
        _ = cm_sample_now(&s)   // prime
    }

    private func smc(_ k: String) -> Double? {
        guard smcOK else { return nil }
        let v = cm_smc_read(k)
        return v > -999 ? v : nil
    }

    /// light: menu bar only - skips the 16 per-core temperature keys
    func sample(light: Bool = false) -> Snapshot {
        var s = cm_sample()
        _ = cm_sample_now(&s)
        let n = Int(s.ncpu)
        let util = tupleArray(&s.util, count: n)
        let mhz = tupleArray(&s.mhz, count: n)
        let c0 = tupleArray(&s.c0, count: n)
        let haveFreq = s.haveFreq != 0
        var snap = Snapshot()
        snap.haveFreq = haveFreq
        snap.typeSource = typeSource
        for i in 0..<n {
            let ty = i < types.count ? types[i] : Int(CM_UNKNOWN)
            snap.cores.append(CoreInfo(id: i, type: ty, util: util[i], c0: c0[i],
                                       mhz: haveFreq && mhz[i] > 0 ? mhz[i] : nil))
        }
        snap.totalUtil = n > 0 ? util.reduce(0, +) / Double(n) : 0
        for ty in 0..<4 {
            let cs = snap.cores.filter { $0.type == ty }
            if cs.isEmpty { continue }
            let u = cs.map(\.util).reduce(0, +) / Double(cs.count)
            var avg: Double? = nil, mx: Double? = nil
            if haveFreq {
                let known = cs.filter { $0.mhz != nil }, busy = known.filter { $0.c0 >= 2 }, use = busy.isEmpty ? known : busy
                let w = use.reduce(0.0) { $0 + $1.c0 }
                if w > 0.05 { avg = use.reduce(0.0) { $0 + $1.mhz! * $1.c0 } / w; mx = use.compactMap(\.mhz).max() }
            }
            snap.clusters.append(ClusterInfo(id: ty, cores: cs, util: u, avgMHz: avg, maxMHz: mx))
        }
        if s.havePower != 0 {
            snap.pkgW = s.pkgW; snap.coresW = s.coresW; snap.gtW = s.gtW
        } else {
            snap.pkgW = smc("PCPT"); snap.coresW = smc("PCPC"); snap.gtW = smc("PCPG")
        }
        snap.tempPkg = smc("TC0P")
        var hot: Double? = nil
        if !light { for i in 1...16 {
            if let v = smc(String(format: "TC%XC", i)), v > 0, v < 130 { hot = max(hot ?? v, v) }
        } }
        snap.tempCoreMax = hot
        snap.limits = withUnsafeBytes(of: &s.limits) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return snap
    }
}

func fmtMHz(_ v: Double?) -> String { v.map { String(format: "%.0f MHz", $0) } ?? "n/a" }
func fmtW(_ v: Double?) -> String { v.map { String(format: "%.1f W", $0) } ?? "n/a" }
func fmtC(_ v: Double?) -> String { v.map { String(format: "%.0f °C", $0) } ?? "n/a" }

// MARK: - UI

final class Model: ObservableObject {
    @Published var snap = Snapshot()
    @Published var titleMode: Int = UserDefaults.standard.integer(forKey: "titleMode") {
        didSet { UserDefaults.standard.set(titleMode, forKey: "titleMode"); onTitleMode?() }
    }
    @Published var loginEnabled = SMAppService.mainApp.status == .enabled
    @Published var loginMessage = ""
    @Published var listMaxHeight: CGFloat? = nil   // set only when the screen is too short: core list scrolls
    var onTitleMode: (() -> Void)?
    static let titleModes = [(0, "Bars + %"), (1, "Bars"), (2, "%"), (3, "P/E GHz")]

    func refreshLogin() { loginEnabled = SMAppService.mainApp.status == .enabled }
    func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginMessage = ""
        } catch {
            loginMessage = "Login item: \(error.localizedDescription)"
        }
        let st = SMAppService.mainApp.status
        loginEnabled = st == .enabled
        if st == .requiresApproval { loginMessage = "Approve in System Settings > General > Login Items" }
    }
}

extension Text {
    func fit() -> some View { self.lineLimit(1).minimumScaleFactor(0.75) }
}

struct PopoverView: View {
    @ObservedObject var model: Model
    @ObservedObject var perf: PerfModel = gPerf

    var body: some View {
        let s = model.snap, L = perf.live
        VStack(alignment: .leading, spacing: Tok.s3) {
            HStack {
                Text("CPU").font(Tok.cardTitle)
                Spacer()
                Text(String(format: "%.0f%%", s.totalUtil)).font(Tok.cardTitle.monospacedDigit())
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: Tok.s1) {
                ForEach(s.clusters) { c in
                    GridRow {
                        Text(kClusterNames[c.id]).fit()
                        Text(String(format: "%.0f%%", c.util)).fit()
                        Text("avg " + fmtMHz(c.avgMHz)).fit()
                        Text("max " + fmtMHz(c.maxMHz)).foregroundStyle(Tok.mutedForeground).fit()
                    }
                }
                GridRow {
                    Text("Power").fit()
                    Text("pkg " + fmtW(s.pkgW)).fit()
                    Text("cores " + fmtW(s.coresW)).fit()
                    Text("GPU " + fmtW(s.gtW)).foregroundStyle(Tok.mutedForeground).fit()
                }
                GridRow {
                    Text("Temp").fit()
                    Text(fmtC(s.tempPkg)).fit()
                    Text("core max " + fmtC(s.tempCoreMax)).fit()
                    Text("DTS " + (L.pkgTempC.map { "\($0) °C" } ?? "n/a")).foregroundStyle(Tok.mutedForeground).fit()
                }
            }
            .font(Tok.small.monospacedDigit())
            if !s.limits.isEmpty { Note("Limits: " + s.limits).lineLimit(2) }
            Rule()
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: Tok.s1) {
                GridRow {
                    Text("Profile").foregroundStyle(Tok.mutedForeground)
                    Text(verbatim: !perf.helperOK ? "helper not connected" : !perf.control ? "Auto profile off" : "\(perf.activeProfile.presetTitle), \(L.onAC ? "AC" : "battery")").fit()
                    Text("PL1").foregroundStyle(Tok.mutedForeground)
                    Text(verbatim: L.haveStatus ? "\(L.effectivePl1) W" : "n/a").fit()
                }
                GridRow {
                    Text("Throttle").foregroundStyle(Tok.mutedForeground)
                    Text(L.throttleSummary).foregroundStyle(L.prochotNow || L.thermalNow ? Tok.destructive : Tok.foreground).fit()
                    Text("GPU min").foregroundStyle(Tok.mutedForeground)
                    Text(verbatim: L.gt.ok ? "\(L.gt.min) MHz" : "n/a").fit()
                }
                GridRow {
                    Text("EPP").foregroundStyle(Tok.mutedForeground)
                    Text(verbatim: "asked \(L.eppOverride.map { $0 < 0 ? "default" : String($0) } ?? "n/a"), in use \(L.hwp.effective.isEmpty ? "n/a" : L.hwp.effectiveText)").fit()
                    Text("Low Power").foregroundStyle(Tok.mutedForeground)
                    Text(L.lpmNow.map { $0 == 1 ? "on" : "off" } ?? "n/a").fit()
                }
            }
            .font(Tok.small.monospacedDigit())
            HStack(spacing: Tok.s2) {
                Button("Open HP") { gOpenDashboard() }.buttonStyle(AppButton(kind: .primary, compact: true))
                Button("Performance") { gOpenPerf() }.buttonStyle(AppButton(compact: true))
                Button("Camera") { gOpenCamera() }.buttonStyle(AppButton(compact: true))
            }
            Rule()
            if let h = model.listMaxHeight {
                ScrollView(.vertical) { coreList(s) }.frame(height: h)
            } else {
                coreList(s)
            }
            if !s.haveFreq { Note("Per-core frequency is unavailable (IOReport pmtelemetry_cpu not found).") }
            Rule()
            HStack {
                Picker("Menu bar", selection: $model.titleMode) {
                    ForEach(Model.titleModes, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.menu).fixedSize()
                Spacer()
                Toggle("Launch at login", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
                    .toggleStyle(.checkbox)
            }
            .font(Tok.small)
            if !model.loginMessage.isEmpty { Note(model.loginMessage) }
            HStack {
                Note("MHz is the effective clock while a core is active. Grey means the core is mostly idle.")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(AppButton(compact: true))
            }
        }
        .foregroundStyle(Tok.foreground)
        // 1.0.2: content is clamped to the inner width and pinned leading, so nothing can overflow and get centred
        // past the left edge.
        .frame(width: kPopoverWidth - 2 * kPad, alignment: .leading)
        .padding(.horizontal, kPad)
        .padding(.vertical, 12)
        .frame(width: kPopoverWidth, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder func coreList(_ s: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: Tok.s2) { ForEach(s.clusters) { CoreRows(c: $0) } }
    }
}

/// One cluster's cores as bars; used by the popover and the Processor page.
struct CoreRows: View {
    let c: ClusterInfo
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(c.cores.count) \(kClusterNames[c.id])" + (kClusterArch[c.id].isEmpty ? "" : " (\(kClusterArch[c.id]))")).font(Tok.small.weight(.semibold))
            ForEach(c.cores) { k in
                HStack(spacing: Tok.s2) {
                    Text(verbatim: "CPU \(k.id)").lineLimit(1).frame(width: 50, alignment: .leading)
                    Meter(value: k.util, color: Tok.cluster(k.type))
                    Text(String(format: "%.0f%%", k.util)).lineLimit(1).frame(width: 40, alignment: .trailing)
                    Text(fmtMHz(k.mhz)).lineLimit(1).frame(width: 74, alignment: .trailing)
                        .foregroundStyle(k.c0 < 1 ? Tok.mutedForeground : Tok.foreground)
                }
                .font(Tok.axis)
            }
        }
    }
}
