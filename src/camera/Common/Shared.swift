// Shared constants for the host app and the camera extension.
import Foundation
import CoreMedia

enum HPCam {
    static let hostBundleID = "local.hp.CoreMonitor"
    static let extensionBundleID = "local.hp.CoreMonitor.camera"
    static let appGroup = "group.com.hp5mphd.vcam"
    static let deviceName = "HP 5MP HD"
    // Fixed so apps keep remembering the camera selection across reinstalls.
    static let deviceUID = "5C1F3D2A-7B0E-4C6A-9D58-2E4B8A1F6C03"
    static let sourceStreamID = "5C1F3D2A-7B0E-4C6A-9D58-2E4B8A1F6C04"
    static let sinkStreamID = "5C1F3D2A-7B0E-4C6A-9D58-2E4B8A1F6C05"
    // Custom property on the source stream: "run=<0|1>;fmt=<index>".
    static let statusPropertyKey = "4cc_hpst_glob_0000"
    static let statusSelector: UInt32 = 0x6870_7374 // 'hpst'
    static let fps: Int32 = 30

    struct Mode {
        let width: Int32
        let height: Int32
        var label: String { "\(width)x\(height)" }
    }
    // Index 0 is the default format advertised to clients.
    static let modes: [Mode] = [Mode(width: 1920, height: 1080), Mode(width: 2560, height: 1440),
                                     // 4K: Lanczos upscale of the native 2560x1440 16:9 crop (x1.5), no extra sensor detail.
                                     Mode(width: 3840, height: 2160)]

    struct Status: Equatable {
        var running = false
        var formatIndex = 0
        var encoded: String { "run=\(running ? 1 : 0);fmt=\(formatIndex)" }
        static func parse(_ s: String) -> Status? {
            var st = Status()
            var seen = 0
            for part in s.split(separator: ";") {
                let kv = part.split(separator: "=")
                guard kv.count == 2, let v = Int(kv[1]) else { continue }
                if kv[0] == "run" { st.running = v != 0; seen += 1 }
                if kv[0] == "fmt" { st.formatIndex = max(0, min(v, HPCam.modes.count - 1)); seen += 1 }
            }
            return seen == 2 ? st : nil
        }
    }
}
