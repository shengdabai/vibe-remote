import Foundation
import IOKit.hid
import VibeRemoteCore

public protocol HIDInputMonitorDelegate: AnyObject {
    func hidDidMatchDevice(name: String, hidVersion: Int?, locationID: Int?, descriptor: Data?)
    func hidDidReceiveButtons(_ buttons: Set<RemoteButton>, reportID: UInt32, byteCount: Int, eventTimestamp: TimeInterval)
    func hidDidFailExclusiveSeize(status: IOReturn)
}

/// Exclusive-seize (when enrolled) or read-only IOHIDManager monitor for G9N9N (VID 0x18D1 / PID 0x9450).
/// Tracks per-device layouts, verifies per-device seize status, and restricts reports to one enrolled `locationID`.
public final class HIDInputMonitor {
    public weak var delegate: HIDInputMonitorDelegate?
    public var enrolledLocationID: Int?
    public var requireEnrolledLocationID: Bool = true
    public private(set) var isSeizeRequested: Bool = false
    public private(set) var isSeized: Bool = false

    private var manager: IOHIDManager?
    private var observationLock: HIDObservationLock?
    private var deviceLayouts: [UInt: (layout: G9N9NReportLayout, locationID: Int?, seized: Bool)] = [:]
    private var isOpening: Bool = false
    private var openSeizeFailureStatus: IOReturn?

    private func hasConfirmedSeizedEnrolledDevice() -> Bool {
        guard let enrolled = enrolledLocationID else { return false }
        return deviceLayouts.values.contains { $0.locationID == enrolled && $0.seized }
    }

    public init() {}

    deinit {
        stop()
    }

    public func start() -> Bool {
        guard manager == nil else { return true }
        if requireEnrolledLocationID && enrolledLocationID == nil {
            // Never open or seize any HID remote until an enrolled native locationID is configured.
            return false
        }
        guard let lock = HIDObservationLock.acquire() else { return false }
        defer { withExtendedLifetime(lock) {} }
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        var match: [String: Any] = [
            kIOHIDVendorIDKey: G9N9NProtocol.vendorID,
            kIOHIDProductIDKey: G9N9NProtocol.productID
        ]
        if let enrolled = enrolledLocationID {
            match[kIOHIDLocationIDKey] = enrolled
        }
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, result, _, device in
            guard let context else { return }
            let me = Unmanaged<HIDInputMonitor>.fromOpaque(context).takeUnretainedValue()
            me.handleMatched(device: device, openResult: result)
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { context, _, _, device in
            guard let context else { return }
            let me = Unmanaged<HIDInputMonitor>.fromOpaque(context).takeUnretainedValue()
            let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
            me.deviceLayouts.removeValue(forKey: key)
            me.isSeized = me.hasConfirmedSeizedEnrolledDevice()
        }, ctx)

        IOHIDManagerRegisterInputReportCallback(mgr, { context, _, sender, _, reportID, report, reportLength in
            guard let context, let sender, reportLength > 0 else { return }
            let me = Unmanaged<HIDInputMonitor>.fromOpaque(context).takeUnretainedValue()
            let key = UInt(bitPattern: sender)
            let data = Data(bytes: report, count: reportLength)
            me.handleReport(deviceKey: key, reportID: reportID, data: data, timestamp: ProcessInfo.processInfo.systemUptime)
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        isOpening = true
        openSeizeFailureStatus = nil
        deviceLayouts.removeAll()
        isSeized = false
        isSeizeRequested = false
        let status: IOReturn
        if enrolledLocationID != nil {
            status = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        } else {
            status = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        isOpening = false
        guard status == kIOReturnSuccess, openSeizeFailureStatus == nil else {
            teardownManager(mgr)
            deviceLayouts.removeAll()
            isSeized = false
            isSeizeRequested = false
            return false
        }
        isSeizeRequested = (enrolledLocationID != nil)
        isSeized = hasConfirmedSeizedEnrolledDevice()
        manager = mgr
        observationLock = lock
        return true
    }

    public func stop() {
        isSeized = false
        isSeizeRequested = false
        isOpening = false
        openSeizeFailureStatus = nil
        guard let mgr = manager else { return }
        teardownManager(mgr)
        manager = nil
        observationLock = nil
        deviceLayouts.removeAll()
    }

    private func teardownManager(_ mgr: IOHIDManager) {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, nil, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, nil, ctx)
        IOHIDManagerRegisterInputReportCallback(mgr, nil, ctx)
        IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    private func handleMatched(device: IOHIDDevice, openResult: IOReturn) {
        let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        let locationID = IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int
        if enrolledLocationID != nil && openResult != kIOReturnSuccess {
            deviceLayouts.removeValue(forKey: key)
            isSeized = hasConfirmedSeizedEnrolledDevice()
            if isOpening {
                openSeizeFailureStatus = openResult
            } else {
                isSeizeRequested = false
                DispatchQueue.main.async { [weak self] in
                    self?.delegate?.hidDidFailExclusiveSeize(status: openResult)
                }
            }
            return
        }
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "Chromecast Remote"
        let version = IOHIDDeviceGetProperty(device, kIOHIDVersionNumberKey as CFString) as? Int
        let descriptor = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data
        let layout = G9N9NProtocol.detectLayout(descriptor: descriptor)
        let entrySeized = (enrolledLocationID != nil) && (locationID == enrolledLocationID) && (openResult == kIOReturnSuccess)
        deviceLayouts[key] = (layout, locationID, entrySeized)
        isSeized = hasConfirmedSeizedEnrolledDevice()
        delegate?.hidDidMatchDevice(name: name, hidVersion: version, locationID: locationID, descriptor: descriptor)
    }

    private func handleReport(deviceKey: UInt, reportID: UInt32, data: Data, timestamp: TimeInterval) {
        guard let entry = deviceLayouts[deviceKey] else { return }
        if requireEnrolledLocationID {
            guard let enrolled = enrolledLocationID, entry.locationID == enrolled, entry.seized else {
                return
            }
        } else if let enrolled = enrolledLocationID {
            guard entry.locationID == enrolled, entry.seized else {
                return
            }
        }
        guard let pressed = G9N9NProtocol.decodeReport(
            reportID: reportID,
            data: data,
            layout: entry.layout,
            payloadOnly: false
        ) else {
            return
        }
        delegate?.hidDidReceiveButtons(pressed, reportID: reportID, byteCount: data.count, eventTimestamp: timestamp)
    }
}
