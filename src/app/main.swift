// main.swift - app delegate, menu-bar item, sampling schedule and the command-line modes.
import AppKit
import SwiftUI
import ServiceManagement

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
    let store = Store()
    let camera = CameraModel()
    let alerts = AlertCenter()
    let dash = DashboardWindowController()
    private var interval = 0.0
    private var lastFull = 0.0, lastPerf = 0.0, lastPerfFull = 0.0, lastProcs = 0.0, lastSystem = 0.0, lastDisk = 0.0, lastCam = 0.0
    private var onBattery = false
    private var asleep = false

    func applicationDidFinishLaunching(_ n: Notification) {
        sampler = Sampler()
        applyAppearance()
        NSApp.mainMenu = makeMainMenu(target: self, go: #selector(goPage(_:)))
        gOpenPerf = { [weak self] in self?.open(.performance) }
        gOpenCamera = { [weak self] in self?.open(.camera) }
        gOpenDashboard = { [weak self] in self?.showDashboard() }
        gPerf.refresh(full: true)
        gPerf.onScreen = { [weak self] in self?.interval == 1 }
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
        dash.onVisibility = { [weak self] in self?.reschedule() }
        dash.nav.onChange = { [weak self] _ in self?.lastPerf = 0; self?.pageData() }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.asleep = true; self?.reschedule() }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.asleep = false; self?.reschedule() }
        store.push(last, full: true, publish: true)
        reschedule()
        updateTitle()
        // 2.0: a launch from Applications / Dock / Launchpad opens the main window; the login-item launch stays in the menu bar.
        if !launchedAsLoginItem() { showDashboard() }
    }

    /// 1 s while something is on screen, 2 s for the menu bar alone, nothing while the display sleeps.
    func reschedule() {
        let want = asleep ? 0 : (dash.isVisible || popover.isShown) ? 1.0 : 2.0
        guard want != interval else { return }
        interval = want
        timer?.cancel(); timer = nil
        guard want > 0 else { return }
        if want == 1 { lastPerf = 0; gPerf.refreshIfStale(); pageData() }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + (want == 1 ? 0.25 : want), repeating: want, leeway: .milliseconds(want == 1 ? 150 : 400))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func shell() -> Shell { Shell(nav: dash.nav, store: store, perf: gPerf, camera: camera, model: model, alerts: alerts) }
    func open(_ p: Page) { dash.nav.page = p; showDashboard() }
    @objc func goPage(_ s: NSMenuItem) { open(Page.allCases[s.tag]) }

    func showDashboard() {
        popover.performClose(nil)
        model.refreshLogin()
        dash.show { shell() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard()
        return false
    }

    func tick() {
        let win = dash.isVisible, pop = popover.isShown
        let now = ProcessInfo.processInfo.systemUptime
        // Hidden, only the menu bar needs data, so per-core temperatures are skipped and the slow sensors are read every
        // 10 s (AC) or 30 s (battery) to keep the history charts going.
        let full = win || now - lastFull >= (onBattery ? 30 : 10)
        last = sampler.sample(light: !win && !pop)
        updateTitle()
        if full {
            lastFull = now
            onBattery = !powerSourceIsAC()
        }
        store.push(last, full: full, publish: win)
        if alerts.anyEnabled {
            alerts.check(AlertInput(tempC: last.tempPkg, batteryPct: store.last(.charge).map { Int($0) }, onBattery: onBattery,
                                    pressure: sysInt("kern.memorystatus_vm_pressure_level"), fanRpm: store.last(.fan).map { Int($0) }))
        }
        if pop { model.snap = last }
        if win { pageData() } else if !pop { reschedule() }
        if (win || pop) && now - lastPerf >= 3 {
            let f = now - lastPerfFull >= 15
            lastPerf = now
            if f { lastPerfFull = now }
            gPerf.refresh(full: f)
        }
    }

    /// data only one page shows
    func pageData() {
        guard dash.isVisible else { return }
        let now = ProcessInfo.processInfo.systemUptime
        func due(_ t: inout Double, _ every: Double) -> Bool { if now - t >= every { t = now; return true }; return false }
        switch dash.nav.page {
        case .processes: if due(&lastProcs, 3) { store.readProcs() }
        case .system: if due(&lastSystem, 10) { store.readSystem() }
        case .memory: if due(&lastDisk, 30) { store.readDisk() }
        case .camera: if due(&lastCam, 2) { camera.query() }
        default: break
        }
    }

    @objc func toggle(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let b = item.button {
            if last.cores.isEmpty { last = sampler.sample() }
            model.snap = last
            model.refreshLogin()
            gPerf.refresh(full: true)
            popover.contentSize = fittedSize(for: b)
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            reschedule()                 // back to 2 s on its own once the popover has closed (see tick)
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
    print("EPP requested \(L.hwp.requested.map(String.init) ?? "n/a")  in use \(L.hwp.effectiveText)  in effect \(L.hwp.eppInEffect.map(String.init) ?? "unknown")  turbo switch matters \(L.hwp.turboMatters.map(String.init) ?? "unknown")")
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
// Layout checks. They draw offscreen, read sensors and ask the helper only for "get"; they never change a setting.
//   --render-page <page> <file.png>, --render-all <folder>, --render-dash <file.png> (overview), --render-perf <file.png>
//   options: dark, small (560 x 440 window), expanded, assume-helper (draws the controls enabled when this build may not
//   talk to the installed helper; the values then are defaults, not this machine's)
if let i = args.firstIndex(where: { ["--render-page", "--render-all", "--render-dash", "--render-perf"].contains($0) }), i + 1 < args.count {
    let mode = args[i], rest = Array(args[(i + 1)...])
    MainActor.assumeIsolated {
        if mode == "--render-all" { renderPages(Page.allCases, rest[0], opts: Set(rest)) }
        if mode == "--render-dash" { renderPages([.overview], rest[0], opts: Set(rest)) }
        if mode == "--render-perf" { renderPages([.performance], rest[0], opts: Set(rest)) }
        if rest.count > 1, let p = Page(rawValue: rest[0]) { renderPages([p], rest[1], opts: Set(rest)) }
        print("pages: \(Page.allCases.map(\.rawValue).joined(separator: " "))"); exit(2)
    }
}

@MainActor func snapPNG(_ v: NSView, _ path: String) -> Bool {
    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return false }
    v.cacheDisplay(in: v.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: path))) != nil
}

@MainActor func renderPages(_ pages: [Page], _ out: String, opts: Set<String>) -> Never {
    _ = NSApplication.shared
    let dark = opts.contains("dark"), small = opts.contains("small")
    NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    gPerf.assumeHelper = opts.contains("assume-helper")
    let store = Store(), smp = Sampler(), nav = Nav()
    nav.persist = false
    gPerf.refresh(full: true)
    store.readDisk(); store.readSystem(); store.readProcs()
    for k in 0..<8 {
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        store.push(smp.sample(), full: true, publish: true)
        if k == 4 { store.readProcs() }
    }
    var failed = false
    for p in pages {
        nav.page = p
        let width: CGFloat = small ? 560 : 1080
        let root = Shell(nav: nav, store: store, perf: gPerf, camera: CameraModel(), model: Model(), alerts: AlertCenter(), expanded: opts.contains("expanded")).environment(\.noScroll, !small)
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        // tall enough for the whole page, then cropped to what the page needs
        let size = NSSize(width: width, height: small ? 440 : p == .performance ? (opts.contains("expanded") ? 2300 : 1600) : p == .processor || p == .processes || p == .system ? 1300 : 1000)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentViewController = host
        win.setContentSize(size)
        host.view.frame = NSRect(origin: .zero, size: size)
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let path = pages.count > 1 ? "\(out)/\(p.rawValue)-\(small ? "small-" : "")\(dark ? "dark" : "light").png" : out
        if snapPNG(win.contentView!, path) { print("wrote \(path)") } else { print("render failed: \(p.rawValue)"); failed = true }
    }
    exit(failed ? 1 : 0)
}

// --bench hidden|visible|legacy <seconds>: runs one sampling schedule without a window or the camera engine and prints
// the CPU time it used. "legacy" is the 2.1.0 schedule: a full sensor sample every second.
if let i = args.firstIndex(of: "--bench"), i + 2 < args.count, let secs = Double(args[i + 2]) {
    let mode = args[i + 1], store = Store(), smp = Sampler()
    func cpu() -> Double { var r = rusage(); getrusage(RUSAGE_SELF, &r)
        return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6 }
    _ = smp.sample()
    let c0 = cpu(), t0 = Date(); var n = 0
    while Date().timeIntervalSince(t0) < secs {
        Thread.sleep(forTimeInterval: mode == "hidden" ? 2 : 1); n += 1
        let s = smp.sample(light: mode == "hidden")
        if mode == "hidden" { store.push(s, full: n % 5 == 0, publish: false) }
        if mode == "visible" { store.push(s, full: true, publish: true) }
    }
    let el = Date().timeIntervalSince(t0)
    print(String(format: "%@: %.3f s CPU in %.0f s = %.2f%% of one core (sampling only, no drawing)", mode, cpu() - c0, el, (cpu() - c0) / el * 100))
    exit(0)
}
// --bench-draw <seconds>: the Overview page in an offscreen window, one sample and one full redraw a second.
if let i = args.firstIndex(of: "--bench-draw"), i + 1 < args.count, let secs = Double(args[i + 1]) {
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        let store = Store(), nav = Nav(); nav.persist = false; nav.page = .overview
        gPerf.assumeHelper = true; gPerf.refresh(full: true)
        benchDraw(Shell(nav: nav, store: store, perf: gPerf, camera: CameraModel(), model: Model(), alerts: AlertCenter()), secs) { store.push($0, full: true, publish: true) }
    }
}

@MainActor func benchDraw<V: View>(_ root: V, _ secs: Double, _ push: (Snapshot) -> Void) -> Never {
    let host = NSHostingController(rootView: root), size = NSSize(width: 788, height: 860), smp = Sampler()
    let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    win.contentViewController = host; win.setContentSize(size)
    let v = win.contentView!, rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
    func cpu() -> Double { var r = rusage(); getrusage(RUSAGE_SELF, &r)
        return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6 }
    func tick() { push(smp.sample()); RunLoop.main.run(until: Date().addingTimeInterval(1)); v.cacheDisplay(in: v.bounds, to: rep) }
    for _ in 0..<3 { tick() }
    let c0 = cpu(), t0 = Date()
    while Date().timeIntervalSince(t0) < secs { tick() }
    let el = Date().timeIntervalSince(t0)
    print(String(format: "draw: %.2f s CPU in %.0f s = %.1f%% of one core (offscreen, full redraw each second)", cpu() - c0, el, (cpu() - c0) / el * 100))
    exit(0)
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
