// Opens the physical HP webcam at its native 2560x1920 420v and hands IOSurface-backed frames to a callback.
import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let nameMatch = "HP 5MP Camera"
    static let nativeWidth: Int32 = 2560
    static let nativeHeight: Int32 = 1920

    var onFrame: ((CVPixelBuffer) -> Void)?
    var onEvent: ((String) -> Void)?

    private let sessionQueue = DispatchQueue(label: "hp5mphd.capture.session")
    private let frameQueue = DispatchQueue(label: "hp5mphd.capture.frames", qos: .userInteractive)
    private var session: AVCaptureSession?
    private var observers: [NSObjectProtocol] = []
    private let lock = NSLock()
    private var _lastFrame = DispatchTime.now().uptimeNanoseconds
    private var _running = false
    private var requireNative = true

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return _running }
    var msSinceLastFrame: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(DispatchTime.now().uptimeNanoseconds &- _lastFrame) / 1e6
    }

    static func findDevice() -> AVCaptureDevice? {
        let ds = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified)
        let byName = ds.devices.first { $0.localizedName.contains(nameMatch) }
        if let d = byName { return d }
        // Fallback: Chicony USB VID 0x4F2 (1266) / PID 0xB7E9 (47081) as reported in modelID.
        return ds.devices.first { $0.modelID.contains("VendorID_1266") && $0.modelID.contains("ProductID_47081") }
    }

    static func bestFormat(_ dev: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func sub(_ f: AVCaptureDevice.Format) -> FourCharCode { CMFormatDescriptionGetMediaSubType(f.formatDescription) }
        func dims(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        func ok30(_ f: AVCaptureDevice.Format) -> Bool {
            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30.5 && $0.maxFrameRate >= 29.5 }
        }
        let bi = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let cands = dev.formats.filter { sub($0) == bi && ok30($0) }
        if let f = cands.first(where: { dims($0).width == nativeWidth && dims($0).height == nativeHeight }) { return f }
        // Fallback: largest 420v format of at least 1920x1080.
        return cands.filter { dims($0).width >= 1920 && dims($0).height >= 1080 }
            .max { Int(dims($0).width) * Int(dims($0).height) < Int(dims($1).width) * Int(dims($1).height) }
    }

    /// Starts capture. Returns a human-readable error, or nil on success.
    @discardableResult
    func start() -> String? {
        var result: String?
        sessionQueue.sync { result = self.startLocked() }
        return result
    }

    private func startLocked() -> String? {
        if session != nil { return nil }
        guard let dev = CameraCapture.findDevice() else { return "HP camera not found" }
        guard let fmt = CameraCapture.bestFormat(dev) else { return "no suitable 420v format" }
        let s = AVCaptureSession()
        s.beginConfiguration()
        do {
            let input = try AVCaptureDeviceInput(device: dev)
            guard s.canAddInput(input) else { return "cannot add camera input" }
            s.addInput(input)
        } catch { return "camera open failed: \(error.localizedDescription)" }
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: frameQueue)
        guard s.canAddOutput(out) else { return "cannot add video output" }
        s.addOutput(out)
        s.commitConfiguration()

        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .AVCaptureSessionRuntimeError, object: s, queue: nil) { [weak self] n in
                self?.onEvent?("runtime error: \((n.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "?")")
            },
            nc.addObserver(forName: .AVCaptureSessionWasInterrupted, object: s, queue: nil) { [weak self] _ in self?.onEvent?("interrupted") },
            nc.addObserver(forName: .AVCaptureDeviceWasDisconnected, object: dev, queue: nil) { [weak self] _ in self?.onEvent?("device disconnected") },
        ]
        requireNative = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription).width == CameraCapture.nativeWidth
        lock.lock(); _lastFrame = DispatchTime.now().uptimeNanoseconds; _running = true; lock.unlock()
        session = s
        s.startRunning()
        // The session preset (High = 1920x1080) is applied by startRunning(), so the full-size format has to be selected
        // afterwards; frames of any other size are dropped until the switch has happened.
        do {
            try dev.lockForConfiguration()
            dev.activeFormat = fmt
            // The camera reports 30.00003 fps ranges; use the range's own duration so the setting is always valid.
            let r = fmt.videoSupportedFrameRateRanges.first { $0.minFrameRate <= 30.5 && $0.maxFrameRate >= 29.5 }
            let d = r?.minFrameDuration ?? CMTime(value: 1, timescale: 30)
            dev.activeVideoMinFrameDuration = d
            dev.activeVideoMaxFrameDuration = d
            dev.unlockForConfiguration()
        } catch { onEvent?("format config failed: \(error.localizedDescription)") }

        return nil
    }

    func stop() {
        sessionQueue.sync {
            guard let s = session else { return }
            s.stopRunning()
            for o in observers { NotificationCenter.default.removeObserver(o) }
            observers = []
            for i in s.inputs { s.removeInput(i) }
            for o in s.outputs { s.removeOutput(o) }
            session = nil
            lock.lock(); _running = false; lock.unlock()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer), CVPixelBufferGetWidth(pb) == Int(CameraCapture.nativeWidth) || !requireNative else { return }
        lock.lock(); _lastFrame = DispatchTime.now().uptimeNanoseconds; lock.unlock()
        onFrame?(pb)
    }
}
