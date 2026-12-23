// perf.swift - data side of the Performance page (its views are in control.swift): live CPU/GPU power state (read-only sysctls by exact name),
// AC / battery profiles and Low Power Mode, written through the privileged helper (local.hp.coremonitor.helper, XPC).
// Never reads or writes debug.arlhwp.* (kernel panic on this machine); cm_sysctl_* refuse that prefix too.
import AppKit
import SwiftUI
import XPC
import IOKit.ps

// MARK: - sysctl reads (exact names)

func sysInt(_ n: String) -> Int? {
    var v: Int32 = 0
    return cm_sysctl_int(n, &v) == 0 ? Int(v) : nil
}
func sysStr(_ n: String, cap: Int = 16384) -> String? {
    var b = [CChar](repeating: 0, count: cap)
    let r = cm_sysctl_str(n, &b, Int32(cap))
    return r >= 0 ? String(cString: b) : nil
}

/// value after "key" up to the next delimiter, e.g. tok(s, "epp_ovr=") -> "32"
func tok(_ s: String, _ key: String) -> String? {
    guard let r = s.range(of: key) else { return nil }
    let rest = s[r.upperBound...]
    let end = rest.firstIndex { " ,()[]|\n".contains($0) } ?? rest.endIndex
    return String(rest[..<end])
}
func tokInt(_ s: String, _ key: String) -> Int? {
    guard var t = tok(s, key) else { return nil }
    if t.hasSuffix("W") || t.hasSuffix("C") { t.removeLast() }
    if t.hasSuffix("ms") { t.removeLast(2) }
    return Int(t)
}
func tokHex(_ s: String, _ key: String) -> UInt64? {
    guard let t = tok(s, key), t.hasPrefix("0x") else { return nil }
    return UInt64(t.dropFirst(2), radix: 16)
}

// MARK: - profiles

struct PerfProfile: Equatable {
    var preset = "max"
    var epp = 0            // -1 = XCPM/CPUFriend default
    var pl1 = 1024, pl2 = 1024
    var pl3 = -1           // -1 untouched, 0 disabled, 40..200
    var pl4 = -1           // -1 untouched, 40..127 (AC only)
    var turbo = 1          // HWP max = highest on all cores
    var gpuMin = 1800      // 0 = leave
    var bdprochot = 1      // 1 = enabled (default)

    static func preset(_ name: String, gpuMax: Int, gpuMinHW: Int) -> PerfProfile {
        var p = PerfProfile()
        p.preset = name
        switch name {
        case "balanced":
            p.epp = 128; p.pl1 = 45; p.pl2 = 65; p.turbo = 0; p.gpuMin = max(gpuMinHW, min(1200, gpuMax))
        case "saver":
            p.epp = 192; p.pl1 = 20; p.pl2 = 35; p.turbo = 0; p.gpuMin = gpuMinHW
        default:   // max: EPP 0, PL1/PL2 unlimited (1024 W), full turbo range, GPU floor 1800 (max sustainable)
            p.preset = "max"; p.epp = 0; p.pl1 = 1024; p.pl2 = 1024; p.turbo = 1; p.gpuMin = min(1800, gpuMax)
        }
        return p
    }
    var presetTitle: String {
        switch preset {
        case "max": return "Max Performance"
        case "balanced": return "Balanced"
        case "saver": return "Battery Saver"
        default: return "Custom"
        }
    }
}

// MARK: - live state

struct PerfLive {
    var haveStatus = false           // debug.hphwp.status could be read
    var hwp = HwpEffect()            // requested against effective EPP
    var hwpfixVersion = 0
    var eppOverride: Int? = nil
    var coreEpps: [Int] = []
    var maxFloor: Int? = nil
    var msrPl1 = 0, msrPl2 = 0, msrPl1En = false, msrPl2En = false, msrLock = false
    var msrPlErr = 0
    var mmioPl1 = 0, mmioPl2 = 0, mmioPl1En = false, mmioPl2En = false, mmioLock = false, mmioTauMs = 0
    var pl4W = 0, pl4Lock = false, dcPl4Target = -1
    var pl3W = 0, pl3En = false, pl3Lock = false, haveTS = false
    var bdProchot: Int? = nil        // live MSR 0x1FC bit 0 (1 = enabled)
    var bdReq: Int? = nil, bdTrips = 0, bdLimit = 95
    var pkgTherm: UInt64 = 0, coreTherm: UInt64? = nil, perfLimit: UInt64 = 0
    var tjmax = 100
    var pkgTempC: Int? = nil
    var psysPl1 = 0, psysEn = false
    var gt = (ok: false, act: 0, req: 0, min: 0, max: 0, rp0: 0, rpn: 0, slpc: 0)
    var gpuClampSuspect = false
    var lpmNow: Int? = nil, lpmAC: Int? = nil, lpmBatt: Int? = nil
    var xcpmLpm: Int? = nil
    var onAC = true
    var fanStatus: String? = nil
    var tuneState = ""

    var effectivePl1: Int {
        let a = msrPl1En ? msrPl1 : Int.max, b = mmioPl1En ? mmioPl1 : Int.max
        let m = min(a, b); return m == Int.max ? 0 : m
    }
    var effectivePl2: Int {
        let a = msrPl2En ? msrPl2 : Int.max, b = mmioPl2En ? mmioPl2 : Int.max
        let m = min(a, b); return m == Int.max ? 0 : m
    }
    // 0x64F IA32 core perf limit reasons (status = low 16 bits, log = high 16 bits)
    static let limitBits: [(UInt64, String)] = [(1, "PROCHOT"), (2, "Thermal"), (0x10, "Residency"), (0x20, "RATL"),
        (0x40, "VR thermal"), (0x80, "VR TDC"), (0x100, "EDP/PL4/PSys"), (0x400, "PL1"), (0x800, "PL2"),
        (0x1000, "Max turbo"), (0x2000, "Turbo atten.")]
    func limitText(_ v: UInt64, log: Bool) -> String {
        let x = log ? (v >> 16) : v
        let l = PerfLive.limitBits.filter { x & $0.0 != 0 }.map(\.1)
        return l.isEmpty ? "none" : l.joined(separator: ", ")
    }
    var thermalNow: Bool { pkgTherm & 1 != 0 || perfLimit & 2 != 0 }
    var prochotNow: Bool { pkgTherm & 4 != 0 || perfLimit & 1 != 0 }
    var powerLimitNow: Bool { perfLimit & 0xC00 != 0 || pkgTherm & 0x400 != 0 }
    var throttleSummary: String {
        if !haveStatus { return "unavailable" }
        var r: [String] = []
        if prochotNow { r.append("PROCHOT") }
        if thermalNow { r.append("THERMAL") }
        if perfLimit & 0x400 != 0 { r.append("PL1") }
        if perfLimit & 0x800 != 0 { r.append("PL2") }
        if perfLimit & 0x100 != 0 { r.append("EDP/PL4") }
        if perfLimit & 0xC0 != 0 { r.append("VR") }
        return r.isEmpty ? "no throttling" : r.joined(separator: " ")
    }
}

func readPerfLive() -> PerfLive {
    var L = PerfLive()
    L.hwpfixVersion = sysInt("debug.hphwp.version") ?? 0
    if let s = sysStr("debug.hphwp.status") {
        L.haveStatus = true
        L.hwp = HwpEffect.parse(s)
        L.eppOverride = tokInt(s, "epp_ovr=")
        L.maxFloor = tokInt(s, "max_floor=")
        if let v = tokHex(s, "MSR_610=") {
            L.msrPl1En = (v >> 15) & 1 == 1; L.msrPl2En = (v >> 47) & 1 == 1; L.msrLock = (v >> 63) & 1 == 1
        }
        if let line = s.split(separator: "\n").first(where: { $0.hasPrefix("HWP_PKG=") }) {
            let l = String(line)
            if let r = l.range(of: "MSR_610=") {
                let t = String(l[r.upperBound...])
                L.msrPl1 = tokInt(t, "(PL1=") ?? 0
                L.msrPl2 = tokInt(t, ",PL2=") ?? 0
            }
        }
        if let r = s.range(of: "MSR_PL: ") { L.msrPlErr = tokInt(String(s[r.upperBound...]), " err=") ?? 0 }
        L.pkgTherm = tokHex(s, "PKG_THERM(1B1)=") ?? 0
        L.perfLimit = tokHex(s, "LIMIT_REASONS(64F)=") ?? 0
        L.tjmax = tokInt(s, "(tjmax=") ?? 100
        if L.tjmax >= 50 { L.pkgTempC = L.tjmax - Int((L.pkgTherm >> 16) & 0x7F) }
        if let vr = tokHex(s, "VR_CUR(601)=") { L.pl4Lock = (vr >> 31) & 1 == 1 }
        if let r = s.range(of: "VR_CUR(601)=") { L.pl4W = tokInt(String(s[r.upperBound...]), " =") ?? 0 }
        if let line = s.split(separator: "\n").first(where: { $0.hasPrefix("PSYS(65C)=") }) {
            let l = String(line)
            L.psysPl1 = tokInt(l, "(PL1=") ?? 0
            L.psysEn = tok(l, " en=") == "1"
        }
        if let line = s.split(separator: "\n").first(where: { $0.hasPrefix("MMIO_RAPL") }) {
            let l = String(line)
            L.mmioPl1 = tokInt(l, "(PL1=") ?? 0
            L.mmioPl1En = tok(l, " en=") == "1"
            L.mmioTauMs = tokInt(l, " tau=") ?? 0
            if let r = l.range(of: ",PL2=") {
                let t = String(l[r.lowerBound...])
                L.mmioPl2 = tokInt(t, ",PL2=") ?? 0
                L.mmioPl2En = tok(t, " en=") == "1"
                L.mmioLock = tok(t, ",lock=") == "1"
            }
        }
        L.dcPl4Target = tokInt(s, "DC_PL4: target=") ?? -1
        if let line = s.split(separator: "\n").first(where: { $0.hasPrefix("TS:") }) {
            let l = String(line)
            L.haveTS = true
            if let r = l.range(of: "PL3(615)=") {
                let t = String(l[r.lowerBound...])
                if let o = t.firstIndex(of: "(") { L.pl3W = Int(t[o...].dropFirst().prefix { $0.isNumber }) ?? 0 }
                L.pl3En = tok(t, " en=") == "1"
                L.pl3Lock = tok(t, " lock=") == "1"
            }
            L.bdProchot = tokInt(l, "BDPROCHOT(1FC bit0)=")
            L.bdReq = tokInt(l, " req=")
            L.bdTrips = tokInt(l, " tripped=") ?? 0
            L.bdLimit = tokInt(l, " templimit=") ?? 95
            L.coreTherm = tokHex(l, "CORE_THERM(19C)=")
            if let p = tokInt(l, " pkg=") { L.pkgTempC = p }
        } else if let pc = tokHex(s, "POWER_CTL(1FC)=") {
            L.bdProchot = Int(pc & 1)
        }
        var epps = Set<Int>()
        for line in s.split(separator: "\n") where line.hasPrefix("CPU") {
            if let t = tok(String(line), ",epp=0x"), let v = Int(t, radix: 16) { epps.insert(v) }
        }
        L.coreEpps = epps.sorted()
    }
    if let g = sysStr("debug.xegfx_gt", cap: 512) {
        L.gt.ok = true
        L.gt.slpc = tokInt(g, "slpc ") ?? 0
        let f: (String) -> Int = { k in
            guard let r = g.range(of: k + " ") else { return 0 }
            return Int(g[r.upperBound...].prefix { $0.isNumber }) ?? 0
        }
        L.gt.act = f("act"); L.gt.req = f("req"); L.gt.min = f("min"); L.gt.max = f("max")
        L.gt.rp0 = f("rp0"); L.gt.rpn = f("rpn")
        L.gpuClampSuspect = L.gt.act > 0 && L.gt.act <= 200 && L.gt.min >= 800
    }
    L.xcpmLpm = sysInt("machdep.xcpm.lpm_enabled")
    L.fanStatus = sysStr("debug.hpfan.status", cap: 4096)   // SMCHPSensors
    L.onAC = powerSourceIsAC()
    return L
}

func powerSourceIsAC() -> Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return true }
    guard let t = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
    return (t as String) != kIOPMBatteryPowerKey
}

/// Low Power Mode from `pmset -g custom` (per source) and `pmset -g` (now); read-only, no root
func readLPM() -> (now: Int?, ac: Int?, batt: Int?) {
    func run(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self)
    }
    var ac: Int? = nil, batt: Int? = nil, now: Int? = nil
    var sect = ""
    for line in run(["-g", "custom"]).split(separator: "\n") {
        if line.hasPrefix("Battery Power") { sect = "b"; continue }
        if line.hasPrefix("AC Power") { sect = "a"; continue }
        let f = line.split(separator: " ", omittingEmptySubsequences: true)
        if f.count >= 2, f[0] == "lowpowermode", let v = Int(f[1]) {
            if sect == "a" { ac = v } else if sect == "b" { batt = v }
        }
    }
    for line in run(["-g"]).split(separator: "\n") {
        let f = line.split(separator: " ", omittingEmptySubsequences: true)
        if f.count >= 2, f[0] == "lowpowermode", let v = Int(f[1]) { now = v }
    }
    return (now, ac, batt)
}

// MARK: - helper client (XPC)

final class HelperClient {
    static let service = "local.hp.coremonitor.helper"
    private var conn: xpc_connection_t?

    private func connection() -> xpc_connection_t {
        if let c = conn { return c }
        let c = xpc_connection_create_mach_service(HelperClient.service, DispatchQueue.main,
                                                   UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED))
        xpc_connection_set_event_handler(c) { [weak self] ev in
            if xpc_get_type(ev) == XPC_TYPE_ERROR { self?.conn = nil }
        }
        xpc_connection_resume(c)
        conn = c
        return c
    }

    func send(_ cmd: String, _ fill: (xpc_object_t) -> Void = { _ in }, done: @escaping (xpc_object_t?) -> Void) {
        let m = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(m, "cmd", cmd)
        fill(m)
        xpc_connection_send_message_with_reply(connection(), m, DispatchQueue.main) { [weak self] r in
            if xpc_get_type(r) == XPC_TYPE_DICTIONARY { done(r) } else { self?.conn = nil; done(nil) }
        }
    }
}

func xi(_ d: xpc_object_t, _ k: String) -> Int { Int(xpc_dictionary_get_int64(d, k)) }
func xs(_ d: xpc_object_t, _ k: String) -> String {
    guard let p = xpc_dictionary_get_string(d, k) else { return "" }
    return String(cString: p)
}

// MARK: - model

final class PerfModel: ObservableObject {
    @Published var live = PerfLive()
    @Published var helperOK = false
    @Published var helperVersion = ""
    @Published var control = true
    @Published var autoclamp = true
    @Published var ac = PerfProfile()
    @Published var dc = PerfProfile()
    @Published var lastApply = ""
    @Published var message = ""
    @Published var bdTripped = false
    var drafts: [String: PerfProfile] = [:]      // unsaved edits, kept while other pages are open
    @Published var result = Outcome.none
    @Published var undo: (which: String, profile: PerfProfile)? = nil
    @Published var askBD: (which: String, profile: PerfProfile)? = nil     // waiting for the BD PROCHOT confirmation
    var assumeHelper = false         // render modes only: draw the enabled state without talking to the helper
    private var resultGen = 0
    let helper = HelperClient()
    private var psSource: CFRunLoopSource?

    init() {
        // power-source change -> refresh the view (the helper applies the profile itself, also with the app closed)
        let cb: IOPowerSourceCallbackType = { _ in
            NotificationCenter.default.post(name: Notification.Name("CMPowerSourceChanged"), object: nil)
        }
        if let src = IOPSNotificationCreateRunLoopSource(cb, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
            psSource = src
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("CMPowerSourceChanged"), object: nil, queue: .main) { [weak self] _ in
            // 2.2.1: with nothing on screen, only remember it. A full refresh starts pmset twice and wakes the helper.
            guard let self else { return }
            if self.onScreen() { self.refresh(full: true) } else { self.stale = true }
        }
    }

    var onScreen: () -> Bool = { true }          // set by AppDelegate: main window or popover visible
    private(set) var stale = false               // the power source changed while nothing was on screen
    func refreshIfStale() { if stale { refresh(full: true) } }

    func refresh(full: Bool, then: (() -> Void)? = nil) {
        if full { stale = false }
        var l = readPerfLive()
        let keep = live
        l.lpmNow = keep.lpmNow; l.lpmAC = keep.lpmAC; l.lpmBatt = keep.lpmBatt
        live = l
        guard full else { then?(); return }
        DispatchQueue.global(qos: .utility).async {
            let lpm = readLPM()
            DispatchQueue.main.async {
                self.live.lpmNow = lpm.now; self.live.lpmAC = lpm.ac; self.live.lpmBatt = lpm.batt
                then?()
            }
        }
        if assumeHelper { helperOK = true } else { helper.send("get") { [weak self] r in self?.take(r) } }
    }

    private func take(_ r: xpc_object_t?) {
        guard let r = r else {
            helperOK = false
            message = "The privileged helper is not answering, so nothing can be changed. Run install.sh with sudo to install it."
            return
        }
        if !helperOK { helperOK = true; message = "" }
        helperVersion = xs(r, "version")
        control = xi(r, "control") == 1
        autoclamp = xi(r, "autoclamp") == 1
        lastApply = xs(r, "last_apply")
        bdTripped = xi(r, "bd_tripped") == 1
        func prof(_ p: String) -> PerfProfile {
            var x = PerfProfile()
            x.preset = xs(r, p + "_preset"); x.epp = xi(r, p + "_epp"); x.pl1 = xi(r, p + "_pl1"); x.pl2 = xi(r, p + "_pl2")
            x.pl3 = xi(r, p + "_pl3"); x.pl4 = xi(r, p + "_pl4"); x.turbo = xi(r, p + "_turbo")
            x.gpuMin = xi(r, p + "_gpu_min"); x.bdprochot = xi(r, p + "_bdprochot")
            return x
        }
        ac = prof("ac"); dc = prof("dc")
        remember("ac", ac); remember("dc", dc)
        let rc = xi(r, "rc")
        if rc != 0 {
            let note = xs(r, "note")
            message = "Helper error \(rc) (\(String(cString: strerror(Int32(rc)))))" + (note.isEmpty ? "" : ": " + note)
        }
    }

    // MARK: changes. Each one ends in `result`: applied, saved for later, or failed with the reason.

    enum Outcome: Equatable { case none, working(String), ok(String), note(String), failed(String) }

    private func begin(_ t: String) { resultGen += 1; message = ""; result = .working(t) }
    private func end(_ o: Outcome) {
        result = o
        resultGen += 1
        let g = resultGen
        if case .failed = o { return }        // failures stay until the next change
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { if g == self.resultGen { self.result = .none } }
    }
    /// error text of a reply, nil when the helper accepted the command
    private func refusal(_ r: xpc_object_t?) -> String? {
        guard let r else { return "The helper did not answer. Nothing was changed." }
        let rc = xi(r, "rc")
        if rc == 0 { return nil }
        let note = xs(r, "note")
        return "The helper refused it: \(String(cString: strerror(Int32(rc))))" + (note.isEmpty ? "." : " (\(note)).")
    }
    func profile(_ which: String) -> PerfProfile { which == "ac" ? ac : dc }

    /// Preset buttons and Undo go through here: a profile that turns BD PROCHOT off is confirmed first.
    func request(_ which: String, _ p: PerfProfile) {
        if p.bdprochot == 0 && profile(which).bdprochot != 0 { askBD = (which, p) } else { save(which, p) }
    }

    func save(_ which: String, _ p: PerfProfile) {
        let name = which == "ac" ? "AC" : "Battery", before = profile(which)
        begin("Saving the \(name) profile")
        helper.send("set_profile", { m in
            xpc_dictionary_set_string(m, "which", which)
            xpc_dictionary_set_string(m, "preset", p.preset)
            xpc_dictionary_set_int64(m, "epp", Int64(p.epp))
            xpc_dictionary_set_int64(m, "pl1", Int64(p.pl1))
            xpc_dictionary_set_int64(m, "pl2", Int64(p.pl2))
            xpc_dictionary_set_int64(m, "pl3", Int64(p.pl3))
            xpc_dictionary_set_int64(m, "pl4", Int64(p.pl4))
            xpc_dictionary_set_int64(m, "turbo", Int64(p.turbo))
            xpc_dictionary_set_int64(m, "gpu_min", Int64(p.gpuMin))
            xpc_dictionary_set_int64(m, "bdprochot", Int64(p.bdprochot))
        }) { [weak self] r in
            guard let self else { return }
            let bad = self.refusal(r)
            self.take(r)
            if let bad { self.end(.failed(bad)); self.refresh(full: false); return }
            if before != p { self.undo = (which, before) }
            if (which == "ac") != self.live.onAC {
                self.end(.ok("\(name) profile saved. It applies when you \(which == "ac" ? "plug in" : "unplug")."))
            } else if !self.control {
                self.end(.note("\(name) profile saved, but not applied: Auto profile is off."))
            } else {
                // read the hardware back instead of trusting the reply
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    self.refresh(full: false)
                    self.end(Self.check(p, self.live, name: name))
                }
            }
        }
    }
    /// compares what was asked for with what the drivers report now
    static func check(_ p: PerfProfile, _ L: PerfLive, name: String) -> Outcome {
        guard L.haveStatus else { return .note("\(name) profile saved. The result cannot be checked: ThinkBookHWPFix does not report its state.") }
        var bad: [String] = [], later: [String] = []
        if let e = L.eppOverride, e != p.epp { bad.append("EPP request is \(e), not \(p.epp)") }
        if L.effectivePl1 != p.pl1 { bad.append("PL1 is \(L.effectivePl1) W, not \(p.pl1) W") }
        if L.effectivePl2 != p.pl2 { bad.append("PL2 is \(L.effectivePl2) W, not \(p.pl2) W") }
        if p.pl3 > 0, L.haveTS, !(L.pl3En && L.pl3W == p.pl3) { bad.append("PL3 is \(L.pl3En ? "\(L.pl3W) W" : "off")") }
        if p.pl4 > 0, name == "AC", L.pl4W != p.pl4 { bad.append("PL4 is \(L.pl4W) W, not \(p.pl4) W") }
        if let b = L.bdProchot, b != p.bdprochot { bad.append("BD PROCHOT is \(b == 1 ? "still on" : "still off")") }
        if p.gpuMin > 0, L.gt.ok {
            let want = min(max(p.gpuMin, L.gt.rpn), L.gt.max)
            if L.gt.min != want { L.gt.min > want ? later.append("The GPU minimum drops to \(want) MHz in a few seconds.") : bad.append("GPU minimum is \(L.gt.min) MHz, not \(want) MHz") }
        }
        if L.hwp.eppInEffect == false { later.append("The CPU does not follow the EPP request; it uses \(L.hwp.effectiveText).") }
        if !bad.isEmpty { return .failed("\(name) profile saved, but not everything applied: " + bad.joined(separator: "; ") + ".") }
        return later.isEmpty ? .ok("\(name) profile applied.") : .note("\(name) profile applied. " + later.joined(separator: " "))
    }
    private func toggle(_ cmd: String, _ on: Bool, _ what: String, _ read: @escaping (PerfModel) -> Bool) {
        begin("Changing \(what)")
        helper.send(cmd, { xpc_dictionary_set_int64($0, "on", on ? 1 : 0) }) { [weak self] r in
            guard let self else { return }
            let bad = self.refusal(r)
            self.take(r); self.refresh(full: false)
            self.end(bad.map { .failed($0) } ?? (read(self) == on ? .ok("\(what) is \(on ? "on" : "off").") : .failed("\(what) did not change.")))
        }
    }
    func setControl(_ on: Bool) { toggle("set_control", on, "Auto profile") { $0.control } }
    func setAutoclamp(_ on: Bool) { toggle("set_autoclamp", on, "GPU clamp fix") { $0.autoclamp } }
    func applyNow() {
        begin("Applying the profile")
        helper.send("apply_now") { [weak self] r in
            guard let self else { return }
            let bad = self.refusal(r)
            self.take(r)
            if let bad { self.end(.failed(bad)); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                self.refresh(full: false)
                self.end(Self.check(self.activeProfile, self.live, name: self.live.onAC ? "AC" : "Battery"))
            }
        }
    }
    func clearClamp() {
        begin("Clearing the GPU clamp (HPECWake replay 2, then 3)")
        helper.send("clear_gpu_clamp") { [weak self] r in
            guard let self else { return }
            let bad = self.refusal(r), note = r.map { xs($0, "note") } ?? ""
            self.take(r); self.refresh(full: false)
            self.end(bad.map { .failed($0) } ?? .ok("GPU clamp cleared (\(note))."))
        }
    }
    /// explicit user action only - never called automatically (user rule: no Low Power Mode on unplug)
    func setLPM(scope: String, on: Bool) {
        let what = "Low Power Mode on \(scope == "ac" ? "AC" : "battery")"
        begin("Changing \(what)")
        helper.send("set_lpm", { m in
            xpc_dictionary_set_string(m, "scope", scope)
            xpc_dictionary_set_int64(m, "value", on ? 1 : 0)
        }) { [weak self] r in
            guard let self else { return }
            let bad = self.refusal(r)
            self.take(r)
            self.refresh(full: true) {
                let now = scope == "ac" ? self.live.lpmAC : self.live.lpmBatt
                self.end(bad.map { .failed($0) } ?? (now == (on ? 1 : 0) ? .ok("\(what) is \(on ? "on" : "off").") : .failed("\(what) did not change.")))
            }
        }
    }

    // The last custom profile of each source, so the Custom button can bring it back after trying a preset.
    private func remember(_ which: String, _ p: PerfProfile) {
        guard p.preset == "custom" else { return }
        UserDefaults.standard.set([p.epp, p.pl1, p.pl2, p.pl3, p.pl4, p.turbo, p.gpuMin, p.bdprochot], forKey: "lastCustom.\(which)")
    }
    func lastCustom(_ which: String) -> PerfProfile? {
        guard let a = UserDefaults.standard.array(forKey: "lastCustom.\(which)") as? [Int], a.count == 8 else { return nil }
        return PerfProfile(preset: "custom", epp: a[0], pl1: a[1], pl2: a[2], pl3: a[3], pl4: a[4], turbo: a[5], gpuMin: a[6], bdprochot: a[7])
    }

    var activeProfile: PerfProfile { live.onAC ? ac : dc }
}

let gPerf = PerfModel()
var gOpenPerf: () -> Void = {}
