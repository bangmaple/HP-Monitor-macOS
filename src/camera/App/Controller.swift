// Decides when the physical camera runs. The camera (and its LED) is only on while a client is streaming
// from the virtual camera; frames are processed once and pushed to the extension through the sink stream.
import Foundation
import AVFoundation
import AppKit
import CoreMedia
import CoreVideo
import IOKit.ps

final class Controller {
    private let ctl = DispatchQueue(label: "hp5mphd.controller")
    private let link = VirtualCameraLink()
    private let capture = CameraCapture()
    private var pipeline: FramePipeline
    private let renderLock = NSLock()
    private var pool: CVPixelBufferPool?
    private var poolIndex = -1
    private var formatDescs: [Int: CMVideoFormatDescription] = [:]

    private var timer: DispatchSourceTimer?
    private var capturing = false
    private var idleSince: DispatchTime?
    private var sleeping = false
    private var lastStart: DispatchTime = .now() - 60
    private var startFailures = 0
    private var wakeConnectAfter: DispatchTime = .now()
    // "Lower power on battery": use the cheaper bilinear scaler while unplugged (off by default, Lanczos stays the default look).
    private var batterySaver = false
    private var onBattery = false

    // Counters for the menu (read from main).
    private let statLock = NSLock()
    private var _state = "starting"
    private var _frames = 0
    private var _dropped = 0
    var onChange: (() -> Void)?

    var state: String { statLock.lock(); defer { statLock.unlock() }; return _state }
    var frameCount: Int { statLock.lock(); defer { statLock.unlock() }; return _frames }
    var droppedCount: Int { statLock.lock(); defer { statLock.unlock() }; return _dropped }
    var rendererName: String { renderLock.lock(); defer { renderLock.unlock() }; return pipeline.renderer.rawValue }

    init() {
        let d = UserDefaults.standard
        var s = PipelineSettings()
        if d.object(forKey: "sharpness") != nil { s.sharpness = d.float(forKey: "sharpness") }
        if d.object(forKey: "sharpRadius") != nil { s.sharpRadius = d.float(forKey: "sharpRadius") }
        if d.object(forKey: "noiseLevel") != nil { s.noiseLevel = d.float(forKey: "noiseLevel") }
        s.noiseReduction = d.bool(forKey: "noiseReduction")
        if d.object(forKey: "lanczos") != nil { s.lanczos = d.bool(forKey: "lanczos") }
        batterySaver = d.bool(forKey: "batterySaver")
        let r = PipelineRenderer(rawValue: d.string(forKey: "renderer") ?? "gpu") ?? .gpu
        pipeline = FramePipeline(renderer: r, settings: s)
    }

    private func setState(_ s: String) {
        statLock.lock(); let changed = _state != s; _state = s; statLock.unlock()
        if changed {
            DispatchQueue.main.async { self.onChange?() }
            // Plain-text state log (NSLog text is <private> in the unified log). Truncated at 64 KB.
            let path = NSTemporaryDirectory() + "hp5mphd-state.log"
            let line = "\(Date()) \(s)\n"
            if let h = FileHandle(forWritingAtPath: path) {
                if (try? h.seekToEnd()) ?? 0 > 65536 { try? h.truncate(atOffset: 0) }
                h.write(line.data(using: .utf8)!); try? h.close()
            } else { try? line.write(toFile: path, atomically: false, encoding: .utf8) }
        }
    }

    // MARK: settings (menu)

    func update(_ f: (inout PipelineSettings) -> Void) {
        renderLock.lock()
        f(&pipeline.settings)
        let s = pipeline.settings
        renderLock.unlock()
        let d = UserDefaults.standard
        d.set(s.sharpness, forKey: "sharpness")
        d.set(s.noiseReduction, forKey: "noiseReduction")
        d.set(s.lanczos, forKey: "lanczos")
        d.set(s.sharpRadius, forKey: "sharpRadius")
        d.set(s.noiseLevel, forKey: "noiseLevel")
    }

    var lowPowerOnBattery: Bool {
        get { renderLock.lock(); defer { renderLock.unlock() }; return batterySaver }
        set { renderLock.lock(); batterySaver = newValue; renderLock.unlock(); UserDefaults.standard.set(newValue, forKey: "batterySaver") }
    }

    private static func isOnBattery() -> Bool {
        // IOPSGetTimeRemainingEstimate returns "unlimited" while on AC power; a plain IOKit call, no polling of the battery driver.
        IOPSGetTimeRemainingEstimate() != kIOPSTimeRemainingUnlimited
    }

    var settings: PipelineSettings { renderLock.lock(); defer { renderLock.unlock() }; return pipeline.settings }

    func setRenderer(_ r: PipelineRenderer) {
        renderLock.lock(); pipeline.setRenderer(r); renderLock.unlock()
        UserDefaults.standard.set(r.rawValue, forKey: "renderer")
    }

    /// Output resolution forced on the virtual camera: HPCam.modes index, -1 = auto (all modes offered).
    var forcedMode: Int {
        get { UserDefaults.standard.object(forKey: "forcedMode") as? Int ?? -1 }
        set {
            UserDefaults.standard.set(newValue, forKey: "forcedMode")
            ctl.async { self.link.sendForcedMode(newValue) }
        }
    }

    // MARK: lifecycle

    func start() {
        link.onStatusNotification = { [weak self] in self?.ctl.async { self?.evaluate() } }
        link.watchDevices()
        capture.onFrame = { [weak self] pb in self?.handleFrame(pb) }
        capture.onEvent = { [weak self] msg in
            NSLog("hp5mphd capture event: %@", msg)
            self?.ctl.async { self?.evaluate(forceRestartIfStale: true) }
        }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.ctl.async {
                guard let self = self else { return }
                self.sleeping = true
                self.stopCapture(reason: "sleeping")
                self.link.disconnect()
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.ctl.async {
                guard let self = self else { return }
                // USB and the extension need a moment after wake.
                self.wakeConnectAfter = .now() + 2.5
                self.sleeping = false
                self.setState("waking up")
            }
        }
        let t = DispatchSource.makeTimerSource(flags: [], queue: ctl)
        // 1 s safety poll; the property listener normally wakes us up sooner.
        t.schedule(deadline: .now() + 0.5, repeating: 1.0, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.evaluate() }
        timer = t
        t.resume()
    }

    func shutdown() {
        ctl.sync {
            timer?.cancel()
            stopCapture(reason: "quit")
            link.disconnect()
        }
    }

    // MARK: state machine (runs on ctl)

    private func evaluate(forceRestartIfStale: Bool = false) {
        let b = Controller.isOnBattery()
        if b != onBattery { renderLock.lock(); onBattery = b; renderLock.unlock() }
        if sleeping { return }
        if DispatchTime.now() < wakeConnectAfter { return }
        if !link.connected {
            if let why = link.connect() {
                setState("waiting for virtual camera: \(why)")
                return
            }
            NSLog("hp5mphd: connected to virtual camera")
            // Re-assert the saved output resolution; the extension ignores an unchanged value.
            link.sendForcedMode(forcedMode)
        }
        guard let st = link.readStatus() else {
            // Extension went away (crash, upgrade, deactivation). Drop everything and reconnect on the next tick.
            stopCapture(reason: "extension unreachable")
            link.disconnect()
            setState("waiting for virtual camera: extension unreachable")
            return
        }
        if st.running {
            idleSince = nil
            if capturing {
                if st.formatIndex != poolIndex { prepare(formatIndex: st.formatIndex) }
                if capture.msSinceLastFrame > 3000 || forceRestartIfStale && !capture.isRunning {
                    NSLog("hp5mphd: camera feed stalled, restarting capture")
                    stopCapture(reason: "restarting")
                    startFailures += 1
                } else {
                    setState("streaming \(HPCam.modes[st.formatIndex].label) (\(rendererName))")
                }
            } else {
                // Back off after repeated failures (e.g. camera unplugged, permission denied).
                let wait = min(10.0, 1.0 * Double(1 << min(startFailures, 4)))
                if DispatchTime.now() >= lastStart + wait { startCapture(formatIndex: st.formatIndex) }
            }
        } else {
            startFailures = 0
            if capturing {
                if idleSince == nil { idleSince = .now() }
                // Short grace period so app switches / preview re-opens do not flap the camera LED.
                if DispatchTime.now() >= idleSince! + 2.5 { stopCapture(reason: "idle") }
            } else {
                setState("idle (camera off)")
            }
        }
    }

    private func prepare(formatIndex: Int) {
        let m = HPCam.modes[formatIndex]
        renderLock.lock()
        pool = FramePipeline.makePool(width: Int(m.width), height: Int(m.height), minCount: 4)
        poolIndex = formatIndex
        renderLock.unlock()
        if formatDescs[formatIndex] == nil {
            // Created lazily from the first rendered buffer.
        }
    }

    private func startCapture(formatIndex: Int) {
        lastStart = .now()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted:
            setState("camera access denied (System Settings > Privacy & Security > Camera)")
            startFailures += 1
            return
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { _ in }
            setState("waiting for camera permission")
            return
        default: break
        }
        prepare(formatIndex: formatIndex)
        if let err = capture.start() {
            startFailures += 1
            setState("camera unavailable: \(err)")
            NSLog("hp5mphd: capture start failed: %@", err)
            return
        }
        capturing = true
        startFailures = 0
        idleSince = nil
        setState("streaming \(HPCam.modes[formatIndex].label)")
        NSLog("hp5mphd: capture started")
    }

    private func stopCapture(reason: String) {
        guard capturing || capture.isRunning else { return }
        capture.stop()
        capturing = false
        idleSince = nil
        poolIndex = -1
        renderLock.lock(); pool = nil; renderLock.unlock()
        NSLog("hp5mphd: capture stopped (%@)", reason)
        if reason == "idle" { setState("idle (camera off)") } else { setState(reason) }
    }

    // MARK: frame path (runs on the capture frame queue)

    private func handleFrame(_ src: CVPixelBuffer) {
        renderLock.lock()
        defer { renderLock.unlock() }
        guard let pool = pool, poolIndex >= 0 else { return }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == 0, let dst = out else { return }
        do {
            try pipeline.render(src, into: dst, lanczos: pipeline.settings.lanczos && !(batterySaver && onBattery))
        } catch {
            if pipeline.consecutiveFailures >= 5 && pipeline.renderer == .gpu {
                NSLog("hp5mphd: GPU rendering failed repeatedly, falling back to CPU: %@", "\(error)")
                pipeline.setRenderer(.cpu)
            }
            statLock.lock(); _dropped += 1; statLock.unlock()
            return
        }
        let idx = poolIndex
        var fd = formatDescs[idx]
        if fd == nil {
            var d: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: dst, formatDescriptionOut: &d)
            fd = d; formatDescs[idx] = d
        }
        guard let desc = fd else { return }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: HPCam.fps), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: dst, dataReady: true, makeDataReadyCallback: nil,
                                                 refcon: nil, formatDescription: desc, sampleTiming: &timing, sampleBufferOut: &sb) == 0,
              let sample = sb else { return }
        let ok = link.enqueue(sample)
        statLock.lock(); if ok { _frames += 1 } else { _dropped += 1 }; statLock.unlock()
    }
}
