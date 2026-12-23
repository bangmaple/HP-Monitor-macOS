// Unit checks for the pure logic. Built with every app source except main.swift; opens no window, talks to no helper.
import Foundation

var failed = 0, passed = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { passed += 1 } else { failed += 1; print("FAIL line \(line): \(what)") }
}

// EPP: requested against effective
func status(_ cores: String, pkg: String = "HWP_PKG=0x3000ff04(min=4,max=255,des=0,epp=0x30) MSR_610=0x0") -> String {
    "v1.2.3-hp hooked=1 epp_ovr=0 max_floor=1\n\(pkg)\n\(cores)\n"
}
func core(_ n: Int, epp: String = "0x00", pkg: Int = 1, v: String? = nil) -> String {
    "CPU0\(n)[P  apic=00]: cap(hi=82,g=32,e=26,lo=1,r100=51) req(min=4,max=255,des=51,epp=\(epp),pkg=\(pkg)\(v.map { ",v=\($0)" } ?? "")) age=1ms"
}
let h123 = HwpEffect.parse(status([core(0), core(1)].joined(separator: "\n")))
check(h123.requested == 0 && h123.effective == [48], "1.2.3 cores use the package EPP")
check(h123.eppInEffect == false, "1.2.3 request is not in effect")
check(h123.turboMatters == false && h123.pkgMax == 255, "1.2.3 per-core maximum is ignored")
let h124off = HwpEffect.parse(status([core(0, v: "00"), core(1, v: "00")].joined(separator: "\n")))
check(h124off.effective == [48] && h124off.eppInEffect == false, "1.2.4 with the switch off is not in effect")
let h124on = HwpEffect.parse(status([core(0, v: "02"), core(1, v: "02")].joined(separator: "\n")))
check(h124on.effective == [0] && h124on.eppInEffect == true, "EPP_Valid makes the request effective")
check(h124on.turboMatters == false, "EPP_Valid does not enable the per-core maximum")
let mixed = HwpEffect.parse(status([core(0, v: "02"), core(1, v: "00")].joined(separator: "\n")))
check(mixed.effective == [0, 48] && mixed.eppInEffect == false, "mixed cores are not in effect")
check(HwpEffect.parse(status(core(0), pkg: "nothing")).effectiveText == "unavailable", "no package value means unavailable")
check(HwpEffect.parse(status(core(0) + "\nCPU01[P]: req(garbled)")).effective.isEmpty, "one unreadable core means unavailable")
check(HwpEffect.parse("").eppInEffect == nil, "empty status gives no verdict")

// fan
let fan = FanInfo.parse("SMCHPSensors fan 1.2.2 | mode 1 monitor | target EC auto 0% | FTGC 0x51 (target 3034 rpm) FRDC 0x50 = 3072 rpm, GFSD 67% | max 0x36 = 4551 rpm (GFSD estimate) | fault: none | table 0 (AFAN 0x00)")
check(fan.rpm == 3072 && fan.targetRpm == 3034 && fan.maxRpm == 4551, "fan speeds \(fan)")
check(fan.mode == "monitor" && fan.fault == "none" && fan.table == 0 && fan.driver == "SMCHPSensors 1.2.2", "fan text")
check(FanInfo.parse("").rpm == nil, "missing fan reading stays nil")

// processes
check(ProcReader.seconds("55:21.50") == 3321.5, "mm:ss.cc")
check(ProcReader.seconds("1:02:03.00") == 3723, "h:mm:ss")

// history: means, gaps, missing values
func sample(_ t: Double, _ cpu: Float) -> Sample {
    var v = [Float](repeating: .nan, count: Metric.allCases.count); v[Metric.cpu.rawValue] = cpu
    return Sample(t: t, v: v)
}
var hist = History()
for t in 0..<60 { hist.add(sample(10_000 + Double(t), 10)) }
for t in 0..<60 { hist.add(sample(10_300 + Double(t), 30)) }
let runs = hist.runs(.cpu, range: 900, now: 10_360)
check(runs.count == 2, "a 240 s gap splits the line, got \(runs.count)")
check(runs.first?.allSatisfy { $0.v == 10 } == true && runs.last?.allSatisfy { $0.v == 30 } == true, "means stay on their side of the gap")
check(hist.runs(.fan, range: 900, now: 10_360).isEmpty, "a value never read draws nothing")
check(hist.runs(.cpu, range: 120, now: 10_360).count == 1, "range cuts older samples")
var long = History()
for i in 0..<8192 { long.add(sample(Double(i) * 10, 1)) }
check(long.samples.count < 2160 + 257, "history stays within 6 hours, has \(long.samples.count)")

// alerts
var eng = AlertEngine()
let hot = AlertInput(tempC: 101, batteryPct: 80, onBattery: false, pressure: 1, fanRpm: 3000)
let cool = AlertInput(tempC: 60, batteryPct: 80, onBattery: false, pressure: 1, fanRpm: 3000)
func step(_ i: AlertInput, _ t: Double, on: Bool = true) -> [AlertKind] {
    eng.step(i, now: t, enabled: { _ in on }, limit: { $0 == .temp ? 100 : 15 })
}
check(step(hot, 0).isEmpty && step(hot, 9).isEmpty, "no alert before 10 s")
check(step(hot, 10) == [.temp], "alert at 10 s")
check(step(hot, 100).isEmpty, "one alert per episode")
check(step(cool, 101).isEmpty && step(hot, 130).isEmpty && step(hot, 150).isEmpty, "a short dip does not re-arm")
_ = step(cool, 200); _ = step(cool, 260)
check(step(hot, 300).isEmpty && step(hot, 310) == [.temp], "re-arms after 60 s clear")
eng = AlertEngine()
check(step(hot, 0, on: false).isEmpty && step(hot, 60, on: false).isEmpty, "disabled alerts stay silent")
let blank = AlertInput(tempC: nil, batteryPct: nil, onBattery: true, pressure: nil, fanRpm: nil)
check(AlertKind.allCases.allSatisfy { !AlertEngine.active($0, blank, limit: 15) }, "missing readings never alert")

// profile readback
var p = PerfProfile(); p.preset = "custom"; p.epp = 0; p.pl1 = 45; p.pl2 = 65; p.gpuMin = 1200
var L = PerfLive()
func isNote(_ o: PerfModel.Outcome) -> Bool { if case .note = o { return true }; return false }
func isFailed(_ o: PerfModel.Outcome) -> Bool { if case .failed = o { return true }; return false }
func isOk(_ o: PerfModel.Outcome) -> Bool { if case .ok = o { return true }; return false }
check(isNote(PerfModel.check(p, L, name: "AC")), "no driver status is not called a success")
L.haveStatus = true; L.eppOverride = 0; L.hwp = h124on; L.maxFloor = p.turbo
L.mmioPl1 = 45; L.mmioPl2 = 65; L.mmioPl1En = true; L.mmioPl2En = true
L.bdProchot = p.bdprochot; L.gt = (true, 0, 1200, 1200, 2250, 2250, 800, 1)
check(isOk(PerfModel.check(p, L, name: "AC")), "all applied: \(PerfModel.check(p, L, name: "AC"))")
L.hwp = h123
check(isNote(PerfModel.check(p, L, name: "AC")), "an ignored EPP request is reported")
L.hwp = h124on; L.gt.min = 2250
check(isNote(PerfModel.check(p, L, name: "AC")), "a deferred GPU minimum is a note")
L.gt.min = 800
check(isFailed(PerfModel.check(p, L, name: "AC")), "a GPU minimum that is too low is a failure")
L.gt.min = 1200; L.mmioPl1 = 28
check(isFailed(PerfModel.check(p, L, name: "AC")), "a wrong PL1 is a failure")

// colours: published conversion, and contrast on the card
check(OKLCH(1).hex == "#ffffff" && OKLCH(0).hex == "#000000", "white and black")
check(OKLCH(0.145).hex == "#0a0a0a", "neutral-950 is #0a0a0a, got \(OKLCH(0.145).hex)")
func lum(_ c: OKLCH) -> Double {
    func f(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
    let s = c.srgb; return 0.2126 * f(s.r) + 0.7152 * f(s.g) + 0.0722 * f(s.b)
}
func contrast(_ a: OKLCH, _ b: OKLCH) -> Double { let x = lum(a), y = lum(b); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
let light = OKLCH(1), dark = OKLCH(0.205)
for (n, c, bg, least) in [
    ("light chart 1", OKLCH(0.646, 0.222, 41.116), light, 3.0), ("light chart 2", OKLCH(0.6, 0.118, 184.704), light, 3.0),
    ("light chart 3", OKLCH(0.398, 0.07, 227.392), light, 3.0), ("dark chart 1", OKLCH(0.696, 0.17, 162.48), dark, 3.0),
    ("dark chart 2", OKLCH(0.769, 0.188, 70.08), dark, 3.0), ("dark chart 3", OKLCH(0.627, 0.265, 303.9), dark, 3.0),
    ("light muted text", OKLCH(0.556), light, 4.5), ("dark muted text", OKLCH(0.708), dark, 4.5),
    ("light error text", OKLCH(0.577, 0.245, 27.325), light, 4.5), ("dark error text", OKLCH(0.704, 0.191, 22.216), dark, 4.5)] {
    let r = contrast(c, bg)
    check(r >= least, "\(n) contrast \(String(format: "%.2f", r)), needs \(least)")
}

// a power-source change with nothing on screen is remembered, not refreshed (a refresh starts pmset and calls the helper)
let hidden = PerfModel()
hidden.assumeHelper = true; hidden.onScreen = { false }
let ping = Notification.Name("CMPowerSourceChanged")
NotificationCenter.default.post(name: ping, object: nil)
check(hidden.stale && !hidden.helperOK, "hidden: the change is only remembered")
hidden.refreshIfStale()
check(!hidden.stale && hidden.helperOK, "shown again: refreshed once")
hidden.helperOK = false; hidden.refreshIfStale()
check(!hidden.helperOK, "nothing to catch up on: no refresh")
hidden.onScreen = { true }; NotificationCenter.default.post(name: ping, object: nil)
check(hidden.helperOK && !hidden.stale, "visible: refreshed at once")

print("\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
