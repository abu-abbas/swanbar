//
//  main.swift
//  SwanBarHelper
//
//  Privileged helper, run by launchd as root on demand (MachServices). It offers the app a
//  few narrow operations over XPC and only accepts connections from the one SwanBar.app
//  build the installer trusted.
//

import Foundation
import SwanBarCore

if CommandLine.arguments.contains("--version") {
    print(HelperService.version)
    exit(0)
}

if CommandLine.arguments == [CommandLine.arguments[0], "--ota-preflight"] {
    do {
        try OTAPreflight.run()
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("SwanBar OTA preflight: \(error)\n".utf8))
        exit(1)
    }
}

if CommandLine.arguments.count >= 2 {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments.first == "--ota-install" || arguments.first == "--ota-watch" {
        do {
            if arguments.count == 2, arguments.first == "--ota-watch", let id = UUID(uuidString: arguments[1]) {
                try OTAReplacement.watchdog(id: id)
            } else if arguments.count == 2, arguments.first == "--ota-install" {
                try OTAReplacement.install(from: URL(fileURLWithPath: arguments[1], isDirectory: true))
            } else {
                throw HelperFailure("Invalid OTA coordinator arguments.")
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("SwanBar OTA: \(error)\n".utf8))
            exit(1)
        }
    }
}

let listenerDelegate = HelperListenerDelegate()
let listener = NSXPCListener(machServiceName: PrivilegedPaths.machServiceName)
listener.delegate = listenerDelegate
listener.resume()
DispatchQueue.global(qos: .utility).async { OTAReplacement.cleanupAfterWatchdog() }
// Exits again if no app connects (e.g. launchd started it for a message that was refused).
HelperService.shared.scheduleIdleExit()
RunLoop.main.run()
