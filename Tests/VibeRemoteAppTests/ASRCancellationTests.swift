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

    func testLongAudioUsesPrivateTempWAVAndCleansUpAfterCompletion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("wav_worker.py")
        try """
        import json, sys, wave
        while True:
            line = sys.stdin.readline()
            if not line:
                break
            req = json.loads(line)
            if req["cmd"] == "transcribe_wav":
                wav_path = req["wav_path"]
                with wave.open(wav_path, "rb") as wf:
                    frames = wf.getnframes()
                    sr = wf.getframerate()
                print(json.dumps({"v": 1, "id": req["id"], "ok": True, "text": f"{wav_path}|{frames}|{sr}"}), flush=True)
            else:
                print(json.dumps({"v": 1, "id": req["id"], "ok": True, "text": "pcm"}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)

        let client = ASRWorkerClient(pythonPath: "/usr/bin/python3", workerScriptPath: script.path,
                                     modelDirPath: directory.path, requestTimeoutSeconds: 15)
        defer { client.stop() }
        let sampleCount = 16_000 * 31
        let samples = [Int16](repeating: 0, count: sampleCount)
        let done = expectation(description: "long wav transcribed")
        var observedPath: String?
        client.transcribe(pcm16Samples: samples, sampleRate: 16_000) { resp in
            XCTAssertTrue(resp.ok)
            let parts = (resp.text ?? "").split(separator: "|").map(String.init)
            XCTAssertEqual(parts.count, 3)
            if parts.count == 3 {
                observedPath = parts[0]
                XCTAssertEqual(parts[1], "\(sampleCount)")
                XCTAssertEqual(parts[2], "16000")
            }
            done.fulfill()
        }
        wait(for: [done], timeout: 15)
        if let wavPath = observedPath {
            XCTAssertFalse(FileManager.default.fileExists(atPath: wavPath), "Temporary WAV file should be deleted after transcription")
        }
    }

    func testWarmupSkippedWhileTranscriptionIsInProgress() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("busy_worker.py")
        try """
        import json, sys, time
        warmups = 0
        while True:
            line = sys.stdin.readline()
            if not line:
                break
            req = json.loads(line)
            if req["cmd"] == "warmup":
                warmups += 1
                print(json.dumps({"v": 1, "id": req["id"], "ok": True, "model_loaded": True}), flush=True)
            elif req["cmd"] == "transcribe_pcm":
                time.sleep(0.6)
                print(json.dumps({"v": 1, "id": req["id"], "ok": True, "text": f"ok:{warmups}"}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)

        let client = ASRWorkerClient(pythonPath: "/usr/bin/python3", workerScriptPath: script.path,
                                     modelDirPath: directory.path, requestTimeoutSeconds: 0.3)
        defer { client.stop() }
        let done = expectation(description: "long transcription survives warmup call")
        client.transcribe(pcm16Samples: [0, 0], sampleRate: 16_000) { resp in
            XCTAssertTrue(resp.ok, "Expected transcription to succeed, got error=\(resp.error ?? "nil")")
            XCTAssertEqual(resp.text, "ok:0")
            done.fulfill()
        }
        // Calling warmup while a transcription is active must be a no-op and never time out / kill the worker
        client.warmup()
        wait(for: [done], timeout: 10)
    }
}
