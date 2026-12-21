// Lets other local apps (CoreMonitor) read and change the picture settings.
// Transport: distributed notifications with the payload in the `object` string, because a sandboxed
// app's notifications lose their userInfo. Payload format: "key=value;key=value".
//   com.hp5mphd.vcam.set    -> apply keys: sharp, radius, nr, nrlevel, lanczos, batbilinear, renderer, res (-1 auto, 0 1080p, 1 1440p, 2 2160p)
//   com.hp5mphd.vcam.query  -> reply with com.hp5mphd.vcam.state
//   com.hp5mphd.vcam.state  <- posted on query and after every applied change
import Foundation

final class RemoteControl {
    static let setName = Notification.Name("com.hp5mphd.vcam.set")
    static let queryName = Notification.Name("com.hp5mphd.vcam.query")
    static let stateName = Notification.Name("com.hp5mphd.vcam.state")
    private let controller: Controller
    private var observers: [NSObjectProtocol] = []

    init(controller: Controller) { self.controller = controller }

    func start() {
        let dnc = DistributedNotificationCenter.default()
        observers.append(dnc.addObserver(forName: Self.setName, object: nil, queue: .main) { [weak self] n in
            guard let self = self, let payload = n.object as? String else { return }
            self.apply(payload)
            self.postState()
        })
        observers.append(dnc.addObserver(forName: Self.queryName, object: nil, queue: .main) { [weak self] _ in
            self?.postState()
        })
    }

    private static func clamp(_ v: Float, _ lo: Float, _ hi: Float) -> Float { min(hi, max(lo, v)) }

    private func apply(_ payload: String) {
        for kv in payload.split(separator: ";") {
            let p = kv.split(separator: "=", maxSplits: 1).map(String.init)
            guard p.count == 2 else { continue }
            let (k, v) = (p[0], p[1])
            let f = Float(v), b = (v == "1" || v == "true")
            switch k {
            case "sharp": if let f = f { controller.update { $0.sharpness = Self.clamp(f, 0, 2) } }
            case "radius": if let f = f { controller.update { $0.sharpRadius = Self.clamp(f, 0.5, 3) } }
            case "nr": controller.update { $0.noiseReduction = b }
            case "nrlevel": if let f = f { controller.update { $0.noiseLevel = Self.clamp(f, 0, 0.05) } }
            case "lanczos": controller.update { $0.lanczos = b }
            case "batbilinear": controller.lowPowerOnBattery = b
            case "res": if let n = Int(v) { controller.forcedMode = (-1..<HPCam.modes.count).contains(n) ? n : -1 }
            case "renderer": if let r = PipelineRenderer(rawValue: v) { controller.setRenderer(r) }
            default: break
            }
        }
    }

    func postState() {
        let s = controller.settings
        let payload = String(format: "sharp=%.2f;radius=%.2f;nr=%d;nrlevel=%.3f;lanczos=%d;batbilinear=%d;renderer=%@;res=%d;frames=%d;dropped=%d;state=%@",
                             s.sharpness, s.sharpRadius, s.noiseReduction ? 1 : 0, s.noiseLevel, s.lanczos ? 1 : 0,
                             controller.lowPowerOnBattery ? 1 : 0, controller.rendererName, controller.forcedMode,
                             controller.frameCount, controller.droppedCount,
                             controller.state.replacingOccurrences(of: ";", with: ","))
        DistributedNotificationCenter.default().postNotificationName(Self.stateName, object: payload, userInfo: nil, deliverImmediately: true)
    }
}
