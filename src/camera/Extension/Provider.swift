import Foundation
import CoreMediaIO
import CoreMedia
import CoreVideo
import CoreGraphics
import CoreText
import IOKit.audio
import os.log

let hpLog = Logger(subsystem: HPCam.extensionBundleID, category: "extension")
let hpStatusProperty = CMIOExtensionProperty(rawValue: HPCam.statusPropertyKey)

private func hostNs(_ t: CMTime) -> UInt64 { UInt64(max(0, t.seconds) * 1_000_000_000) }

// MARK: - Device

final class HPDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: HPSourceStream!
    private var sink: HPSinkStream!

    private let q = DispatchQueue(label: "hp5mphd.ext.state")
    private var status = HPCam.Status()
    private var sinkRunning = false
    private var sinkClient: CMIOExtensionClient?
    private var consuming = false   // one consumeSampleBuffer request outstanding at most
    private var timer: DispatchSourceTimer?
    private var lastRealFrame: UInt64 = 0 // DispatchTime uptime ns of last forwarded host frame
    private var descs: [CMVideoFormatDescription] = []
    private var placeholders: [CVPixelBuffer?] = []

    // All modes are always advertised (1080p default). A forced output resolution does not change the format
    // list: 1.0.9 exited the extension to re-advertise only the forced mode, which removed the "HP 5MP HD"
    // device from every running app (it vanished from their camera menus). Instead the forced size is the
    // size of the frames actually sent; each sample buffer carries its own format description, so clients
    // see the real dimensions. status "fmt" reports the effective output mode to the host.
    private let modeMap: [Int] = Array(0..<HPCam.modes.count)
    static let forcedModeKey = "forcedMode"
    private var forced: Int  // HPCam.modes index or -1 (auto); guarded by q

    init(localizedName: String) {
        let f = UserDefaults.standard.object(forKey: HPDeviceSource.forcedModeKey) as? Int ?? -1
        forced = (0..<HPCam.modes.count).contains(f) ? f : -1
        super.init()
        status.formatIndex = modeMap[0]
        var formats: [CMIOExtensionStreamFormat] = []
        let dur = CMTime(value: 1, timescale: HPCam.fps)
        for (gi, m) in HPCam.modes.enumerated() {
            var d: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
                                           width: m.width, height: m.height, extensions: nil, formatDescriptionOut: &d)
            guard let desc = d else { fatalError("format description") }
            descs.append(desc)
            placeholders.append(nil)
            guard modeMap.contains(gi) else { continue }
            formats.append(CMIOExtensionStreamFormat(formatDescription: desc, maxFrameDuration: dur,
                                                     minFrameDuration: dur, validFrameDurations: nil))
        }
        let uid = UUID(uuidString: HPCam.deviceUID)!
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: uid, legacyDeviceID: uid.uuidString, source: self)
        source = HPSourceStream(owner: self, formats: formats, id: UUID(uuidString: HPCam.sourceStreamID)!)
        sink = HPSinkStream(owner: self, formats: formats, id: UUID(uuidString: HPCam.sinkStreamID)!)
        do {
            try device.addStream(source.stream)
            try device.addStream(sink.stream)
        } catch {
            fatalError("addStream failed: \(error.localizedDescription)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { p.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { p.model = "HP 5MP HD Virtual Camera" }
        return p
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: status published to the host app

    // Runs on q. Mode of the frames actually sent: the forced one, else the one the client negotiated.
    private var outIndex: Int { forced >= 0 ? forced : status.formatIndex }
    private var encodedLocked: String { var st = status; st.formatIndex = outIndex; return st.encoded }
    var statusString: String { q.sync { encodedLocked } }
    var activeIndex: Int { q.sync { modeMap.firstIndex(of: status.formatIndex) ?? 0 } }

    /// Host request "res=N" (N = HPCam.modes index, -1 = auto). Saved and applied live: the host sees the new
    /// "fmt" in the status, renders at that size, and forward() accepts it. No restart, the device stays.
    func requestForcedMode(_ n: Int) {
        let want = (0..<HPCam.modes.count).contains(n) ? n : -1
        q.async {
            guard want != self.forced else { return }
            hpLog.log("forced output mode \(self.forced) -> \(want)")
            self.forced = want
            UserDefaults.standard.set(want, forKey: Self.forcedModeKey)
            self.republish()
        }
    }

    private var lastPublished = ""

    // Notifies only when the value changed. The host pings (writes) the property before each read and
    // listens for change notifications; notifying on every ping fed back into another read + ping,
    // a busy loop that burned ~55% CPU in both processes.
    private func publishLocked() {
        let v = encodedLocked
        guard v != lastPublished else { return }
        lastPublished = v
        source.stream.notifyPropertiesChanged([hpStatusProperty: CMIOExtensionPropertyState<AnyObject>(value: v as NSString)])
    }

    func republish() { q.async { self.publishLocked() } }

    func setActiveIndex(_ i: Int) {
        q.async {
            guard i >= 0, i < self.modeMap.count else { return }
            self.status.formatIndex = self.modeMap[i]
            self.publishLocked()
        }
    }

    // MARK: source stream (clients read from it)

    func startSource() {
        q.async {
            self.status.running = true
            self.lastRealFrame = 0
            if let c = self.sinkClient { self.consume(c) }   // host frames are only pulled while a client reads
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: self.q)
            t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(4))
            t.setEventHandler { [weak self] in self?.tick() }
            self.timer?.cancel()
            self.timer = t
            t.resume()
            self.publishLocked()
        }
    }

    func stopSource() {
        q.async {
            self.status.running = false
            self.timer?.cancel()
            self.timer = nil
            self.publishLocked()
        }
    }

    // Runs on q. Sends a "waiting" frame whenever the host app is not delivering frames.
    private func tick() {
        guard status.running else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastRealFrame > 400_000_000 else { return }
        let idx = outIndex
        guard let pb = placeholder(idx) else { return }
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: HPCam.fps), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let err = CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, dataReady: true,
                                                     makeDataReadyCallback: nil, refcon: nil, formatDescription: descs[idx],
                                                     sampleTiming: &timing, sampleBufferOut: &sb)
        if err == 0, let sb = sb {
            source.stream.send(sb, discontinuity: [], hostTimeInNanoseconds: hostNs(pts))
        }
    }

    private func placeholder(_ idx: Int) -> CVPixelBuffer? {
        if let p = placeholders[idx] { return p }
        let m = HPCam.modes[idx]
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        CVPixelBufferCreate(kCFAllocatorDefault, Int(m.width), Int(m.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let buf = pb else { return nil }
        CVPixelBufferLockBaseAddress(buf, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: Int(m.width), height: Int(m.height),
                               bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buf),
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) {
            ctx.setFillColor(CGColor(gray: 0.06, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: Int(m.width), height: Int(m.height)))
            let lines = ["HP 5MP HD", "Waiting for the HP camera feed.", "Is the HP 5MP HD menu-bar app running?"]
            var y = CGFloat(m.height) / 2 + 40
            for (n, text) in lines.enumerated() {
                let size: CGFloat = n == 0 ? 44 : 26
                let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
                let attr = NSAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.85, alpha: 1)])
                let line = CTLineCreateWithAttributedString(attr)
                let w = CTLineGetTypographicBounds(line, nil, nil, nil)
                ctx.textPosition = CGPoint(x: (CGFloat(m.width) - CGFloat(w)) / 2, y: y)
                CTLineDraw(line, ctx)
                y -= size + 14
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, [])
        placeholders[idx] = buf
        return buf
    }

    // MARK: sink stream (host app writes frames into it)

    func startSink(client: CMIOExtensionClient) {
        q.async {
            self.sinkRunning = true
            self.sinkClient = client
            self.consume(client)
        }
    }

    func stopSink() {
        q.async { self.sinkRunning = false; self.sinkClient = nil }
    }

    // Runs on q. Pulls host frames only while the sink is started AND a client reads the source stream.
    // consumeSampleBuffer answers at once with (nil, no error) when the host queue is empty; re-requesting
    // immediately was a busy loop of XPC round trips (~50% CPU here and in registerassistantservice while
    // the camera sat idle). Idle: no request at all. Empty queue while streaming: wait about one frame.
    private func consume(_ client: CMIOExtensionClient) {
        guard sinkRunning, status.running, !consuming else { return }
        consuming = true
        sink.stream.consumeSampleBuffer(from: client) { [weak self] sbuf, seq, _, _, err in
            guard let self = self else { return }
            self.q.async {
                self.consuming = false
                if let sbuf = sbuf {
                    self.forward(sbuf)
                    let ns = hostNs(CMClockGetTime(CMClockGetHostTimeClock()))
                    self.sink.stream.notifyScheduledOutputChanged(CMIOExtensionScheduledOutput(sequenceNumber: seq, hostTimeInNanoseconds: ns))
                    self.consume(client)
                } else {
                    // Empty queue (err == nil) or a failing sink: retry after ~1 frame / 50 ms.
                    let ms = err == nil ? 8 : 50
                    self.q.asyncAfter(deadline: .now() + .milliseconds(ms)) { self.consume(client) }
                }
            }
        }
    }

    // Runs on q.
    private func forward(_ sbuf: CMSampleBuffer) {
        guard status.running, let pb = CMSampleBufferGetImageBuffer(sbuf) else { return }
        let m = HPCam.modes[outIndex]
        // Drop frames from before the client or the forced output changed the size.
        guard CVPixelBufferGetWidth(pb) == Int(m.width), CVPixelBufferGetHeight(pb) == Int(m.height) else { return }
        lastRealFrame = DispatchTime.now().uptimeNanoseconds
        source.stream.send(sbuf, discontinuity: [], hostTimeInNanoseconds: hostNs(sbuf.presentationTimeStamp))
    }
}

// MARK: - Streams

final class HPSourceStream: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private unowned let owner: HPDeviceSource
    private let fmts: [CMIOExtensionStreamFormat]

    init(owner: HPDeviceSource, formats: [CMIOExtensionStreamFormat], id: UUID) {
        self.owner = owner
        self.fmts = formats
        super.init()
        stream = CMIOExtensionStream(localizedName: "\(HPCam.deviceName).Video", streamID: id, direction: .source,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { fmts }
    var activeFormatIndex: Int { owner.activeIndex }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, hpStatusProperty]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = owner.activeIndex }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: HPCam.fps) }
        if properties.contains(hpStatusProperty) {
            p.setPropertyState(CMIOExtensionPropertyState<AnyObject>(value: owner.statusString as NSString), forProperty: hpStatusProperty)
        }
        return p
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let i = streamProperties.activeFormatIndex { owner.setActiveIndex(i) }
        // The host "pings" the status property before reading it to force a refresh.
        if let st = streamProperties.propertiesDictionary[hpStatusProperty] {
            if let v = st.value as? String, v.hasPrefix("res="), let n = Int(v.dropFirst(4)) { owner.requestForcedMode(n) }
            owner.republish()
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws { owner.startSource() }
    func stopStream() throws { owner.stopSource() }
}

final class HPSinkStream: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private unowned let owner: HPDeviceSource
    private let fmts: [CMIOExtensionStreamFormat]
    private var client: CMIOExtensionClient?

    init(owner: HPDeviceSource, formats: [CMIOExtensionStreamFormat], id: UUID) {
        self.owner = owner
        self.fmts = formats
        super.init()
        stream = CMIOExtensionStream(localizedName: "\(HPCam.deviceName).Sink", streamID: id, direction: .sink,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { fmts }
    var activeFormatIndex: Int { owner.activeIndex }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize,
         .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = owner.activeIndex }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: HPCam.fps) }
        if properties.contains(.streamSinkBufferQueueSize) { p.sinkBufferQueueSize = 2 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { p.sinkBuffersRequiredForStartup = 1 }
        return p
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        self.client = client
        return true
    }

    func startStream() throws {
        if let c = client { owner.startSink(client: c) }
    }

    func stopStream() throws { owner.stopSink() }
}

// MARK: - Provider

final class HPProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: HPDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = HPDeviceSource(localizedName: HPCam.deviceName)
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            fatalError("addDevice failed: \(error.localizedDescription)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { p.manufacturer = "HP 5MP HD" }
        return p
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}
