// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import NetworkExtension

let service = TunnelService.shared
let listener = NSXPCListener(machServiceName: SteerConstants.machService)
listener.delegate = service
listener.resume()
autoreleasepool { NEProvider.startSystemExtensionMode() }
dispatchMain()
