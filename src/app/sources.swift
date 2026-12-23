// sources.swift - readings added in 2.2.0 and the in-memory history. Everything here is read-only and needs no root.
// A reading that is missing is nil and shows as "unavailable"; nothing is filled in.
import AppKit
import SwiftUI
import Combine
import IOKit
import IOKit.kext
import IOKit.pwr_mgt

// MARK: - EPP: requested against effective

/// Which EPP a core really uses. A core with Package_Control set (`pkg=1`) follows the package request and ignores its
/// own EPP byte unless EPP_Valid is set. ThinkBookHWPFix 1.2.4 prints the valid bits as `v=` (bits 63:59, so 2 = EPP,
/// 8 = maximum); 1.2.3 never sets them and does not print them.
struct HwpEffect: Equatable {
    var requested: Int? = nil          // debug.hphwp.epp_override, -1 = no override
    var effective: [Int] = []          // distinct values over all cores; empty = cannot be read
    var pkgEpp: Int? = nil, pkgMax: Int? = nil
    var turboMatters: Bool? = nil      // does any core listen to its own maximum? nil = cannot be read

    var eppInEffect: Bool? {
        guard let r = requested, r >= 0, !effective.isEmpty else { return nil }
        return effective == [r]
    }
    var effectiveText: String { effective.isEmpty ? "unavailable" : effective.map(String.init).joined(separator: ", ") }

    static func parse(_ s: String) -> HwpEffect {
        var h = HwpEffect()
        h.requested = tokInt(s, "epp_ovr=")
        if let l = s.split(separator: "\n").first(where: { $0.hasPrefix("HWP_PKG=") }), let t = tok(String(l), ",epp=0x") {
            h.pkgEpp = Int(t, radix: 16); h.pkgMax = tokInt(String(l), ",max=")
        }
        var eff = Set<Int>(), complete = true, own = false, seen = false
        for line in s.split(separator: "\n") where line.hasPrefix("CPU") && line.contains("req(") {
            let l = String(line)
            guard let pkg = tokInt(l, ",pkg="), let t = tok(l, ",epp=0x"), let epp = Int(t, radix: 16) else { complete = false; continue }
            seen = true
            let v = tok(l, ",v=").flatMap { Int($0, radix: 16) } ?? 0
            if pkg == 0 || v & 2 != 0 { eff.insert(epp) } else if let p = h.pkgEpp { eff.insert(p) } else { complete = false }
            if pkg == 0 || v & 8 != 0 { own = true }
        }
        if seen && complete { h.effective = eff.sorted(); h.turboMatters = own }
        return h
    }
}

// MARK: - fan (SMCHPSensors status text)

struct FanInfo: Equatable {
    var driver = "", mode = "", fault = ""
    var rpm: Int? = nil, targetRpm: Int? = nil, maxRpm: Int? = nil, table: Int? = nil

    static func parse(_ s: String) -> FanInfo {
        var f = FanInfo()
        let parts = s.components(separatedBy: " | ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func rpm(_ part: String, after key: String) -> Int? {
            guard let r = part.range(of: key) else { return nil }
            let rest = part[r.upperBound...]
            guard let e = rest.range(of: " rpm") else { return nil }
            return Int(rest[..<e.lowerBound].split(whereSeparator: { !$0.isNumber }).last ?? "")
        }
        for p in parts {
            if p.hasPrefix("SMCHPSensors") { f.driver = p.replacingOccurrences(of: " fan ", with: " ") }
            if p.hasPrefix("mode ") { f.mode = p.split(separator: " ").dropFirst(2).joined(separator: " ") }
            if p.hasPrefix("fault: ") { f.fault = String(p.dropFirst(7)) }
            if p.hasPrefix("max ") { f.maxRpm = rpm(p, after: "= ") }
            if p.contains("FRDC") { f.rpm = rpm(p, after: "FRDC") }
            if p.contains("(target ") { f.targetRpm = rpm(p, after: "(target ") }
            if p.hasPrefix("table ") { f.table = Int(p.dropFirst(6).prefix { $0.isNumber }) }
        }
        return f
    }
}

// MARK: - GPU driver statistics

struct GpuStats { var load: Double? = nil, tempC: Double? = nil, memUsed: UInt64? = nil }

func readGpuStats() -> GpuStats {
    var g = GpuStats(), it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return g }
    defer { IOObjectRelease(it) }
    while case let s = IOIteratorNext(it), s != 0 {
        defer { IOObjectRelease(s) }
        guard let d = IORegistryEntryCreateCFProperty(s, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any] else { continue }
        func n(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue }
        if g.load == nil { g.load = n("Device Utilization %") }
        if g.tempC == nil, let t = n("Temperature(C)"), t > 0, t < 130 { g.tempC = t }
        if g.memUsed == nil { g.memUsed = n("vramUsedBytes").map { UInt64($0) } }
    }
    return g
}

// MARK: - processes, drivers, sleep

struct ProcRow: Identifiable { let id: Int; let name: String; let cpu: Double?; let rss: UInt64 }

/// CPU time deltas from /bin/ps (setuid root in macOS, so it also sees system processes). Runs only on the Processes page.
final class ProcReader {
    private var last: [Int: Double] = [:], lastT = Date.distantPast
    static func seconds(_ s: Substring) -> Double? {      // [[dd-]hh:]mm:ss.cc
        var days = 0.0, rest = s
        if let d = s.firstIndex(of: "-") { days = Double(s[..<d]) ?? 0; rest = s[s.index(after: d)...] }
        var v = 0.0
        for p in rest.split(separator: ":") { guard let x = Double(p) else { return nil }; v = v * 60 + x }
        return days * 86400 + v
    }
    func parse(_ out: String, at now: Date) -> [ProcRow] {
        let dt = now.timeIntervalSince(lastT)
        var cur: [Int: Double] = [:], rows: [ProcRow] = []
        for l in out.split(separator: "\n") {
            let f = l.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, let pid = Int(f[0]), let t = Self.seconds(f[1]), let kb = UInt64(f[2]) else { continue }
            cur[pid] = t
            let cpu = dt < 60 ? last[pid].map { max(0, (t - $0) / dt * 100) } : nil
            rows.append(ProcRow(id: pid, name: f[3].trimmingCharacters(in: .whitespaces), cpu: cpu, rss: kb * 1024))
        }
        last = cur; lastT = now
        return rows
    }
    func read() -> [ProcRow] { parse(runTool("/bin/ps", ["-Aceo", "pid=,time=,rss=,comm="]), at: Date()) }
}

func runTool(_ path: String, _ args: [String]) -> String {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: d, as: UTF8.self)
}

struct DriverRow: Identifiable { let id: String; let version: String; var name: String { let l = id.split(separator: ".").last.map(String.init) ?? id; return l == "kext" ? id : l } }

func readDrivers() -> [DriverRow] {
    guard let d = KextManagerCopyLoadedKextInfo(nil, ["CFBundleVersion"] as CFArray)?.takeRetainedValue() as? [String: [String: Any]] else { return [] }
    return d.filter { !$0.key.hasPrefix("com.apple.") && $0.key != "__kernel__" }
        .map { DriverRow(id: $0.key, version: $0.value["CFBundleVersion"] as? String ?? "") }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

struct SleepInfo {
    var boot: Date? = nil, slept: Date? = nil, woke: Date? = nil
    var sleeps: Int? = nil, wakes: Int? = nil, cancelled: Int? = nil
    var blockers: [String] = []       // processes holding a sleep assertion now
}

func readSleep() -> SleepInfo {
    var s = SleepInfo()
    func t(_ n: String) -> Date? { var v = 0.0; return cm_sysctl_time(n, &v) == 0 ? Date(timeIntervalSince1970: v) : nil }
    s.boot = t("kern.boottime"); s.slept = t("kern.sleeptime"); s.woke = t("kern.waketime")
    if let st = sysStr("debug.hphwp.status"), let l = st.split(separator: "\n").first(where: { $0.contains("SLEEPQ:") }) {
        let q = String(l)
        s.sleeps = tokInt(q, " sleeps="); s.wakes = tokInt(q, " wakes="); s.cancelled = tokInt(q, " cancelled=")
    }
    var u: Unmanaged<CFDictionary>?
    if IOPMCopyAssertionsByProcess(&u) == kIOReturnSuccess, let d = u?.takeRetainedValue() as? [Int: [[String: Any]]] {
        var names = Set<String>()
        for a in d.values.joined() where ["PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion"].contains(a["AssertType"] as? String ?? "") {
            if let n = a["Process Name"] as? String { names.insert(n) }
        }
        s.blockers = names.sorted()
    }
    return s
}

// MARK: - formatting

func fmtBytes(_ v: UInt64?) -> String {
    guard let v else { return "unavailable" }
    let g = Double(v) / 1_073_741_824
    return g >= 100 ? String(format: "%.0f GB", g) : g >= 1 ? String(format: "%.1f GB", g) : String(format: "%.0f MB", g * 1024)
}
func fmtRate(_ v: Double?) -> String {
    guard let v else { return "unavailable" }
    return v >= 1e6 ? String(format: "%.1f MB/s", v / 1e6) : String(format: "%.0f KB/s", v / 1e3)
}
func fmtDur(_ s: TimeInterval) -> String {
    let m = Int(s) / 60
    return m >= 1440 ? "\(m / 1440) d \(m % 1440 / 60) h" : m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(m) min"
}
func orUnavailable(_ v: Double?, _ f: String) -> String { v.map { String(format: f, $0) } ?? "unavailable" }

// MARK: - history

enum Metric: Int, CaseIterable { case cpu, power, temp, pMHz, eMHz, gpuMHz, gpuLoad, gpuTemp, fan, charge, battW, mem, swap, diskR, diskW, netRx, netTx }

struct Sample { let t: Double; var v: [Float] }     // v indexed by Metric, NaN = not read

enum HistRange: Int, CaseIterable, Identifiable {
    case m2 = 120, m15 = 900, h1 = 3600, h6 = 21600
    var id: Int { rawValue }
    var label: String { switch self { case .m2: "2 min"; case .m15: "15 min"; case .h1: "1 h"; case .h6: "6 h" } }
}

struct History {
    private(set) var samples: [Sample] = []
    static let maxAge = 21600.0
    mutating func add(_ s: Sample) {
        samples.append(s)
        if samples.count % 256 == 0, let i = samples.firstIndex(where: { $0.t > s.t - Self.maxAge }), i > 0 { samples.removeFirst(i) }
    }
    /// Bucket means, split into runs so a sleep or a missing reading leaves a gap instead of a drawn line.
    func runs(_ m: Metric, range: Double, now: Double, buckets: Int = 240) -> [[(t: Double, v: Double)]] {
        let w = range / Double(buckets), maxGap = max(3 * w, 75)
        var out: [[(t: Double, v: Double)]] = [], run: [(t: Double, v: Double)] = []
        var b = Int.min, sum = 0.0, tsum = 0.0, n = 0.0
        func flush() {
            guard n > 0 else { return }
            let p = (t: tsum / n, v: sum / n)
            if let l = run.last, p.t - l.t > maxGap { out.append(run); run = [] }
            run.append(p); sum = 0; tsum = 0; n = 0
        }
        // samples are in time order: find the first one in range by binary search
        var lo = 0, hi = samples.count
        while lo < hi { let mid = (lo + hi) / 2; if samples[mid].t < now - range { lo = mid + 1 } else { hi = mid } }
        for s in samples[lo...] {
            let x = Double(s.v[m.rawValue])
            if x.isNaN { continue }
            let k = Int(s.t / w)
            if k != b { flush(); b = k }
            sum += x; tsum += s.t; n += 1
        }
        flush()
        if !run.isEmpty { out.append(run) }
        return out
    }
}

struct NetIf: Identifiable { let id: String; let rx: UInt64, tx: UInt64; let up: Bool }

// MARK: - store

/// One place that samples and publishes. `push` is called by the app's timer; pages only read.
final class Store: ObservableObject {
    @Published var snap = Snapshot()
    @Published var bat = BatteryInfo()
    @Published var gpu = GpuStats()
    @Published var fan: FanInfo? = nil
    @Published var fanRaw = ""
    @Published var mem: cm_mem? = nil
    @Published var disk: (free: UInt64, total: UInt64)? = nil
    @Published var nets: [NetIf] = []
    @Published var procs: [ProcRow] = []
    @Published var drivers: [DriverRow]? = nil
    @Published var sleep: SleepInfo? = nil
    @Published var range = HistRange(rawValue: UserDefaults.standard.integer(forKey: "historyRange")) ?? .m15 {
        didSet { UserDefaults.standard.set(range.rawValue, forKey: "historyRange") }
    }
    private(set) var history = History()
    private(set) var latest = [Float](repeating: .nan, count: Metric.allCases.count)
    private var io: (t: Double, rd: UInt64, wr: UInt64, rx: UInt64, tx: UInt64)? = nil
    private let procReader = ProcReader()
    private var procBusy = false

    func last(_ m: Metric) -> Double? { let v = latest[m.rawValue]; return v.isNaN ? nil : Double(v) }

    /// `full` also reads battery, GPU, fan, memory, disk and network. Hidden, that happens only every few ticks.
    func push(_ s: Snapshot, full: Bool, publish: Bool) {
        let now = Date().timeIntervalSince1970
        var v = [Float](repeating: .nan, count: Metric.allCases.count)
        func set(_ m: Metric, _ x: Double?) { if let x { v[m.rawValue] = Float(x) } }
        set(.cpu, s.totalUtil); set(.power, s.pkgW); set(.temp, s.tempPkg)
        set(.pMHz, s.clusters.first { $0.id == 0 }?.avgMHz); set(.eMHz, s.clusters.first { $0.id == 1 }?.avgMHz)
        if full {
            let b = readBattery(), g = readGpuStats()
            if b.present { set(.charge, Double(b.percent)); set(.battW, b.watts) }
            set(.gpuLoad, g.load); set(.gpuTemp, g.tempC)
            if let gt = sysStr("debug.xegfx_gt", cap: 512), let r = gt.range(of: "act ") {
                set(.gpuMHz, Double(gt[r.upperBound...].prefix { $0.isNumber }))
            }
            let raw = sysStr("debug.hpfan.status", cap: 4096), f = raw.map(FanInfo.parse)
            set(.fan, f?.rpm.map(Double.init))
            var m = cm_mem(), haveMem = false
            if cm_mem_now(&m) == 0 { haveMem = true; set(.mem, Double(m.app + m.wired + m.compressed) / Double(m.total) * 100); set(.swap, Double(m.swapUsed)) }
            var ifs = [cm_if](repeating: cm_if(), count: 32), rd: UInt64 = 0, wr: UInt64 = 0
            let n = Int(cm_net_list(&ifs, 32))
            let list = ifs.prefix(n).map { i -> NetIf in
                var i = i
                let name = withUnsafeBytes(of: &i.name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                return NetIf(id: name, rx: i.rx, tx: i.tx, up: i.up != 0)
            }
            let diskOK = cm_disk_bytes(&rd, &wr) == 0
            // Only en* is summed: a VPN's utun traffic also crosses en*, so adding it would count it twice.
            let rx = list.filter { $0.id.hasPrefix("en") }.reduce(0) { $0 &+ $1.rx }, tx = list.filter { $0.id.hasPrefix("en") }.reduce(0) { $0 &+ $1.tx }
            if let o = io, now > o.t, now - o.t < 75 {
                let dt = now - o.t
                if diskOK, rd >= o.rd, wr >= o.wr { set(.diskR, Double(rd - o.rd) / dt); set(.diskW, Double(wr - o.wr) / dt) }
                if n > 0, rx >= o.rx, tx >= o.tx { set(.netRx, Double(rx - o.rx) / dt); set(.netTx, Double(tx - o.tx) / dt) }
            }
            io = (now, rd, wr, rx, tx)
            latest = v
            if publish {
                bat = b; gpu = g; fan = f; fanRaw = raw ?? ""; mem = haveMem ? m : nil; nets = list
            }
        } else {
            for i in v.indices where !v[i].isNaN { latest[i] = v[i] }
        }
        history.add(Sample(t: now, v: v))
        if publish { snap = s }
    }

    func readDisk() {
        let u = URL(fileURLWithPath: "/System/Volumes/Data")
        guard let r = try? u.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let t = r.volumeTotalCapacity, let f = r.volumeAvailableCapacity else { disk = nil; return }
        disk = (UInt64(f), UInt64(t))
    }
    func readProcs() {
        guard !procBusy else { return }
        procBusy = true
        DispatchQueue.global(qos: .utility).async { [self] in
            let r = procReader.read()
            DispatchQueue.main.async { self.procs = r; self.procBusy = false }
        }
    }
    func readSystem() {
        DispatchQueue.global(qos: .utility).async {
            let d = readDrivers(), s = readSleep()
            DispatchQueue.main.async { self.drivers = d; self.sleep = s }
        }
    }
    /// synthetic history for tests only
    func testAdd(_ s: Sample) { history.add(s) }
}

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
    var cycles: Int? = nil
    var healthPct: Int? = nil     // max / design capacity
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
    b.cycles = i("CycleCount")
    let tl = b.charging ? i("AvgTimeToFull") : i("AvgTimeToEmpty")
    if let tl, tl > 0, tl < 24 * 60 { b.minutesLeft = tl }   // the gauge reports days-long values at trickle current

    if let ad = d["AdapterDetails"] as? [String: Any], let w = (ad["Watts"] as? NSNumber)?.intValue, w > 0 { b.adapterW = w }
    return b
}
