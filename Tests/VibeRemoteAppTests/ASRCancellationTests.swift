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
        while True:
            line = sys.stdin.readline()
            if not line:
                break
            req = json.loads(line)
            if req["cmd"] != "transcribe_pcm":
                continue
            if not seen.exists():
                seen.touch()
                time.sleep(20)
            print(json.dumps({"v": 1, "id": req["id"], "ok": True, "text": "fresh result"}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let client = ASRWorkerClient(pythonPath: "/usr/bin/python3", workerScriptPath: script.path,
                                     modelDirPath: directory.path, requestTimeoutSeconds: 20)
        defer { client.stop() }
        let cancelled = expectation(description: "first request cancelled")
        var unexpectedError: String?
        client.transcribe(pcm16Samples: [0, 0]) {
            if $0.error != "worker-stopped" {
                unexpectedError = $0.error ?? "ok"
            }
            XCTAssertEqual($0.error, "worker-stopped")
            cancelled.fulfill()
        }
        // Poll on a short 20ms interval instead of XCTNSPredicateExpectation's ~1s polling,
        // with a generous budget for cold /usr/bin/python3 (xcrun shim) launch on CI VMs.
        let markerDeadline = Date().addingTimeInterval(15.0)
        while !FileManager.default.fileExists(atPath: marker.path),
              unexpectedError == nil,
              Date() < markerDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertNil(unexpectedError, "Worker failed before receiving first request: \(unexpectedError ?? "")")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "Timed out waiting for ASR stub worker to receive first request")
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        client.stop()
        let next = expectation(description: "replacement worker answers")
        client.transcribe(pcm16Samples: [0, 0]) {
            XCTAssertTrue($0.ok)
            XCTAssertEqual($0.text, "fresh result")
            next.fulfill()
        }
        wait(for: [cancelled, next], timeout: 15)
    }
}
