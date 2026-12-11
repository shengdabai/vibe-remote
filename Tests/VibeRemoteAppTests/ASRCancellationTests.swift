import Foundation
import XCTest
@testable import VibeRemoteApp

final class ASRCancellationTests: XCTestCase {
    func testCancellingUnresponsiveWorkerAllowsNextTranscription() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("worker.py")
        let marker = directory.appendingPathComponent("received")
        try """
        import json, sys, time
        from pathlib import Path
        seen = Path(sys.argv[2]) / "received"
        for line in sys.stdin:
            req = json.loads(line)
            if req["cmd"] != "transcribe_pcm":
                continue
            if not seen.exists():
                seen.touch()
                time.sleep(20)
            print(json.dumps({"v": 1, "id": req["id"], "ok": True, "text": "fresh result"}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let client = ASRWorkerClient(pythonPath: "/usr/bin/python3", workerScriptPath: script.path,
                                     modelDirPath: directory.path, requestTimeoutSeconds: 15)
        defer { client.stop() }
        let cancelled = expectation(description: "first request cancelled")
        client.transcribe(pcm16Samples: [0, 0]) {
            XCTAssertEqual($0.error, "worker-stopped")
            cancelled.fulfill()
        }
        let received = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: marker.path) }, object: nil
        )
        wait(for: [received], timeout: 5)
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        client.stop()
        let next = expectation(description: "replacement worker answers")
        client.transcribe(pcm16Samples: [0, 0]) {
            XCTAssertTrue($0.ok)
            XCTAssertEqual($0.text, "fresh result")
            next.fulfill()
        }
        wait(for: [cancelled, next], timeout: 5)
    }
}
