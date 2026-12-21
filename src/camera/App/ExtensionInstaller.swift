// Activates / deactivates / queries the embedded camera system extension (run as: HP5MPHD --activate | --deactivate | --status).
import Foundation
import SystemExtensions

final class ExtensionInstaller: NSObject, OSSystemExtensionRequestDelegate {
    enum Action { case activate, deactivate, status }
    private let action: Action
    private let done: (Int32) -> Void

    init(action: Action, done: @escaping (Int32) -> Void) {
        self.action = action
        self.done = done
    }

    func start() {
        let id = HPCam.extensionBundleID
        let req: OSSystemExtensionRequest
        switch action {
        case .activate: req = .activationRequest(forExtensionWithIdentifier: id, queue: .main)
        case .deactivate: req = .deactivationRequest(forExtensionWithIdentifier: id, queue: .main)
        case .status: req = .propertiesRequest(forExtensionWithIdentifier: id, queue: .main)
        }
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
        print("submitted \(action) request for \(id)")
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        print("replacing installed extension \(existing.bundleShortVersion) (\(existing.bundleVersion)) with \(ext.bundleShortVersion) (\(ext.bundleVersion))")
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        print("NEEDS USER APPROVAL: open System Settings > General > Login Items & Extensions > Camera Extensions (or Privacy & Security) and allow \"HP 5MP HD\".")
        print("waiting for approval (Ctrl-C to stop waiting; the request stays pending)...")
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        switch result {
        case .completed: print("done: completed")
        case .willCompleteAfterReboot: print("done: will complete after reboot")
        @unknown default: print("done: result \(result.rawValue)")
        }
        done(0)
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let e = error as NSError
        print("FAILED: \(e.domain) code \(e.code): \(e.localizedDescription)")
        done(1)
    }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        if properties.isEmpty { print("status: extension not installed") }
        for p in properties {
            print("status: \(p.bundleIdentifier) v\(p.bundleShortVersion) (\(p.bundleVersion)) enabled=\(p.isEnabled) awaitingUserApproval=\(p.isAwaitingUserApproval) uninstalling=\(p.isUninstalling)")
        }
        done(0)
    }
}
