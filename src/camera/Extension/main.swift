import Foundation
import CoreMediaIO

// Camera extension entry point. The extension does no capture and no GPU work:
// it only relays frames that the host app pushes into the sink stream.
let providerSource = HPProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
