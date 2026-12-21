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
    let avgMHz: Double?   // activity-weighted (sum ACNT / sum MCNT)
    let maxMHz: Double?   // max over cores >= 2 % C0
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

    func sample() -> Snapshot {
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
                let w = cs.reduce(0.0) { $0 + $1.c0 }
                let fw = cs.reduce(0.0) { $0 + ($1.mhz ?? 0) * $1.c0 }
                if w > 0.05 { avg = fw / w }
                let busy = cs.filter { $0.c0 >= 2 }.compactMap(\.mhz)
                mx = busy.max()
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
        for i in 1...16 {
            if let v = smc(String(format: "TC%XC", i)), v > 0, v < 130 { hot = max(hot ?? v, v) }
        }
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

// MARK: - --dump

func dump() {
    let sm = Sampler()
    usleep(1_000_000)
    let s = sm.sample()
    print("CoreMonitor sample (1 s)  core types: \(s.typeSource)")
    print(String(format: "total CPU %.1f%%   TSC %.1f MHz   freq source: %@", s.totalUtil, cm_tsc_mhz(),
                 s.haveFreq ? "IOReport pmtelemetry_cpu ACNT/MCNT" : "none (n/a)"))
    for c in s.clusters {
        print(String(format: "%@ (%@) x%d: util %.1f%%  avg %@  max %@", kClusterNames[c.id], kClusterArch[c.id],
                     c.cores.count, c.util, fmtMHz(c.avgMHz), fmtMHz(c.maxMHz)))
        for k in c.cores {
            print(String(format: "  cpu%-2d %-2@ util %5.1f%%  C0 %5.1f%%  %@", k.id, kClusterShort[k.type],
                         k.util, k.c0, fmtMHz(k.mhz)))
        }
    }
    print("power: package \(fmtW(s.pkgW))  cores \(fmtW(s.coresW))  GPU \(fmtW(s.gtW))")
    print("temp: package \(fmtC(s.tempPkg))  hottest core \(fmtC(s.tempCoreMax))")
    print("limits active: \(s.limits.isEmpty ? "-" : s.limits)")
}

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

func clusterColor(_ t: Int) -> Color {
    switch t {
    case 0: return .orange
    case 1: return .blue
    case 2: return .teal
    default: return .gray
    }
}

struct Bar: View {
    let value: Double; let color: Color
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.10))
                RoundedRectangle(cornerRadius: 2).fill(color)
                    .frame(width: max(0, min(1, value / 100)) * g.size.width)
            }
        }
        .frame(height: 7)
    }
}

extension Text {
    func fit() -> some View { self.lineLimit(1).minimumScaleFactor(0.75) }
}

struct PopoverView: View {
    @ObservedObject var model: Model
    @ObservedObject var perf: PerfModel = gPerf
    var body: some View {
        let s = model.snap
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("CPU").font(.headline)
                Spacer()
                Text(String(format: "%.0f%%", s.totalUtil)).font(.headline.monospacedDigit())
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                ForEach(s.clusters) { c in
                    GridRow {
                        Text(kClusterNames[c.id]).foregroundColor(clusterColor(c.id)).fit()
                        Text(String(format: "%.0f%%", c.util)).monospacedDigit().fit()
                        Text("avg " + fmtMHz(c.avgMHz)).monospacedDigit().fit()
                        Text("max " + fmtMHz(c.maxMHz)).monospacedDigit().foregroundColor(.secondary).fit()
                    }
                }
                GridRow {
                    Text("Power").fit()
                    Text("pkg " + fmtW(s.pkgW)).monospacedDigit().fit()
                    Text("cores " + fmtW(s.coresW)).monospacedDigit().fit()
                    Text("GPU " + fmtW(s.gtW)).monospacedDigit().foregroundColor(.secondary).fit()
                }
                GridRow {
                    Text("Temp").fit()
                    Text(fmtC(s.tempPkg)).monospacedDigit().fit()
                    Text("core max " + fmtC(s.tempCoreMax)).monospacedDigit().fit()
                    Text("")
                }
            }
            .font(.system(size: 11))
            if !s.limits.isEmpty {
                Text("Limits: " + s.limits).font(.system(size: 10)).foregroundColor(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Perf").font(.system(size: 11, weight: .semibold))
                Text(perf.summary).font(.system(size: 10)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Open HP…") { gOpenDashboard() }.controlSize(.small)
                Button("Camera…") { gOpenCamera() }.controlSize(.small)
                Button("Performance…") { gOpenPerf() }.controlSize(.small)
            }
            Text("Throttle: " + perf.live.throttleSummary + (perf.live.pkgTempC.map { " · pkg DTS \($0) °C" } ?? ""))
                .font(.system(size: 10))
                .foregroundColor(perf.live.prochotNow || perf.live.thermalNow ? .red : .secondary)
            Divider()
            if let h = model.listMaxHeight {
                ScrollView(.vertical) { coreList(s) }.frame(height: h)
            } else {
                coreList(s)
            }
            if !s.haveFreq {
                Text("Per-core frequency unavailable (IOReport pmtelemetry_cpu not found).")
                    .font(.system(size: 10)).foregroundColor(.secondary)
            }
            Divider()
            HStack {
                Picker("Menu bar", selection: $model.titleMode) {
                    Text("Bars + %").tag(0)
                    Text("Bars").tag(1)
                    Text("%").tag(2)
                    Text("P/E GHz").tag(3)
                }
                .pickerStyle(.menu).fixedSize()
                Spacer()
                Toggle("Launch at login", isOn: Binding(get: { model.loginEnabled },
                                                       set: { model.setLogin($0) }))
                    .toggleStyle(.checkbox)
            }
            .font(.system(size: 11))
            if !model.loginMessage.isEmpty {
                Text(model.loginMessage).font(.system(size: 10)).foregroundColor(.secondary)
            }
            HStack {
                Text("Freq = effective MHz while active (APERF/MPERF). Grey = core mostly idle.")
                    .font(.system(size: 9)).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        // 1.0.2: content is clamped to the inner width and pinned leading, so nothing can overflow and get centred
        // past the left edge (1.0/1.0.1 let a too-wide row widen the VStack, which SwiftUI centred in 360 pt).
        .frame(width: kPopoverWidth - 2 * kPad, alignment: .leading)
        .padding(.horizontal, kPad)
        .padding(.vertical, 12)
        .frame(width: kPopoverWidth, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder func coreList(_ s: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(s.clusters) { c in
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(kClusterNames[c.id]) (\(kClusterArch[c.id])) · \(c.cores.count)")
                        .font(.system(size: 11, weight: .semibold)).foregroundColor(clusterColor(c.id))
                    ForEach(c.cores) { k in
                        HStack(spacing: 6) {
                            Text("CPU \(k.id)").lineLimit(1).frame(width: 50, alignment: .leading)
                            Bar(value: k.util, color: clusterColor(k.type))
                            Text(String(format: "%3.0f%%", k.util)).lineLimit(1).frame(width: 38, alignment: .trailing)
                            Text(fmtMHz(k.mhz)).lineLimit(1).frame(width: 74, alignment: .trailing)
                                .foregroundColor(k.c0 < 1 ? .secondary : .primary)
                        }
                        .font(.system(size: 11).monospacedDigit())
                    }
                }
            }
        }
    }
}

// MARK: - status item

final class AppDelegate: NSObject, NSApplicationDelegate {
    var item: NSStatusItem!
    let popover = NSPopover()
    let model = Model()
    var sampler: Sampler!
    var timer: DispatchSourceTimer?
    var last = Snapshot()
    var lastImageKey = ""
    var lastTitle = ""
    var host: NSHostingController<PopoverView>!
    var perfWin: PerfWindowController!
    let camWin = CameraWindowController()
    let dash = DashboardWindowController()
    var tickCount = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        sampler = Sampler()
        perfWin = PerfWindowController(model: gPerf)
        gOpenPerf = { [weak self] in
            self?.popover.performClose(nil)
            self?.perfWin.show()
        }
        gOpenCamera = { [weak self] in
            self?.popover.performClose(nil)
            self?.camWin.show()
        }
        gOpenDashboard = { [weak self] in self?.showDashboard() }
        gPerf.refresh(full: true)
        startCameraEngine()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle(_:))
        item.button?.imagePosition = .imageLeft
        item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        popover.behavior = .transient
        popover.animates = false
        // 1.0.1: the SwiftUI view is created once and kept; it only gets new data while shown. The popover size is
        // computed from the view's fitting size BEFORE show (1.0 created the view lazily on open, so the first
        // open used a stale size and cut the content).
        host = NSHostingController(rootView: PopoverView(model: model))
        host.sizingOptions = []          // we set popover.contentSize ourselves
        popover.contentViewController = host
        last = sampler.sample()          // full core list right away (values fill in on the next tick)
        model.snap = last
        model.onTitleMode = { [weak self] in self?.updateTitle() }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1.0, leeway: .milliseconds(150))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        updateTitle()
        dash.openPerf = { gOpenPerf() }
        dash.openCamera = { gOpenCamera() }
        dash.model.push(last)
        // 2.0: a launch from Applications / Dock / Launchpad opens the main window; the login-item launch stays in the menu bar.
        if !launchedAsLoginItem() { showDashboard() }
    }

    func showDashboard() {
        popover.performClose(nil)
        dash.model.push(sampler.sample())
        dash.show()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard()
        return false
    }

    func tick() {
        last = sampler.sample()
        updateTitle()
        tickCount += 1
        if dash.isVisible {
            dash.model.push(last)
            if tickCount % 3 == 0 && !(perfWin.window?.isVisible ?? false) { gPerf.refresh(full: tickCount % 15 == 0) }
        }
        if popover.isShown {
            model.snap = last
            if tickCount % 3 == 0 && !(perfWin.window?.isVisible ?? false) { gPerf.refresh(full: tickCount % 15 == 0) }
        }
    }

    @objc func toggle(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let b = item.button {
            if last.cores.isEmpty { last = sampler.sample() }
            model.snap = last
            model.loginEnabled = SMAppService.mainApp.status == .enabled
            gPerf.refresh(full: true)
            popover.contentSize = fittedSize(for: b)
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // fitting size of the SwiftUI content; if taller than the screen below the menu bar, cap it and let the core list
    // scroll (the header, summary and footer stay visible)
    func fittedSize(for b: NSStatusBarButton) -> NSSize {
        let screen = b.window?.screen ?? NSScreen.main
        return fittedSize(maxH: max(240, (screen?.visibleFrame.height ?? 800) - 30))
    }

    func fittedSize(maxH: CGFloat) -> NSSize {
        model.listMaxHeight = nil
        var fit = contentFit()
        if fit.height > maxH {
            let rows = CGFloat(last.cores.count) * 17 + CGFloat(last.clusters.count) * 22
            model.listMaxHeight = max(80, rows - (fit.height - maxH))
            fit = contentFit()
            fit.height = min(fit.height, maxH)
        }
        return NSSize(width: kPopoverWidth, height: ceil(fit.height))
    }

    // SwiftUI's own measurement for a 360-pt wide popover (NSView.fittingSize is 0 x 0 before the view is in a window)
    func contentFit() -> NSSize {
        let fit = host.sizeThatFits(in: NSSize(width: kPopoverWidth, height: 10_000))
        let sz = NSSize(width: kPopoverWidth, height: ceil(fit.height))
        host.view.frame = NSRect(origin: .zero, size: sz)   // origin (0,0), exact popover content size
        host.view.layoutSubtreeIfNeeded()
        return sz
    }

    // only touch the status button when what it shows actually changed
    func updateTitle() {
        guard let b = item.button else { return }
        let mode = model.titleMode
        let wantBars = mode == 0 || mode == 1
        let key = wantBars ? last.clusters.map { $0.cores.map { String(Int(min(100, max(0, $0.util)) * 14 / 100)) }
                                                    .joined(separator: ",") }.joined(separator: "|") : "-"
        if key != lastImageKey {
            lastImageKey = key
            b.image = wantBars ? barsImage(last) : nil
        }
        var title: String
        switch mode {
        case 0, 2: title = String(format: mode == 0 ? " %.0f%%" : "%.0f%%", last.totalUtil)
        case 3:
            let p = last.clusters.first { $0.id == 0 }?.avgMHz
            let e = last.clusters.first { $0.id == 1 }?.avgMHz
            let f: (Double?) -> String = { $0.map { String(format: "%.1f", $0 / 1000) } ?? "-" }
            title = "P\(f(p)) E\(f(e))"
        default: title = ""
        }
        if !wantBars && title.isEmpty { title = "CPU" }
        if title != lastTitle { lastTitle = title; b.title = title }
    }

    // one 2-pt bar per logical CPU, grouped by cluster; template image so it follows light/dark menu bar
    func barsImage(_ s: Snapshot) -> NSImage {
        let groups = s.clusters.isEmpty ? [[CoreInfo]]() : s.clusters.map(\.cores)
        let bw: CGFloat = 2, gap: CGFloat = 1, ggap: CGFloat = 3, h: CGFloat = 16
        let count = groups.reduce(0) { $0 + $1.count }
        let w = max(4, CGFloat(count) * (bw + gap) + CGFloat(max(0, groups.count - 1)) * ggap)
        let img = NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
            var x: CGFloat = 0
            for (gi, g) in groups.enumerated() {
                if gi > 0 { x += ggap }
                for c in g {
                    NSColor.black.withAlphaComponent(0.22).setFill()
                    NSBezierPath(rect: NSRect(x: x, y: 1, width: bw, height: h - 2)).fill()
                    let bh = max(1, (h - 2) * CGFloat(min(100, max(0, c.util))) / 100)
                    NSColor.black.setFill()
                    NSBezierPath(rect: NSRect(x: x, y: 1, width: bw, height: bh)).fill()
                    x += bw + gap
                }
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - main

let args = CommandLine.arguments
// 1.3.0: the HP 5MP HD virtual camera lives in CoreMonitor (was HP5MPHD.app).
//   --camera-activate / --camera-deactivate / --camera-status: system extension requests (run as the user).
if let flag = args.dropFirst().first, ["--camera-activate", "--camera-deactivate", "--camera-status"].contains(flag) {
    setvbuf(stdout, nil, _IOLBF, 0)
    let a = NSApplication.shared
    a.setActivationPolicy(.accessory)
    let action: ExtensionInstaller.Action = flag == "--camera-activate" ? .activate : flag == "--camera-deactivate" ? .deactivate : .status
    let installer = ExtensionInstaller(action: action) { code in exit(code) }
    DispatchQueue.main.async { installer.start() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 600) { print("timed out waiting"); exit(2) }
    a.run()
}
if args.contains("--dump") {
    dump()
    exit(0)
}
// --perf: print the parsed Performance state (read-only; no helper call)
if args.contains("--perf") {
    let L = readPerfLive()
    let lpm = readLPM()
    print("hwpfix \(L.hwpfixVersion)  source \(L.onAC ? "AC" : "battery")  throttle: \(L.throttleSummary)  pkg \(L.pkgTempC.map(String.init) ?? "?") C (TjMax \(L.tjmax))")
    print("64F now: \(L.limitText(L.perfLimit, log: false))  log: \(L.limitText(L.perfLimit, log: true))")
    print(String(format: "1B1 0x%llx  19C %@  BD PROCHOT %@ (req %@, trips %d, limit %d C)", L.pkgTherm,
                 L.coreTherm.map { String(format: "0x%llx", $0) } ?? "n/a", L.bdProchot.map(String.init) ?? "n/a",
                 L.bdReq.map(String.init) ?? "n/a", L.bdTrips, L.bdLimit))
    print("EPP override \(L.eppOverride.map(String.init) ?? "n/a")  per-core \(L.coreEpps.map { String(format: "0x%02x", $0) })  max_floor \(L.maxFloor.map(String.init) ?? "n/a")")
    print("PL1 MSR \(L.msrPl1En ? "\(L.msrPl1) W" : "off")  MMIO \(L.mmioPl1En ? "\(L.mmioPl1) W" : "off")  eff \(L.effectivePl1) W  tau \(L.mmioTauMs) ms | PL2 MSR \(L.msrPl2En ? "\(L.msrPl2) W" : "off")  MMIO \(L.mmioPl2En ? "\(L.mmioPl2) W" : "off")  eff \(L.effectivePl2) W | msr_pl err \(L.msrPlErr)  locks msr \(L.msrLock) mmio \(L.mmioLock)")
    print("PL3 \(L.haveTS ? (L.pl3En ? "\(L.pl3W) W" : "disabled") : "n/a")  PL4 \(L.pl4W) W lock \(L.pl4Lock)  dc_pl4 \(L.dcPl4Target)  PSys \(L.psysEn ? "\(L.psysPl1) W" : "off")")
    print("GPU act \(L.gt.act) req \(L.gt.req) min \(L.gt.min) max \(L.gt.max) rpn \(L.gt.rpn) clamp \(L.gpuClampSuspect)")
    print("LPM now \(lpm.now.map(String.init) ?? "?") AC \(lpm.ac.map(String.init) ?? "?") battery \(lpm.batt.map(String.init) ?? "?")  xcpm.lpm_enabled \(L.xcpmLpm.map(String.init) ?? "?")  fan \(L.fanStatus == nil ? "absent" : "present")")
    exit(0)
}
// --fit: print the popover size computed the same way as on the first click (sizing check without a click)
if args.contains("--fit") {
    MainActor.assumeIsolated {
        let d = AppDelegate()
        d.sampler = Sampler()
        d.last = d.sampler.sample()
        d.model.snap = d.last
        d.host = NSHostingController(rootView: PopoverView(model: d.model))
        d.host.sizingOptions = []
        let first = d.contentFit()
        let maxH = (NSScreen.main?.visibleFrame.height ?? 800) - 30
        print(String(format: "first fitting size %.0f x %.0f (screen visible height %.0f, cores %d)",
                     first.width, first.height, maxH + 30, d.last.cores.count))
        let full = d.fittedSize(maxH: maxH)
        let small = d.fittedSize(maxH: 400)
        let list = d.model.listMaxHeight ?? -1
        print(String(format: "popover size: this screen %.0f x %.0f; 430-pt screen %.0f x %.0f (core list scrolls, %.0f pt)",
                     full.width, full.height, small.width, small.height, list))
    }
    exit(0)
}
// --render-perf <file.png> [dark]: draw the Performance window once (layout check; read-only, the helper is only asked "get")
// --render-dash <file.png> [dark]: draw the HP main window content once into a PNG (layout check)
if let i = args.firstIndex(of: "--render-dash"), i + 1 < args.count {
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        let dark = args.contains("dark")
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        gPerf.refresh(full: true)
        let smp = Sampler()
        let dm = DashModel()
        for _ in 0..<6 { dm.push(smp.sample()); RunLoop.main.run(until: Date().addingTimeInterval(1.0)) }
        let host = NSHostingController(rootView: DashboardView(m: dm, perf: gPerf, openPerf: {}, openCamera: {}).frame(width: 480, height: 1500))
        let size = NSSize(width: 480, height: 1500)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentViewController = host
        win.setContentSize(size)
        host.view.frame = NSRect(origin: .zero, size: size)
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let v = win.contentView!
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: args[i + 1])); print("wrote \(args[i + 1])") }
        }
        exit(0)
    }
}
if let i = args.firstIndex(of: "--render-perf"), i + 1 < args.count {
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        let dark = args.contains("dark")
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        gPerf.refresh(full: true)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        let host = NSHostingController(rootView: PerfView(model: gPerf))
        let size = NSSize(width: 580, height: 1500)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.backgroundColor = dark ? .black : .white
        win.contentViewController = host
        win.setContentSize(size)
        host.view.frame = NSRect(origin: .zero, size: size)
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let v = win.contentView!
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: args[i + 1])); print("wrote \(args[i + 1])") }
        }
        exit(0)
    }
}
// --render <file.png> [dark]: draw the popover once into a PNG (layout check without clicking the menu bar)
if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
    MainActor.assumeIsolated { renderPNG(args[i + 1], dark: args.contains("dark")) }
}

@MainActor func renderPNG(_ path: String, dark: Bool) -> Never {
    // Renders the real NSHostingController view (AppKit controls included) in an offscreen window at exactly the
    // size the popover gets, then measures the left/right margin of the drawn content.
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let d = AppDelegate()
    d.sampler = Sampler()
    gPerf.refresh(full: true)
    RunLoop.main.run(until: Date().addingTimeInterval(1.0))
    d.last = d.sampler.sample()
    d.model.snap = d.last
    d.host = NSHostingController(rootView: PopoverView(model: d.model))
    d.host.sizingOptions = []
    let size = d.fittedSize(maxH: (NSScreen.main?.visibleFrame.height ?? 800) - 30)
    let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                       backing: .buffered, defer: false)
    win.backgroundColor = dark ? .black : .white
    win.contentViewController = d.host
    win.setContentSize(size)
    d.host.view.frame = NSRect(origin: .zero, size: size)
    d.host.view.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    let v = win.contentView!
    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { print("render failed"); exit(1) }
    v.cacheDisplay(in: v.bounds, to: rep)
    // margins: first/last column that differs from the background
    let bg = rep.colorAt(x: 1, y: 1)
    var minX = rep.pixelsWide, maxX = -1
    for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
        for x in 0..<rep.pixelsWide {
            if let c = rep.colorAt(x: x, y: y), let b = bg,
               abs(c.redComponent * c.alphaComponent - b.redComponent * b.alphaComponent)
                 + abs(c.greenComponent * c.alphaComponent - b.greenComponent * b.alphaComponent)
                 + abs(c.blueComponent * c.alphaComponent - b.blueComponent * b.alphaComponent)
                 + abs(c.alphaComponent - b.alphaComponent) > 0.15 {
                minX = min(minX, x); maxX = max(maxX, x)
            }
        }
    }
    let scale = CGFloat(rep.pixelsWide) / size.width
    print(String(format: "content size %.0f x %.0f pt; drawn content x = %.1f .. %.1f pt -> left margin %.1f pt, right margin %.1f pt",
                 size.width, size.height, CGFloat(minX) / scale, CGFloat(maxX + 1) / scale,
                 CGFloat(minX) / scale, size.width - CGFloat(maxX + 1) / scale))
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
        exit(0)
    }
    print("render failed")
    exit(1)
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
