import CoreMediaIO
import Foundation

let providerSource = MosaicoProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
