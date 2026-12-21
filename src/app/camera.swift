// CoreMonitor "Camera" window that adjusts the HP 5MP HD virtual camera live.
// 1.3.0: the camera engine (capture -> pipeline -> virtual camera sink, src/camera/App) runs inside CoreMonitor;
// HP5MPHD.app is gone. The window still talks to it through RemoteControl's notification protocol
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
        status = "\(kv["state"] ?? "?") · frames sent \(kv["frames"] ?? "?"), dropped \(kv["dropped"] ?? "?")"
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

struct CameraView: View {
    @ObservedObject var m: CameraModel
    private func f(_ v: Double, _ d: Int = 2) -> String { String(format: "%.\(d)f", v) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PerfSection(title: "HP 5MP HD virtual camera") {
                Text(m.status).font(.system(size: 11)).foregroundColor(m.connected ? .secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Changes apply live to any app using \"HP 5MP HD\". Apps such as Meet and Zoom re-compress the video, so judge in Photo Booth first.")
                    .font(.system(size: 10)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            PerfSection(title: "Sharpening") {
                HStack {
                    Text("Amount").frame(width: 90, alignment: .leading)
                    Slider(value: Binding(get: { m.sharp }, set: { m.sharp = $0; m.send("sharp", f($0)) }), in: 0...2)
                    Text(f(m.sharp)).font(.system(size: 11).monospacedDigit()).frame(width: 40)
                }
                HStack {
                    Text("Radius (px)").frame(width: 90, alignment: .leading)
                    Slider(value: Binding(get: { m.radius }, set: { m.radius = $0; m.send("radius", f($0)) }), in: 0.5...3)
                    Text(f(m.radius)).font(.system(size: 11).monospacedDigit()).frame(width: 40)
                }
                Text("Amount: how strong. Radius: how wide the edges are; 1.0-1.5 = fine detail (hair, text), 2-3 = bolder, more visible on video calls. Too high gives white halos.")
                    .font(.system(size: 10)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Off") { m.sharp = 0; m.send("sharp", "0") }
                    Button("Mild") { m.sharp = 0.3; m.radius = 1.2; m.send("sharp", "0.30"); m.send("radius", "1.20") }
                    Button("Strong") { m.sharp = 0.6; m.radius = 1.2; m.send("sharp", "0.60"); m.send("radius", "1.20") }
                    Button("Video call") { m.sharp = 1.2; m.radius = 2.0; m.send("sharp", "1.20"); m.send("radius", "2.00") }
                }.controlSize(.small)
            }
            PerfSection(title: "Noise reduction (dark rooms)") {
                Toggle("Enable", isOn: Binding(get: { m.nr }, set: { m.nr = $0; m.send("nr", $0 ? "1" : "0") }))
                HStack {
                    Text("Strength").frame(width: 90, alignment: .leading)
                    Slider(value: Binding(get: { m.nrLevel }, set: { m.nrLevel = $0; m.send("nrlevel", f($0, 3)) }), in: 0...0.05)
                    Text(f(m.nrLevel, 3)).font(.system(size: 11).monospacedDigit()).frame(width: 40)
                }.disabled(!m.nr)
            }
            PerfSection(title: "Output resolution") {
                Picker("", selection: Binding(get: { m.res }, set: { m.res = $0; m.send("res", String($0)) })) {
                    Text("Auto").tag(-1)
                    Text("1080p").tag(0)
                    Text("1440p (native)").tag(1)
                    Text("4K (upscaled)").tag(2)
                }.pickerStyle(.segmented).labelsHidden()
                Text("Apps without a resolution menu (Meet, FaceTime, Photo Booth) get this size. Applies immediately. 4K is a 1.5x Lanczos upscale of the native 1440p crop: no extra detail, more CPU/GPU.")
                    .font(.system(size: 10)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            PerfSection(title: "Scaling and power") {
                Toggle("Lanczos scaler (sharper; off = bilinear, lower power)", isOn: Binding(get: { m.lanczos }, set: { m.lanczos = $0; m.send("lanczos", $0 ? "1" : "0") }))
                Toggle("Use bilinear scaler on battery", isOn: Binding(get: { m.batBilinear }, set: { m.batBilinear = $0; m.send("batbilinear", $0 ? "1" : "0") }))
                Picker("Renderer", selection: Binding(get: { m.renderer }, set: { m.renderer = $0; m.send("renderer", $0) })) {
                    Text("GPU (Core Image)").tag("gpu")
                    Text("CPU (software)").tag("cpu")
                }.pickerStyle(.segmented)
            }
        }
        .padding(12)
        .frame(width: 460)
        .disabled(!m.connected)
    }
}

final class CameraWindowController: NSObject, NSWindowDelegate {
    let model = CameraModel()
    var window: NSWindow?
    var timer: DispatchSourceTimer?

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: CameraView(m: model))
            let w = NSWindow(contentViewController: host)
            w.title = "CoreMonitor - Camera"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            window = w
        }
        model.query()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        if timer == nil {
            // Status poll only while the window is open (frame counters, reconnect).
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + 2, repeating: 2.0, leeway: .milliseconds(300))
            t.setEventHandler { [weak self] in self?.model.query() }
            t.resume()
            timer = t
        }
    }
    func windowWillClose(_ notification: Notification) { timer?.cancel(); timer = nil }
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
