import CoreFoundation
import Foundation
import IOKit.hid

private let vendorID = 0x3434
private let productID = 0xD026
private let usagePage = 0xFF60
private let usage = 0x61
private let reportLength = 32
private let activeInterval: TimeInterval = 0.5
private let idleInterval: TimeInterval = 1
private let reconnectInterval: TimeInterval = 2

private struct NapeStatus: Equatable {
    let orientation: Int
    let dpi: Int
}

private enum WatchState: Equatable {
    case available(NapeStatus)
    case unavailable(String)
}

private final class NapeHIDReader {
    let device: IOHIDDevice
    let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: reportLength)
    var expectedCommand: UInt8 = 0
    var response: [UInt8]?

    init(device: IOHIDDevice) {
        self.device = device
    }

    deinit {
        reportBuffer.deallocate()
    }

    func start() -> IOReturn {
        let status = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard status == kIOReturnSuccess else { return status }

        let mode = CFRunLoopMode.defaultMode!
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), mode.rawValue)
        IOHIDDeviceRegisterInputReportCallback(
            device,
            reportBuffer,
            reportLength,
            inputReportCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        return status
    }

    func stop() {
        let mode = CFRunLoopMode.defaultMode!
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), mode.rawValue)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func query(_ command: UInt8, argument: UInt8? = nil) -> [UInt8]? {
        var request = [UInt8](repeating: 0, count: reportLength)
        request[0] = 0xA7
        request[1] = command
        if let argument {
            request[2] = argument
        }
        expectedCommand = command
        response = nil

        let status = request.withUnsafeBufferPointer { buffer in
            IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeOutput,
                CFIndex(0),
                buffer.baseAddress!,
                reportLength
            )
        }
        guard status == kIOReturnSuccess else { return nil }

        let deadline = Date().addingTimeInterval(1)
        while response == nil && Date() < deadline {
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode!, 0.1, true)
        }
        return response
    }
}

private final class NapeSession {
    let manager: IOHIDManager
    let reader: NapeHIDReader

    init(manager: IOHIDManager, reader: NapeHIDReader) {
        self.manager = manager
        self.reader = reader
    }

    deinit {
        reader.stop()
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func readOrientation() -> Int? {
        guard let reply = reader.query(32) else { return nil }
        return Int(reply[2] % 8) * 45
    }

    func readDPI() -> Int? {
        guard let slotReply = reader.query(33) else { return nil }
        let slot = slotReply[2]
        guard let dpiReply = reader.query(36, argument: slot) else { return nil }
        return Int(dpiReply[2]) | (Int(dpiReply[3]) << 8)
    }

    func readStatus() -> NapeStatus? {
        guard let orientation = readOrientation(), let dpi = readDPI() else { return nil }
        return NapeStatus(orientation: orientation, dpi: dpi)
    }
}

private func inputReportCallback(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    type: IOHIDReportType,
    reportID: UInt32,
    report: UnsafeMutablePointer<UInt8>,
    reportLength: CFIndex
) {
    guard result == kIOReturnSuccess,
          type == kIOHIDReportTypeInput,
          let context,
          reportLength >= 4 else { return }

    let reader = Unmanaged<NapeHIDReader>.fromOpaque(context).takeUnretainedValue()
    guard report[0] == 0xA7, report[1] == reader.expectedCommand else { return }
    reader.response = Array(UnsafeBufferPointer(start: report, count: reportLength))
    CFRunLoopStop(CFRunLoopGetCurrent())
}

private func makeSession() -> NapeSession? {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let matching: [String: Any] = [
        kIOHIDVendorIDKey as String: vendorID,
        kIOHIDProductIDKey as String: productID,
        kIOHIDPrimaryUsagePageKey as String: usagePage,
        kIOHIDPrimaryUsageKey as String: usage,
    ]
    IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
    guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
        return nil
    }
    guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
          let device = devices.first else {
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        return nil
    }

    let reader = NapeHIDReader(device: device)
    guard reader.start() == kIOReturnSuccess else {
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        return nil
    }
    return NapeSession(manager: manager, reader: reader)
}

private func triggerSketchyBar(_ state: WatchState) {
    let configuredPath = ProcessInfo.processInfo.environment["SKETCHYBAR_BIN"]
    let candidates = [configuredPath, "/opt/homebrew/bin/sketchybar", "/usr/local/bin/sketchybar"]
        .compactMap { $0 }
    guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
        return
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    switch state {
    case let .available(status):
        process.arguments = [
            "--trigger", "nape_status_changed",
            "STATUS=ok",
            "ORIENTATION=\(status.orientation)",
            "DPI=\(status.dpi)",
        ]
    case let .unavailable(message):
        process.arguments = [
            "--trigger", "nape_status_changed",
            "STATUS=unavailable",
            "MESSAGE=\(message)",
        ]
    }
    try? process.run()
    process.waitUntilExit()
}

private func runOnce() {
    guard let session = makeSession() else {
        print("Nape: device not found")
        return
    }
    guard let status = session.readStatus() else {
        print("Nape: query failed")
        return
    }
    print("OK: \(status.orientation)° | \(status.dpi) DPI")
}

private func watch() -> Never {
    var lastState: WatchState?

    while true {
        guard let session = makeSession() else {
            let state = WatchState.unavailable("device not found")
            if state != lastState {
                triggerSketchyBar(state)
                lastState = state
            }
            Thread.sleep(forTimeInterval: reconnectInterval)
            continue
        }

        guard var status = session.readStatus() else {
            Thread.sleep(forTimeInterval: reconnectInterval)
            continue
        }

        var state = WatchState.available(status)
        if state != lastState {
            triggerSketchyBar(state)
            lastState = state
        }

        // Back off orientation reads after five stable seconds, without
        // stretching the existing two-second DPI check interval.
        var activeUntil = ProcessInfo.processInfo.systemUptime + 5
        var nextDPI = ProcessInfo.processInfo.systemUptime + 2
        while let orientation = session.readOrientation() {
            status = NapeStatus(orientation: orientation, dpi: status.dpi)
            let now = ProcessInfo.processInfo.systemUptime

            if now >= nextDPI {
                nextDPI = now + 2
                guard let dpi = session.readDPI() else { break }
                status = NapeStatus(orientation: status.orientation, dpi: dpi)
            }

            state = WatchState.available(status)
            if state != lastState {
                triggerSketchyBar(state)
                lastState = state
                activeUntil = now + 5
            }
            Thread.sleep(forTimeInterval: now < activeUntil ? activeInterval : idleInterval)
        }

        // A query failure does not necessarily mean the USB device was removed.
        // Reconnect and only hide the item when device discovery itself fails.
        Thread.sleep(forTimeInterval: reconnectInterval)
    }
}

if CommandLine.arguments.dropFirst().contains("--watch") {
    watch()
} else {
    runOnce()
}
