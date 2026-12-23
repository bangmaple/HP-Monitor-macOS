// alerts.swift - optional alerts. All are off until the user turns one on. They only notify; they never change a setting.
import Foundation
import UserNotifications

enum AlertKind: String, CaseIterable, Identifiable {
    case temp, battery, memory, fan
    var id: String { rawValue }
    var title: String {
        switch self {
        case .temp: return "CPU package is hot"
        case .battery: return "Battery is low"
        case .memory: return "Memory pressure is high"
        case .fan: return "Fan is stopped while hot"
        }
    }
    var detail: String {
        switch self {
        case .temp: return "At or above the limit for 10 seconds"
        case .battery: return "At or below the limit while unplugged"
        case .memory: return "macOS reports warning or critical for 30 seconds"
        case .fan: return "0 rpm at 80 °C or more for 20 seconds"
        }
    }
    var hold: Double { switch self { case .temp: 10; case .battery: 0; case .memory: 30; case .fan: 20 } }
    var limit: (range: ClosedRange<Int>, initial: Int, step: Int, unit: String)? {
        switch self {
        case .temp: return (70...105, 100, 5, "°C")
        case .battery: return (5...50, 15, 5, "%")
        default: return nil
        }
    }
}

struct AlertInput { var tempC: Double?; var batteryPct: Int?; var onBattery: Bool; var pressure: Int?; var fanRpm: Int? }

/// Pure decision logic: fires once per episode, re-arms after the condition has been clear for 60 seconds.
struct AlertEngine {
    private var since: [AlertKind: Double] = [:], fired: Set<AlertKind> = [], clearSince: [AlertKind: Double] = [:]

    static func active(_ k: AlertKind, _ i: AlertInput, limit: Int) -> Bool {
        switch k {
        case .temp: return (i.tempC ?? -1) >= Double(limit)
        case .battery: return i.onBattery && i.batteryPct.map { $0 <= limit } ?? false
        case .memory: return (i.pressure ?? 0) >= 2
        case .fan: return i.fanRpm == 0 && (i.tempC ?? 0) >= 80
        }
    }
    mutating func step(_ i: AlertInput, now: Double, enabled: (AlertKind) -> Bool, limit: (AlertKind) -> Int) -> [AlertKind] {
        var out: [AlertKind] = []
        for k in AlertKind.allCases {
            guard enabled(k) else { since[k] = nil; fired.remove(k); clearSince[k] = nil; continue }
            if Self.active(k, i, limit: limit(k)) {
                clearSince[k] = nil
                let s = since[k] ?? now
                since[k] = s
                if now - s >= k.hold, !fired.contains(k) { fired.insert(k); out.append(k) }
            } else {
                since[k] = nil
                if fired.contains(k) {
                    let c = clearSince[k] ?? now
                    clearSince[k] = c
                    if now - c >= 60 { fired.remove(k); clearSince[k] = nil }
                }
            }
        }
        return out
    }
}

final class AlertCenter: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published var status = ""          // shown on the Settings page when macOS will not deliver
    @Published private var rev = 0
    private var engine = AlertEngine()
    private let d = UserDefaults.standard

    func enabled(_ k: AlertKind) -> Bool { d.bool(forKey: "alert.\(k.rawValue)") }
    func limit(_ k: AlertKind) -> Int {
        guard let l = k.limit else { return 0 }
        let v = d.integer(forKey: "alert.\(k.rawValue).limit")
        return l.range.contains(v) ? v : l.initial
    }
    func setLimit(_ k: AlertKind, _ v: Int) { d.set(v, forKey: "alert.\(k.rawValue).limit"); rev += 1 }
    var anyEnabled: Bool { AlertKind.allCases.contains(where: enabled) }

    func setEnabled(_ k: AlertKind, _ on: Bool) {
        d.set(on, forKey: "alert.\(k.rawValue)"); rev += 1
        guard on else { return }
        // permission is asked here, on the user's own click, never at launch
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, err in
            DispatchQueue.main.async {
                self.status = ok ? "" : "macOS is not allowing notifications from HP. Turn them on in System Settings, Notifications."
                    + (err.map { " (\($0.localizedDescription))" } ?? "")
            }
        }
    }
    func check(_ i: AlertInput) {
        guard anyEnabled else { return }
        for k in engine.step(i, now: ProcessInfo.processInfo.systemUptime, enabled: enabled, limit: limit) {
            let c = UNMutableNotificationContent()
            c.title = k.title
            switch k {
            case .temp: c.body = String(format: "The CPU package is at %.0f °C.", i.tempC ?? 0)
            case .battery: c.body = "\(i.batteryPct ?? 0)% left."
            case .memory: c.body = "macOS is short of memory. The Processes page shows what is using it."
            case .fan: c.body = String(format: "The fan reads 0 rpm at %.0f °C.", i.tempC ?? 0)
            }
            c.sound = .default
            let c0 = UNUserNotificationCenter.current()
            c0.delegate = self
            c0.add(UNNotificationRequest(identifier: "alert.\(k.rawValue)", content: c, trigger: nil)) { e in
                if let e { DispatchQueue.main.async { self.status = "Could not send a notification: \(e.localizedDescription)" } }
            }
        }
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler h: @escaping (UNNotificationPresentationOptions) -> Void) { h([.banner, .sound]) }
}
