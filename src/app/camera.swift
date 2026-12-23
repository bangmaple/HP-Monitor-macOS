// Model behind the Camera page (control.swift), which adjusts the HP 5MP HD virtual camera live.
// 1.3.0: the camera engine (capture -> pipeline -> virtual camera sink, src/camera/App) runs inside CoreMonitor;
// HP5MPHD.app is gone. The page still talks to it through RemoteControl's notification protocol
// (payload "key=value;..." in the `object` string), now delivered within this process.
import AppKit
import SwiftUI
import AVFoundation

final class CameraModel: ObservableObject {
    static let setName = Notification.Name("com.hp5mphd.vcam.set")
    static let queryName = Notification.Name("com.hp5mphd.vcam.query")
    static let stateName = Notification.Name("com.hp5mphd.vcam.state")

    @Published var connected = false
    @Published var sharp: Double = 0.6
    @Published var radius: Double = 1.2
    @Published var nr = false
    @Published var nrLevel: Double = 0.012
    @Published var lanczos = true
    @Published var batBilinear = false
    @Published var renderer = "gpu"
    @Published var res = -1   // forced output: -1 auto (all modes), 0 1920x1080, 1 2560x1440, 2 3840x2160
    @Published var status = "camera engine starting"
    private var observer: NSObjectProtocol?
    private var lastReply = Date.distantPast
    private var pending: [String: String] = [:]
    private var sendWork: DispatchWorkItem?
    private var editingUntil = Date.distantPast

    init() {
        observer = DistributedNotificationCenter.default().addObserver(forName: Self.stateName, object: nil, queue: .main) { [weak self] n in
            guard let p = n.object as? String else { return }
            self?.parse(p)
        }
    }

    func query() {
        DistributedNotificationCenter.default().postNotificationName(Self.queryName, object: nil, userInfo: nil, deliverImmediately: true)
        if Date().timeIntervalSince(lastReply) > 5 { connected = false; status = "camera engine not answering" }
    }

    private func parse(_ p: String) {
        lastReply = Date(); connected = true
        var kv: [String: String] = [:]
        for part in p.split(separator: ";") {
            let x = part.split(separator: "=", maxSplits: 1).map(String.init)
            if x.count == 2 { kv[x[0]] = x[1] }
        }
        status = "\(kv["state"] ?? "unknown"), \(kv["frames"] ?? "?") frames sent, \(kv["dropped"] ?? "?") dropped"
        // Do not overwrite the controls while the user is dragging a slider.
        guard Date() >= editingUntil else { return }
        if let v = kv["sharp"].flatMap(Double.init) { sharp = v }
        if let v = kv["radius"].flatMap(Double.init) { radius = v }
        if let v = kv["nr"] { nr = v == "1" }
        if let v = kv["nrlevel"].flatMap(Double.init) { nrLevel = v }
        if let v = kv["lanczos"] { lanczos = v == "1" }
        if let v = kv["batbilinear"] { batBilinear = v == "1" }
        if let v = kv["renderer"] { renderer = v }
        if let v = kv["res"], let n = Int(v) { res = n }
    }

    /// Coalesces rapid slider changes into one notification every ~80 ms.
    func send(_ key: String, _ value: String) {
        editingUntil = Date().addingTimeInterval(0.6)
        pending[key] = value
        sendWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, !self.pending.isEmpty else { return }
            let payload = self.pending.map { "\($0.key)=\($0.value)" }.joined(separator: ";")
            self.pending = [:]
            DistributedNotificationCenter.default().postNotificationName(Self.setName, object: payload, userInfo: nil, deliverImmediately: true)
        }
        sendWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: w)
    }
}

var gOpenCamera: () -> Void = {}

// MARK: - engine (in-process)

private var gCamController: Controller?
private var gCamRemote: RemoteControl?

/// Starts the virtual-camera feeder. It stays idle (camera off, no capture) until an app opens "HP 5MP HD".
func startCameraEngine() {
    guard gCamController == nil else { return }
    if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
        AVCaptureDevice.requestAccess(for: .video) { _ in }
    }
    let c = Controller()
    c.start()
    let r = RemoteControl(controller: c)
    r.start()
    gCamController = c; gCamRemote = r
    NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
        gCamController?.shutdown()
    }
}
