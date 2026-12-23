// control.swift - everything that changes the machine, plus Settings. Changes go through PerfModel (the privileged
// helper) or CameraModel. Nothing here runs without a click, and Low Power Mode is only changed by its own switches.
import AppKit
import SwiftUI

// MARK: - shared control cards

struct QuickControls: View {
    @ObservedObject var perf: PerfModel
    var body: some View {
        let which = perf.live.onAC ? "ac" : "dc", p = perf.profile(which), old = perf.lastCustom(which)
        Card(title: perf.live.onAC ? "AC profile" : "Battery profile") {
            Tabs(label: "Preset", options: [("max", "Max"), ("balanced", "Balanced"), ("saver", "Saver"), ("custom", "Custom")], selection: Binding(
                get: { perf.helperOK ? p.preset : "" },
                set: { n in
                    guard n != p.preset else { return }
                    if n != "custom" { perf.request(which, .preset(n, gpuMax: perf.gpuMax, gpuMinHW: perf.gpuMinHW)) }
                    else if let old { perf.request(which, old) } else { gOpenPerf() }
                }), fill: true).disabled(!perf.helperOK)
            Note(perf.helperOK ? Self.describe(p) : "Profile unavailable. " + perf.helperNote)
            Rule()
            HelperSwitch(ok: perf.helperOK, title: "Auto profile", detail: "Applies the AC or battery profile on plug, unplug and wake", isOn: Binding(get: { perf.control }, set: { perf.setControl($0) }))
            HelperSwitch(ok: perf.helperOK, title: "GPU clamp fix", detail: "Frees the GPU when it sticks at 100 MHz", isOn: Binding(get: { perf.autoclamp }, set: { perf.setAutoclamp($0) }))
            LowPowerSwitches(perf: perf)
        }
    }
    static func describe(_ p: PerfProfile) -> String {
        "PL1 \(watts(p.pl1)), PL2 \(watts(p.pl2)), GPU minimum \(p.gpuMin > 0 ? "\(p.gpuMin) MHz" : "not set"), EPP request \(p.epp < 0 ? "none" : String(p.epp))" + (p.bdprochot == 0 ? ", BD PROCHOT off" : "") + "."
    }
}

/// A switch whose state only the helper knows. Without the helper it says so instead of drawing a guess.
struct HelperSwitch: View {
    let ok: Bool, title: String, detail: String
    @Binding var isOn: Bool
    var body: some View { if ok { SwitchRow(title: title, detail: detail, isOn: $isOn) } else { Row(title, "unavailable") } }
}

struct LowPowerSwitches: View {
    @ObservedObject var perf: PerfModel
    var body: some View {
        let L = perf.live
        if L.lpmAC == nil { Row("Low Power Mode on AC", "unavailable") } else {
            SwitchRow(title: "Low Power Mode on AC", isOn: Binding(get: { L.lpmAC == 1 }, set: { perf.setLPM(scope: "ac", on: $0) })).disabled(!perf.helperOK)
        }
        if L.lpmBatt == nil { Row("Low Power Mode on battery", "unavailable") } else {
            SwitchRow(title: "Low Power Mode on battery", isOn: Binding(get: { L.lpmBatt == 1 }, set: { perf.setLPM(scope: "battery", on: $0) })).disabled(!perf.helperOK)
        }
    }
}
struct LowPowerCard: View {
    @ObservedObject var perf: PerfModel
    var body: some View {
        Card(title: "Low Power Mode", note: "Only these switches change it. No profile, preset or unplug turns it on.") {
            LowPowerSwitches(perf: perf)
            Row("Now", perf.live.lpmNow.map { $0 == 1 ? "on" : "off" } ?? "unavailable")
        }
    }
}
struct ClampCard: View {
    @ObservedObject var perf: PerfModel
    var body: some View {
        let L = perf.live
        Card(title: "100 MHz clamp") {
            Row("State", !L.gt.ok ? "unavailable" : L.gpuClampSuspect ? "probably clamped, running at \(L.gt.act) MHz" : "not clamped", bad: L.gpuClampSuspect)
            HelperSwitch(ok: perf.helperOK, title: "GPU clamp fix", detail: "Clears it automatically through HPECWake", isOn: Binding(get: { perf.autoclamp }, set: { perf.setAutoclamp($0) }))
            Button("Clear GPU clamp now") { perf.clearClamp() }.buttonStyle(AppButton()).disabled(!perf.helperOK)
        }
    }
}

// MARK: - performance

extension PerfModel {
    var helperNote: String { message.isEmpty ? "Waiting for the privileged helper." : message }
    var gpuMax: Int { live.gt.max > 0 ? live.gt.max : 2250 }
    var gpuMinHW: Int { live.gt.rpn > 0 ? live.gt.rpn : 100 }
}

struct Field<Content: View>: View {
    let title: String
    var detail: String? = nil
    var warn = false
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: Tok.s1) {
            HStack(spacing: Tok.s3) {
                Text(title).font(Tok.bodyMedium)
                Spacer(minLength: Tok.s2)
                content
            }
            .frame(minHeight: 28)
            if let detail {
                Text(verbatim: detail).font(Tok.small).foregroundStyle(warn ? Tok.foreground : Tok.mutedForeground).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ProfileEditor: View {
    @ObservedObject var model: PerfModel
    let which: String           // "ac" | "dc"
    @State var p: PerfProfile
    @State private var confirmBD = false
    @State private var dirty: Bool

    init(model: PerfModel, which: String) {
        self.model = model; self.which = which
        _p = State(initialValue: model.drafts[which] ?? model.profile(which))
        _dirty = State(initialValue: model.drafts[which] != nil)
    }

    var body: some View {
        let L = model.live, gpuMax = model.gpuMax, gpuMinHW = model.gpuMinHW
        VStack(alignment: .leading, spacing: Tok.s4) {
            Tabs(label: "Preset", options: [("max", "Max Performance"), ("balanced", "Balanced"), ("saver", "Battery Saver"), ("custom", "Custom")], selection: Binding(get: { p.preset }, set: { name in
                if name == "custom" { p.preset = "custom" } else { p = PerfProfile.preset(name, gpuMax: gpuMax, gpuMinHW: gpuMinHW) }
                dirty = true
            }), fill: true)
            Field(title: "CPU EPP request", detail: eppNote(L.hwp), warn: L.hwp.eppInEffect == false) {
                if p.epp >= 0 {
                    Slider(value: Binding(get: { Double(p.epp) }, set: { p.epp = Int($0); custom() }), in: 0...255).frame(minWidth: 80, maxWidth: 220).accessibilityLabel("CPU EPP request")
                    Text(verbatim: "\(p.epp), \(eppName(p.epp))").font(Tok.small.monospacedDigit()).frame(width: 116, alignment: .trailing)
                } else { Text("macOS default").font(Tok.small).foregroundStyle(Tok.mutedForeground) }
                Toggle("Set EPP", isOn: Binding(get: { p.epp >= 0 }, set: { p.epp = $0 ? 0 : -1; custom() })).toggleStyle(AppSwitch(bare: true))
            }
            Rule()
            Field(title: "Sustained power, PL1") { NumInput(label: "PL1", unit: "W", value: edit($p.pl1), range: 5...1024) }
            Field(title: "Burst power, PL2", detail: "5 to 1024 W. 1024 means unlimited.") { NumInput(label: "PL2", unit: "W", value: edit($p.pl2), range: 5...1024) }
            optional("PL3", $p.pl3, 40...200, off: true)
            if which == "ac" { optional("PL4, peak power", $p.pl4, 40...127, off: false) } else {
                Field(title: "PL4, peak power") {
                    Text(verbatim: L.dcPl4Target > 0 ? "\(L.dcPl4Target) W, set by the driver to protect the battery" : "off (dc_pl4)").font(Tok.small).foregroundStyle(Tok.mutedForeground)
                }
            }
            Rule()
            SwitchRow(title: "Full turbo range on every core", detail: turboNote(L.hwp), isOn: Binding(get: { p.turbo == 1 }, set: { p.turbo = $0 ? 1 : 0; custom() }))
            Field(title: "GPU minimum clock", detail: "The GPU still boosts to its maximum of \(gpuMax) MHz. The driver has no switch for the maximum.") {
                if p.gpuMin > 0 {
                    Slider(value: Binding(get: { Double(min(max(p.gpuMin, gpuMinHW), gpuMax)) }, set: { p.gpuMin = Int($0 / 50) * 50; custom() }),
                           in: Double(gpuMinHW)...Double(max(gpuMax, gpuMinHW + 50))).frame(minWidth: 80, maxWidth: 220).accessibilityLabel("GPU minimum clock")
                    Text(verbatim: "\(p.gpuMin) MHz").font(Tok.small.monospacedDigit()).frame(width: 64, alignment: .trailing)
                } else { Text("not set").font(Tok.small).foregroundStyle(Tok.mutedForeground) }
                Toggle("Set GPU minimum", isOn: Binding(get: { p.gpuMin > 0 }, set: { p.gpuMin = $0 ? min(1800, gpuMax) : 0; custom() })).toggleStyle(AppSwitch(bare: true))
            }
            SwitchRow(title: "Disable BD PROCHOT", detail: L.hwpfixVersion < 120
                        ? "PL3, PL4 and BD PROCHOT need ThinkBookHWPFix 1.2.0 or later (\(L.hwpfixVersion == 0 ? "not loaded" : "loaded: \(L.hwpfixVersion)")), so they are skipped."
                        : "Expert setting. The CPU ignores slow-down requests from the embedded controller and voltage regulator.",
                      isOn: Binding(get: { p.bdprochot == 0 }, set: { on in if on { confirmBD = true } else { p.bdprochot = 1; custom() } })).disabled(L.hwpfixVersion < 120)
            HStack(spacing: Tok.s2) {
                Button("Save \(which == "ac" ? "AC" : "battery") profile") { model.save(which, p); dirty = false }
                    .buttonStyle(AppButton(kind: .primary)).keyboardShortcut(.defaultAction).disabled(!model.helperOK)
                Button("Revert") { p = model.profile(which); dirty = false }.buttonStyle(AppButton()).disabled(!dirty)
                if dirty { Text("Not saved yet").font(Tok.small).foregroundStyle(Tok.mutedForeground) }
            }
        }
        .onChange(of: p) { if dirty { model.drafts[which] = p } }
        .onChange(of: dirty) { model.drafts[which] = dirty ? p : nil }
        .onReceive(model.$ac) { if which == "ac" && !dirty { p = $0 } }
        .onReceive(model.$dc) { if which == "dc" && !dirty { p = $0 } }
        .alert("Disable BD PROCHOT?", isPresented: $confirmBD) {
            Button("Disable (I understand)", role: .destructive) { p.bdprochot = 0; custom() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(verbatim: bdWarning(L.bdLimit)) }
    }

    func custom() { dirty = true; if p.preset != "custom" { p.preset = "custom" } }
    func edit(_ b: Binding<Int>) -> Binding<Int> { Binding(get: { b.wrappedValue }, set: { b.wrappedValue = $0; custom() }) }
    func eppName(_ v: Int) -> String {
        switch v { case 0..<32: return "performance"; case 32..<112: return "balance perf"; case 112..<160: return "balanced"
        case 160..<224: return "balance power"; default: return "power save" }
    }
    func optional(_ t: String, _ b: Binding<Int>, _ r: ClosedRange<Int>, off: Bool) -> some View {
        Field(title: t, detail: "\(r.lowerBound) to \(r.upperBound) W when set.") {
            if b.wrappedValue > 0 { NumInput(label: t, unit: "W", value: edit(b), range: r) }
            Tabs(label: t, options: [(-1, "Leave alone")] + (off ? [(0, "Off")] : []) + [(1, "Set")], selection: Binding(
                get: { b.wrappedValue < 0 ? -1 : b.wrappedValue == 0 ? 0 : 1 },
                set: { m in b.wrappedValue = m < 1 ? m : b.wrappedValue > 0 ? b.wrappedValue : (r.lowerBound + r.upperBound) / 2; custom() }))
        }
    }
}

func bdWarning(_ limit: Int) -> String {
    "The CPU will ignore PROCHOT requests from the embedded controller and the voltage regulator, e.g. battery or VR over-current protection. The CPU's own TjMax thermal throttling and critical-temperature shutdown still work. On battery this can cause sudden shutdowns. It is re-enabled automatically at \(limit) °C, when the helper stops, and when you hand control back."
}
/// what the EPP setting really does right now
func eppNote(_ h: HwpEffect) -> String {
    let scale = "0 is fastest, 255 saves the most power."
    guard let r = h.requested else { return "The EPP request and the value in use are unavailable. " + scale }
    if h.effective.isEmpty { return "The value the CPU really uses is unavailable. " + scale }
    if r < 0 { return "No request is active. The CPU uses \(h.effectiveText). " + scale }
    return h.eppInEffect == true ? "In effect: every core uses \(r). " + scale
        : "Not in effect. The active request is \(r), but the cores follow the package-wide value and use \(h.effectiveText). " + scale
}
func turboNote(_ h: HwpEffect) -> String {
    switch h.turboMatters {
    case .some(false): return "No effect right now, on or off: the cores follow the package-wide maximum" + (h.pkgMax == 255 ? ", which is already full." : ".")
    case .some(true): return "Raises each core's own maximum to its highest clock."
    case nil: return "Whether this has any effect cannot be read right now."
    }
}

struct PerformancePage: View {
    @ObservedObject var model: PerfModel
    @State private var tab = ""
    @State private var showHW: Bool
    init(model: PerfModel, expanded: Bool = false) { self.model = model; _showHW = State(initialValue: expanded) }
    var body: some View {
        let L = model.live, sel = tab.isEmpty ? (L.onAC ? "ac" : "dc") : tab
        Split {
            Card(title: "Requested and in use") {
                Grid(alignment: .trailing, horizontalSpacing: Tok.s4, verticalSpacing: Tok.s2) {
                    GridRow { Text("Setting").gridColumnAlignment(.leading); Text("Profile"); Text("In use") }.font(Tok.small).foregroundStyle(Tok.mutedForeground)
                    Rule()
                    let p = model.activeProfile, ok = model.helperOK
                    cmp("CPU EPP", ok ? (p.epp < 0 ? "default" : "\(p.epp)") : "unavailable", L.hwp.effectiveText)
                    cmp("PL1", ok ? watts(p.pl1) : "unavailable", L.haveStatus ? watts(L.effectivePl1) : "unavailable")
                    cmp("PL2", ok ? watts(p.pl2) : "unavailable", L.haveStatus ? watts(L.effectivePl2) : "unavailable")
                    cmp("PL3", ok ? (p.pl3 < 0 ? "leave alone" : watts(p.pl3)) : "unavailable", L.haveTS ? (L.pl3En ? "\(L.pl3W) W" : "off") : "unavailable")
                    cmp("PL4", ok ? (!L.onAC || p.pl4 < 0 ? "leave alone" : watts(p.pl4)) : "unavailable", L.pl4W > 0 ? "\(L.pl4W) W" : "unavailable")
                    cmp("GPU minimum", ok ? (p.gpuMin > 0 ? "\(p.gpuMin) MHz" : "not set") : "unavailable", mhz(L.gt.min))
                    cmp("BD PROCHOT", ok ? (p.bdprochot == 1 ? "on" : "off") : "unavailable", L.bdProchot.map { $0 == 1 ? "on" : "off" } ?? "unavailable")
                }
                .font(Tok.body.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
                if L.hwp.eppInEffect == false { Note("The EPP setting is not in effect. The cores follow the package-wide value, which macOS sets.") }
                if model.bdTripped || L.bdTrips > 0 {
                    Note("The temperature guard turned BD PROCHOT back on \(L.bdTrips) time\(L.bdTrips == 1 ? "" : "s") since boot, at \(L.bdLimit) °C or more." + (model.bdTripped ? " It stays on until you apply the profile again." : ""))
                }
            }
        } b: {
            Card(title: "Who is in charge") {
                HelperSwitch(ok: model.helperOK, title: "Auto profile", detail: "HP applies the profile on plug, unplug and wake. Off hands control to xegfx-hp-tune.sh.", isOn: Binding(get: { model.control }, set: { model.setControl($0) }))
                Button("Apply now") { model.applyNow() }.buttonStyle(AppButton()).disabled(!model.helperOK || !model.control)
                if !model.lastApply.isEmpty { Note("Last helper report: " + model.lastApply).textSelection(.enabled) }
            }
            ClampCard(perf: model)
        }
        Card(title: "Profiles", trailing: {
            Tabs(label: "Power source", options: [("ac", "AC power"), ("dc", "Battery")], selection: Binding(get: { sel }, set: { tab = $0 }))
        }) {
            if !model.helperOK { Note("The saved profiles cannot be read. " + model.helperNote) } else {
                if sel == (L.onAC ? "ac" : "dc") { Note("This is the active profile. Saving applies it at once.") } else { Note("Saved for later. It applies when you \(sel == "ac" ? "plug in" : "unplug").") }
                ProfileEditor(model: model, which: sel).id(sel)
            }
        }
        LowPowerCard(perf: model)
        Card(title: "Hardware registers", trailing: { Button(showHW ? "Hide" : "Show") { showHW.toggle() }.buttonStyle(AppButton(compact: true)) }) {
            Note("The CPU's own protection (throttling at \(L.haveStatus ? "\(L.tjmax) °C" : "its temperature limit"), its PROCHOT, and the critical-temperature shutdown) cannot be turned off, and this app does not try.")
            if showHW { HardwareRows(L: L) }
        }
    }
    @ViewBuilder func cmp(_ k: String, _ want: String, _ now: String) -> some View {
        GridRow { Text(k).foregroundStyle(Tok.mutedForeground); Text(verbatim: want); Text(verbatim: now).fontWeight(.medium) }
    }
}

/// every raw figure the 2.1 Performance window showed
struct HardwareRows: View {
    let L: PerfLive
    var body: some View {
        let on = { (e: Bool, w: Int) in e ? "\(w) W" : "off" }, st = L.haveStatus
        let na = "unavailable"
        VStack(spacing: Tok.s2) {
            Group {
                Row("Throttling now", L.throttleSummary, bad: L.prochotNow || L.thermalNow)
                Row("Limit reasons now (64F)", st ? L.limitText(L.perfLimit, log: false) : na)
                Row("Limit reasons since boot (64F)", st ? L.limitText(L.perfLimit, log: true) : na)
                Row("Package thermal status (1B1)", st ? String(format: "0x%llx%@%@%@%@", L.pkgTherm, L.pkgTherm & 1 != 0 ? " THERMAL" : "", L.pkgTherm & 4 != 0 ? " PROCHOT" : "",
                                                              L.pkgTherm & 8 != 0 ? " prochot-log" : "", L.pkgTherm & 0x800 != 0 ? " PL-log" : "") : na)
                Row("Core thermal status (19C)", L.coreTherm.map { String(format: "0x%llx%@%@", $0, $0 & 1 != 0 ? " THERMAL" : "", $0 & 4 != 0 ? " PROCHOT" : "") } ?? na)
                Row("BD PROCHOT (1FC bit 0)", L.bdProchot.map { $0 == 1 ? "on" : "off" } ?? na)
            }
            Rule()
            Group {
                Row("EPP request (epp_override)", L.eppOverride.map { $0 < 0 ? "-1, macOS default" : "\($0)" } ?? na)
                Row("EPP written per core", L.coreEpps.isEmpty ? na : L.coreEpps.map(String.init).joined(separator: ", "))
                Row("Package-wide EPP and maximum", L.hwp.pkgEpp.map { "\($0) and \(L.hwp.pkgMax.map(String.init) ?? na)" } ?? na)
                Row("EPP in use", L.hwp.effectiveText)
                Row("Full turbo request (max_floor)", L.maxFloor.map { $0 == 1 ? "on" : "off" } ?? na)
            }
            Rule()
            Group {
                Row("PL1, MSR and MMIO", st ? "\(on(L.msrPl1En, L.msrPl1)) and \(on(L.mmioPl1En, L.mmioPl1)), tau \(L.mmioTauMs / 1000) s" : na)
                Row("PL2, MSR and MMIO", st ? "\(on(L.msrPl2En, L.msrPl2))\(L.msrPl2En ? "" : " (not writable)") and \(on(L.mmioPl2En, L.mmioPl2))" : na)
                Row("Power-limit locks, MSR 610 and MMIO 59A0", st ? "\(L.msrLock ? "locked" : "unlocked") and \(L.mmioLock ? "locked" : "unlocked")" : na)
                Row("PL3 (615)", L.haveTS ? (L.pl3En ? "\(L.pl3W) W" : "off") + (L.pl3Lock ? ", locked" : "") : na)
                Row("PL4 (601), firmware maximum 127 W", L.pl4W > 0 ? "\(L.pl4W) W\(L.pl4Lock ? ", locked" : "")" : na)
                Row("Platform limit PSys (65C), not changed here", st ? on(L.psysEn, L.psysPl1) : na)
            }
            Rule()
            Row("GPU clock, actual and requested", L.gt.ok ? "\(L.gt.act) and \(L.gt.req) MHz, SLPC \(L.gt.slpc)" : na)
            Row("GPU minimum, maximum, RPn", L.gt.ok ? "\(L.gt.min), \(L.gt.max), \(L.gt.rpn) MHz" : na)
            Row("Kernel low-power flag (XCPM)", L.xcpmLpm.map(String.init) ?? na)
        }
    }
}

// MARK: - camera

struct CameraPage: View {
    @ObservedObject var m: CameraModel
    private func f(_ v: Double, _ d: Int = 2) -> String { String(format: "%.\(d)f", v) }
    private func slider(_ t: String, _ v: Binding<Double>, _ r: ClosedRange<Double>, _ d: Int = 2) -> some View {
        HStack(spacing: Tok.s3) {
            Text(t).font(Tok.body).frame(width: 80, alignment: .leading)
            Slider(value: v, in: r).frame(minWidth: 100).accessibilityLabel(t)
            Text(f(v.wrappedValue, d)).font(Tok.small.monospacedDigit()).frame(width: 44, alignment: .trailing)
        }
    }
    var body: some View {
        Card(title: "HP 5MP HD virtual camera", note: "Changes apply at once in any app that uses “HP 5MP HD”. Meet and Zoom compress the video again, so judge the picture in Photo Booth first.") {
            Row("State", m.status)
            if !m.connected { Note("The settings appear here when the camera engine answers.") }
        }
        if m.connected {
            Split {
                Card(title: "Sharpening") {
                    HStack(spacing: Tok.s2) {
                        Button("Off") { m.sharp = 0; m.send("sharp", "0") }
                        Button("Mild") { m.sharp = 0.3; m.radius = 1.2; m.send("sharp", "0.30"); m.send("radius", "1.20") }
                        Button("Strong") { m.sharp = 0.6; m.radius = 1.2; m.send("sharp", "0.60"); m.send("radius", "1.20") }
                        Button("Video call") { m.sharp = 1.2; m.radius = 2.0; m.send("sharp", "1.20"); m.send("radius", "2.00") }
                    }.buttonStyle(AppButton(compact: true))
                    slider("Amount", Binding(get: { m.sharp }, set: { m.sharp = $0; m.send("sharp", f($0)) }), 0...2)
                    slider("Radius (px)", Binding(get: { m.radius }, set: { m.radius = $0; m.send("radius", f($0)) }), 0.5...3)
                    Note("A radius of 1.0 to 1.5 sharpens hair and text. 2 to 3 is bolder and easier to see on a call. Too much gives white halos.")
                }
            } b: {
                Card(title: "Noise reduction") {
                    SwitchRow(title: "Reduce noise", detail: "For dark rooms", isOn: Binding(get: { m.nr }, set: { m.nr = $0; m.send("nr", $0 ? "1" : "0") }))
                    slider("Strength", Binding(get: { m.nrLevel }, set: { m.nrLevel = $0; m.send("nrlevel", f($0, 3)) }), 0...0.05, 3).disabled(!m.nr)
                }
            }
            Card(title: "Output size", note: "For apps without a resolution menu, such as Meet, FaceTime and Photo Booth. 4K is upscaled from the native 1440p picture: no extra detail, more CPU and GPU work.") {
                Tabs(label: "Output size", options: [(-1, "Auto"), (0, "1080p"), (1, "1440p (native)"), (2, "4K (upscaled)")], selection: Binding(get: { m.res }, set: { m.res = $0; m.send("res", String($0)) }), fill: true)
            }
            Card(title: "Scaling and power") {
                SwitchRow(title: "Lanczos scaler", detail: "Sharper. Off uses bilinear, which needs less power.", isOn: Binding(get: { m.lanczos }, set: { m.lanczos = $0; m.send("lanczos", $0 ? "1" : "0") }))
                SwitchRow(title: "Bilinear scaler on battery", isOn: Binding(get: { m.batBilinear }, set: { m.batBilinear = $0; m.send("batbilinear", $0 ? "1" : "0") }))
                Field(title: "Renderer") {
                    Tabs(label: "Renderer", options: [("gpu", "GPU (Core Image)"), ("cpu", "CPU (software)")], selection: Binding(get: { m.renderer }, set: { m.renderer = $0; m.send("renderer", $0) }))
                }
            }
        }
    }
}

// MARK: - settings

func applyAppearance() {
    let v = UserDefaults.standard.integer(forKey: "appearance")
    NSApp.appearance = v == 1 ? NSAppearance(named: .aqua) : v == 2 ? NSAppearance(named: .darkAqua) : nil
}

struct SettingsPage: View {
    @ObservedObject var model: Model
    @ObservedObject var alerts: AlertCenter
    @AppStorage("appearance") private var look = 0
    var body: some View {
        Card(title: "Menu bar and window") {
            Field(title: "Menu bar shows") { Tabs(label: "Menu bar shows", options: Model.titleModes, selection: $model.titleMode) }
            Field(title: "Appearance") { Tabs(label: "Appearance", options: [(0, "System"), (1, "Light"), (2, "Dark")], selection: Binding(get: { look }, set: { look = $0; applyAppearance() })) }
            SwitchRow(title: "Launch at login", detail: "Starts in the menu bar without opening the window", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
            if !model.loginMessage.isEmpty { Note(model.loginMessage) }
        }
        Card(title: "Alerts", note: "All off until you turn one on. An alert only sends a notification; it never changes a setting. Nothing is checked while the display sleeps.") {
            if !alerts.status.isEmpty { Banner(kind: .error, text: alerts.status) }
            ForEach(AlertKind.allCases) { k in
                Field(title: k.title, detail: k.detail) {
                    if let l = k.limit {
                        Stepper(value: Binding(get: { alerts.limit(k) }, set: { alerts.setLimit(k, $0) }), in: l.range, step: l.step) {
                            Text(verbatim: "\(alerts.limit(k))" + (l.unit == "%" ? "%" : " " + l.unit)).font(Tok.small.monospacedDigit()).frame(width: 48, alignment: .trailing)
                        }
                        .accessibilityLabel("\(k.title) limit").disabled(!alerts.enabled(k))
                    }
                    Toggle(k.title, isOn: Binding(get: { alerts.enabled(k) }, set: { alerts.setEnabled(k, $0) })).toggleStyle(AppSwitch(bare: true))
                }
            }
        }
    }
}
