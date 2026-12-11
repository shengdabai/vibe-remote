import XCTest
@testable import VibeRemoteApp

final class VoiceDeliveryTests: XCTestCase {
    func testStopBeforeNextWriteDoesNotSendRemainder() {
        let gate = HomeVoiceWriteGate()
        let delivery = HomeVoiceDelivery()
        let token = gate.snapshot()
        XCTAssertEqual(gate.send(token, remaining: 8, delivery: delivery, write: { 3 }), 3)
        XCTAssertFalse(delivery.wasSent)
        gate.cancel()
        XCTAssertNil(gate.send(token, remaining: 5, delivery: delivery) {
            XCTFail("A cancelled partial line must never reach the socket")
            return 5
        })
        XCTAssertFalse(delivery.wasSent)
    }

    func testCompletedFrameIsRecordedBeforeStopCanReturn() {
        let gate = HomeVoiceWriteGate()
        let delivery = HomeVoiceDelivery()
        XCTAssertEqual(gate.send(gate.snapshot(), remaining: 8, delivery: delivery, write: { 8 }), 8)
        gate.cancel()
        XCTAssertTrue(delivery.wasSent)
    }

    func testCodexBinaryCanBeFoundOnlyOnInheritedPath() {
        let path = "/isolated/test-bin/codex"
        let resolved = CodexVoiceClient.resolveCodexBinaryPath(
            environment: ["PATH": "/isolated/test-bin:/bin"], home: "/isolated/user",
            isExecutable: { $0 == path }
        )
        XCTAssertEqual(resolved, path)
    }
}
