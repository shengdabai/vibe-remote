import Foundation
import XCTest
@testable import VibeRemoteApp
import VibeRemoteCore

final class BTLEServerLogMonitorTests: XCTestCase {
    func testDisconnectCannotClearUnexpectedEOFBeforeNotification() {
        let monitor = BTLEServerLogMonitor(profileInstalled: { true }, makeLogProcess: {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            return process
        })
        let notified = expectation(description: "EOF is still reported after Bluetooth disconnect")
        let delegate = LogDelegate(onStop: { notified.fulfill() })
        monitor.delegate = delegate
        XCTAssertTrue(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        // Keep the main queue's EOF callback pending until after the simulated automatic refresh.
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while monitor.activeGeneration != nil && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertNil(monitor.activeGeneration)
        monitor.stopForDisconnect()
        XCTAssertFalse(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        wait(for: [notified], timeout: 2)
        withExtendedLifetime(delegate) {}
    }

    private final class LogDelegate: BTLEServerLogMonitorDelegate {
        let onStop: () -> Void
        init(onStop: @escaping () -> Void) { self.onStop = onStop }
        func logMonitorDidStopUnexpectedly() { onStop() }
        func logMonitorDidPauseRedacted() { XCTFail("Expected EOF without a redaction") }
        func logMonitorDidDecodeButtons(_ buttons: Set<RemoteButton>, peripheralUUID: String) {
            XCTFail("The test child emits no button data")
        }
    }
}
