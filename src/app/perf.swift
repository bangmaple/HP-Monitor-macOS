// perf.swift - CoreMonitor 1.1.0 "Performance" section: live CPU/GPU power state (read-only sysctls by exact name),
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
    L.fanStatus = sysStr("debug.hpfan.status", cap: 4096)   // placeholder: appears when the fan kext exists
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
            self?.refresh(full: true)
        }
    }

    func refresh(full: Bool) {
        var l = readPerfLive()
        let keep = live
        l.lpmNow = keep.lpmNow; l.lpmAC = keep.lpmAC; l.lpmBatt = keep.lpmBatt
        live = l
        if full {
            DispatchQueue.global(qos: .utility).async {
                let lpm = readLPM()
                DispatchQueue.main.async {
                    self.live.lpmNow = lpm.now; self.live.lpmAC = lpm.ac; self.live.lpmBatt = lpm.batt
                }
            }
            helper.send("get") { [weak self] r in self?.take(r) }
        }
    }

    private func take(_ r: xpc_object_t?) {
        guard let r = r else {
            helperOK = false
            message = "Helper not reachable: run install.sh (sudo) to install the privileged helper."
            return
        }
        helperOK = true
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
        let rc = xi(r, "rc")
        if rc != 0 {
            let note = xs(r, "note")
            message = "Helper error \(rc) (\(String(cString: strerror(Int32(rc)))))" + (note.isEmpty ? "" : ": " + note)
        }
    }

    func save(_ which: String, _ p: PerfProfile) {
        message = ""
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
        }) { [weak self] r in self?.take(r); self?.refresh(full: false) }
    }
    func setControl(_ on: Bool) {
        helper.send("set_control", { xpc_dictionary_set_int64($0, "on", on ? 1 : 0) }) { [weak self] r in self?.take(r) }
    }
    func setAutoclamp(_ on: Bool) {
        helper.send("set_autoclamp", { xpc_dictionary_set_int64($0, "on", on ? 1 : 0) }) { [weak self] r in self?.take(r) }
    }
    func applyNow() { helper.send("apply_now") { [weak self] r in self?.take(r); self?.refresh(full: false) } }
    func clearClamp() {
        message = "Clearing GPU clamp (HPECWake replay 2 + 3)..."
        helper.send("clear_gpu_clamp") { [weak self] r in
            self?.take(r)
            if let r = r, xi(r, "rc") == 0 { self?.message = xs(r, "note") }
            self?.refresh(full: false)
        }
    }
    /// explicit user action only - never called automatically (user rule: no Low Power Mode on unplug)
    func setLPM(scope: String, on: Bool) {
        helper.send("set_lpm", { m in
            xpc_dictionary_set_string(m, "scope", scope)
            xpc_dictionary_set_int64(m, "value", on ? 1 : 0)
        }) { [weak self] r in self?.take(r); self?.refresh(full: true) }
    }

    var activeProfile: PerfProfile { live.onAC ? ac : dc }
    var summary: String {
        let L = live
        var s = helperOK ? "\(activeProfile.presetTitle) (\(L.onAC ? "AC" : "battery"))" : "helper not installed"
        if !control && helperOK { s = "control off (xegfx-hp-tune)" }
        s += " · EPP \(L.eppOverride.map { $0 < 0 ? "XCPM" : String($0) } ?? "n/a")"
        s += " · PL1 \(L.effectivePl1) W"
        if L.gt.ok { s += " · GPU ≥\(L.gt.min)" }
        s += " · LPM \(L.lpmNow.map { $0 == 1 ? "ON" : "off" } ?? "?")"
        return s
    }
}

let gPerf = PerfModel()
var gOpenPerf: () -> Void = {}

// MARK: - views

struct PerfSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 12, weight: .semibold))
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }
}

struct KV: View {
    let k: String; let v: String; var warn = false
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).foregroundColor(.secondary).frame(width: 150, alignment: .leading)
            Text(v).foregroundColor(warn ? .red : .primary).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11).monospacedDigit())
    }
}

struct ProfileEditor: View {
    @ObservedObject var model: PerfModel
    let which: String           // "ac" | "dc"
    @State var p: PerfProfile
    @State private var confirmBD = false
    @State private var dirty = false

    var gpuMax: Int { model.live.gt.max > 0 ? model.live.gt.max : 2250 }
    var gpuMinHW: Int { model.live.gt.rpn > 0 ? model.live.gt.rpn : 100 }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Preset")
                Picker("", selection: Binding(get: { p.preset }, set: { name in
                    if name == "custom" { p.preset = "custom" } else { p = PerfProfile.preset(name, gpuMax: gpuMax, gpuMinHW: gpuMinHW) }
                    dirty = true
                })) {
                    Text("Max Performance").tag("max")
                    Text("Balanced").tag("balanced")
                    Text("Battery Saver").tag("saver")
                    Text("Custom").tag("custom")
                }
                .labelsHidden().pickerStyle(.segmented)
            }
            Divider()
            HStack {
                Toggle("CPU EPP", isOn: Binding(get: { p.epp >= 0 }, set: { p.epp = $0 ? 0 : -1; custom() }))
                    .toggleStyle(.checkbox).frame(width: 90, alignment: .leading)
                if p.epp >= 0 {
                    Slider(value: Binding(get: { Double(p.epp) }, set: { p.epp = Int($0); custom() }), in: 0...255, step: 1)
                    Text(verbatim: "\(p.epp) \(eppName(p.epp))").monospacedDigit().frame(width: 120, alignment: .leading)
                } else {
                    Text("XCPM / CPUFriend default (0x30)").foregroundColor(.secondary)
                    Spacer()
                }
            }
            Text("EPP applies to all 16 cores (ThinkBookHWPFix epp_override is global; 0 = performance, 255 = power save).")
                .font(.system(size: 10)).foregroundColor(.secondary)
            HStack(spacing: 14) {
                numField("PL1 W", $p.pl1, 5...1024)
                numField("PL2 W", $p.pl2, 5...1024)
                Text("1024 = unlimited").font(.system(size: 10)).foregroundColor(.secondary)
            }
            HStack(spacing: 14) {
                optField("PL3 W", $p.pl3, 40...200, offTitle: "disabled", allowZero: true)
                if which == "ac" {
                    optField("PL4 W", $p.pl4, 40...127, offTitle: nil, allowZero: false)
                } else {
                    Text(verbatim: "PL4 on battery: dc_pl4 (\(model.live.dcPl4Target > 0 ? "\(model.live.dcPl4Target) W, battery-current budget" : "off"))")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
            }
            Toggle("Full turbo range on every core (HWP max = highest, drops XCPM per-core caps)",
                   isOn: Binding(get: { p.turbo == 1 }, set: { p.turbo = $0 ? 1 : 0; custom() }))
                .toggleStyle(.checkbox)
            HStack {
                Toggle("GPU min", isOn: Binding(get: { p.gpuMin > 0 }, set: { p.gpuMin = $0 ? min(1800, gpuMax) : 0; custom() }))
                    .toggleStyle(.checkbox).frame(width: 90, alignment: .leading)
                if p.gpuMin > 0 {
                    Slider(value: Binding(get: { Double(min(max(p.gpuMin, gpuMinHW), gpuMax)) },
                                          set: { p.gpuMin = Int($0 / 50) * 50; custom() }),
                           in: Double(gpuMinHW)...Double(max(gpuMax, gpuMinHW + 50)), step: 50)
                    Text(verbatim: "\(p.gpuMin) MHz").monospacedDigit().frame(width: 80, alignment: .leading)
                } else {
                    Text("leave as is").foregroundColor(.secondary); Spacer()
                }
            }
            Text(verbatim: "GPU max = hardware max \(gpuMax) MHz (RP0); XeGfx exposes no max-frequency knob, SLPC boosts up to it.")
                .font(.system(size: 10)).foregroundColor(.secondary)
            Toggle("Disable BD PROCHOT (ignore external PROCHOT from EC/VR) - expert", isOn: Binding(
                get: { p.bdprochot == 0 },
                set: { on in if on { confirmBD = true } else { p.bdprochot = 1; custom() } }))
                .toggleStyle(.checkbox)
                .disabled(model.live.hwpfixVersion < 120)
            if model.live.hwpfixVersion < 120 {
                Text(verbatim: "PL3 / PL4 / BD PROCHOT need ThinkBookHWPFix 1.2.0 (staged in this kit); with \(model.live.hwpfixVersion) they are skipped.")
                    .font(.system(size: 10)).foregroundColor(.orange)
            }
            HStack {
                Button("Save \(which == "ac" ? "AC" : "battery") profile") { model.save(which, p); dirty = false }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.helperOK)
                Button("Revert") { p = which == "ac" ? model.ac : model.dc; dirty = false }.disabled(!dirty)
                if dirty { Text("unsaved").foregroundColor(.orange).font(.system(size: 10)) }
            }
        }
        .font(.system(size: 11))
        .onReceive(model.$ac) { if which == "ac" && !dirty { p = $0 } }
        .onReceive(model.$dc) { if which == "dc" && !dirty { p = $0 } }
        .alert("Disable BD PROCHOT?", isPresented: $confirmBD) {
            Button("Disable (I understand)", role: .destructive) { p.bdprochot = 0; custom() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: "The CPU will ignore PROCHOT requests from the embedded controller and the voltage regulator, e.g. battery or VR over-current protection. The CPU's own TjMax thermal throttling and critical-temperature shutdown still work. On battery this can cause sudden shutdowns. It is re-enabled automatically at \(model.live.bdLimit) °C, when the helper stops, and when you hand control back.")
        }
    }

    func custom() { dirty = true; if p.preset != "custom" { p.preset = "custom" } }
    func eppName(_ v: Int) -> String {
        switch v { case 0..<32: return "performance"; case 32..<112: return "balance perf"; case 112..<160: return "balanced"
        case 160..<224: return "balance power"; default: return "power save" }
    }
    func numField(_ t: String, _ b: Binding<Int>, _ r: ClosedRange<Int>) -> some View {
        HStack(spacing: 4) {
            Text(t)
            TextField("", value: Binding(get: { b.wrappedValue }, set: { b.wrappedValue = min(max($0, r.lowerBound), r.upperBound); custom() }),
                      format: .number.grouping(.never))
                .frame(width: 54).textFieldStyle(.roundedBorder)
        }
    }
    func optField(_ t: String, _ b: Binding<Int>, _ r: ClosedRange<Int>, offTitle: String?, allowZero: Bool) -> some View {
        HStack(spacing: 4) {
            Text(t)
            Picker("", selection: Binding(get: { b.wrappedValue < 0 ? -1 : (b.wrappedValue == 0 ? 0 : 1) }, set: { m in
                b.wrappedValue = m < 0 ? -1 : (m == 0 ? 0 : r.lowerBound + (r.upperBound - r.lowerBound) / 2); custom()
            })) {
                Text("untouched").tag(-1)
                if allowZero, let o = offTitle { Text(o).tag(0) }
                Text("set").tag(1)
            }
            .labelsHidden().frame(width: 100)
            if b.wrappedValue > 0 {
                TextField("", value: Binding(get: { b.wrappedValue }, set: { b.wrappedValue = min(max($0, r.lowerBound), r.upperBound); custom() }),
                          format: .number.grouping(.never))
                    .frame(width: 48).textFieldStyle(.roundedBorder)
            }
        }
    }
}

struct PerfView: View {
    @ObservedObject var model: PerfModel
    @State private var tab = "ac"

    var body: some View {
        let L = model.live
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Performance").font(.title3.bold())
                    Spacer()
                    Text(model.helperOK ? "helper \(model.helperVersion) connected" : "helper not installed")
                        .font(.system(size: 11)).foregroundColor(model.helperOK ? .green : .red)
                }
                if !model.message.isEmpty {
                    Text(model.message).font(.system(size: 11)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                }
                PerfSection(title: "Status now (\(L.onAC ? "AC power" : "battery"))") {
                    KV(k: "Throttling now", v: L.throttleSummary, warn: L.prochotNow || L.thermalNow)
                    KV(k: "Package temperature", v: L.pkgTempC.map { "\($0) °C (TjMax \(L.tjmax) °C)" } ?? "n/a", warn: (L.pkgTempC ?? 0) >= 95)
                    KV(k: "Limit reasons (64F)", v: L.limitText(L.perfLimit, log: false))
                    KV(k: "  since boot (log)", v: L.limitText(L.perfLimit, log: true))
                    KV(k: "Pkg therm (1B1)", v: String(format: "0x%llx%@%@%@%@", L.pkgTherm,
                        L.pkgTherm & 1 != 0 ? " THERMAL" : "", L.pkgTherm & 4 != 0 ? " PROCHOT" : "",
                        L.pkgTherm & 8 != 0 ? " prochot-log" : "", L.pkgTherm & 0x800 != 0 ? " PL-log" : ""))
                    if let c = L.coreTherm {
                        KV(k: "Core therm (19C)", v: String(format: "0x%llx%@%@", c, c & 1 != 0 ? " THERMAL" : "", c & 4 != 0 ? " PROCHOT" : ""))
                    }
                    KV(k: "BD PROCHOT (1FC.0)", v: L.bdProchot.map { $0 == 1 ? "enabled" : "DISABLED" } ?? "n/a", warn: L.bdProchot == 0)
                    if model.bdTripped || L.bdTrips > 0 {
                        KV(k: "  temperature guard", v: "re-enabled BD PROCHOT \(L.bdTrips)x (≥ \(L.bdLimit) °C)", warn: true)
                    }
                    Divider()
                    KV(k: "EPP override", v: L.eppOverride.map { $0 < 0 ? "-1 (XCPM)" : "\($0)" } ?? "n/a (HWPFix missing)")
                    KV(k: "EPP per core (cached)", v: L.coreEpps.isEmpty ? "n/a" : L.coreEpps.map { String(format: "0x%02x", $0) }.joined(separator: " "))
                    KV(k: "Full turbo range", v: L.maxFloor.map { $0 == 1 ? "on (max_floor=1)" : "off (XCPM caps)" } ?? "n/a")
                    KV(k: "PL1 MSR / MMIO", v: "\(L.msrPl1En ? "\(L.msrPl1) W" : "off") / \(L.mmioPl1En ? "\(L.mmioPl1) W" : "off")  tau \(L.mmioTauMs / 1000) s  -> \(L.effectivePl1) W")
                    KV(k: "PL2 MSR / MMIO", v: "\(L.msrPl2En ? "\(L.msrPl2) W" : "off (not writable here)") / \(L.mmioPl2En ? "\(L.mmioPl2) W" : "off")  -> \(L.effectivePl2) W")
                    KV(k: "PL locks", v: "MSR 0x610 \(L.msrLock ? "LOCKED" : "unlocked"), MMIO 0x59A0 \(L.mmioLock ? "LOCKED" : "unlocked")")
                    KV(k: "PL3 (615)", v: L.haveTS ? (L.pl3En ? "\(L.pl3W) W" : "disabled") + (L.pl3Lock ? " LOCKED" : "") : "n/a (needs HWPFix 1.2.0)")
                    KV(k: "PL4 (601)", v: "\(L.pl4W) W\(L.pl4Lock ? " LOCKED" : "") (EDP/VR peak; not raised above the firmware's 127 W)")
                    KV(k: "PSys PL (65C)", v: L.psysEn ? "\(L.psysPl1) W (EC/charger; not changed by CoreMonitor)" : "off")
                    Divider()
                    if L.gt.ok {
                        KV(k: "GPU act / req", v: "\(L.gt.act) / \(L.gt.req) MHz (SLPC \(L.gt.slpc))")
                        KV(k: "GPU min / max / RPn", v: "\(L.gt.min) / \(L.gt.max) / \(L.gt.rpn) MHz")
                        KV(k: "GPU 100 MHz clamp", v: L.gpuClampSuspect ? "SUSPECTED (act \(L.gt.act) MHz)" : "no", warn: L.gpuClampSuspect)
                    } else {
                        KV(k: "GPU", v: "XeGfx not loaded")
                    }
                    KV(k: "Low Power Mode", v: "now \(onoff(L.lpmNow)) · AC \(onoff(L.lpmAC)) · battery \(onoff(L.lpmBatt)) · XCPM lpm \(L.xcpmLpm.map(String.init) ?? "?")")
                    Text(verbatim: "Hardware thermal protection (TjMax \(L.tjmax) °C thermal throttling, PROCHOT from the CPU itself, critical-temperature shutdown) cannot be disabled and CoreMonitor does not try: when it engages, clocks drop whatever the profile says. 'No throttle' here means no software/firmware power caps (EPP, PL1/PL2, XCPM caps, GPU floor).")
                        .font(.system(size: 10)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                PerfSection(title: "Control") {
                    Toggle("CoreMonitor controls CPU/GPU (off = xegfx-hp-tune.sh profile)", isOn: Binding(
                        get: { model.control }, set: { model.setControl($0) }))
                        .toggleStyle(.checkbox).disabled(!model.helperOK)
                    Toggle("Clear the GPU 100 MHz clamp automatically (HPECWake replay)", isOn: Binding(
                        get: { model.autoclamp }, set: { model.setAutoclamp($0) }))
                        .toggleStyle(.checkbox).disabled(!model.helperOK)
                    HStack {
                        Button("Apply now") { model.applyNow() }.disabled(!model.helperOK || !model.control)
                        Button("Clear GPU clamp now") { model.clearClamp() }.disabled(!model.helperOK)
                    }
                    if !model.lastApply.isEmpty {
                        Text("Last: " + model.lastApply).font(.system(size: 10)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
                .font(.system(size: 11))
                PerfSection(title: "Profiles (applied automatically on plug/unplug and after wake)") {
                    Picker("", selection: $tab) {
                        Text(verbatim: "AC power\(L.onAC ? " (active)" : "")").tag("ac")
                        Text(verbatim: "Battery\(!L.onAC ? " (active)" : "")").tag("dc")
                    }
                    .labelsHidden().pickerStyle(.segmented)
                    if tab == "ac" { ProfileEditor(model: model, which: "ac", p: model.ac).id("ac") }
                    else { ProfileEditor(model: model, which: "dc", p: model.dc).id("dc") }
                }
                PerfSection(title: "Low Power Mode (macOS)") {
                    Text("Off by default on AC and battery. CoreMonitor never turns it on by itself (not on unplug, not in any preset); only these switches change it.")
                        .font(.system(size: 10)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 20) {
                        Toggle("On AC", isOn: Binding(get: { L.lpmAC == 1 }, set: { model.setLPM(scope: "ac", on: $0) }))
                        Toggle("On battery", isOn: Binding(get: { L.lpmBatt == 1 }, set: { model.setLPM(scope: "battery", on: $0) }))
                    }
                    .toggleStyle(.switch).disabled(!model.helperOK)
                }
                .font(.system(size: 11))
                if let f = L.fanStatus {
                    PerfSection(title: "Fan (debug.hpfan)") {
                        Text(f).font(.system(size: 10).monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(14)
        }
        .frame(minWidth: 560, idealWidth: 580, minHeight: 500, idealHeight: 820)
    }
    func onoff(_ v: Int?) -> String { v.map { $0 == 1 ? "ON" : "off" } ?? "?" }
}

// MARK: - window

final class PerfWindowController: NSObject, NSWindowDelegate {
    let model: PerfModel
    var window: NSWindow?
    var timer: DispatchSourceTimer?
    var ticks = 0
    init(model: PerfModel) { self.model = model }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: PerfView(model: model))
            let w = NSWindow(contentViewController: host)
            w.title = "CoreMonitor - Performance"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 580, height: 820))
            w.isReleasedWhenClosed = false
            w.delegate = self
            window = w
        }
        model.refresh(full: true)
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        startTimer()
    }
    func startTimer() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 2, repeating: 2.0, leeway: .milliseconds(300))
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.ticks += 1
            self.model.refresh(full: self.ticks % 5 == 0)   // pmset + helper every 10 s, sysctls every 2 s
        }
        t.resume()
        timer = t
    }
    func windowWillClose(_ notification: Notification) {
        timer?.cancel(); timer = nil
    }
}
