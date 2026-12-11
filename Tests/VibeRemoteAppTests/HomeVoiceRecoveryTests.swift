import Foundation
import XCTest
@testable import VibeRemoteApp

final class HomeVoiceRecoveryTests: XCTestCase {
    func testStopReleasesBlockedSocketAndLegacyAckRestoresPause() throws {
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("vr-\(UUID().uuidString.prefix(12))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("test.sock")
        let server = directory.appendingPathComponent("server.py")
        let restored = directory.appendingPathComponent("restored")
        try """
        import json, os, socket, sys, threading, time
        from pathlib import Path
        paused = True
        state = threading.Lock()
        root = Path(sys.argv[2]).parent
        def handle(conn):
            global paused
            with conn:
                q = json.loads(conn.makefile("rb").readline())
                cmd = q["command"]
                if q.get("text") == "blocked":
                    time.sleep(15)
                    return
                delayed = (root / "delay").exists()
                if cmd == "resume" and delayed:
                    (root / "resuming").touch()
                    until = time.monotonic() + 1.5
                    while not (root / "release").exists() and time.monotonic() < until:
                        time.sleep(.01)
                    time.sleep(.10)
                with state:
                    if cmd == "ask":
                        out = {"ok": not paused, "speech": "fresh reply" if not paused else ""}
                    elif cmd == "status":
                        out = {"ok": True, "paused": paused, "working": False}
                    elif cmd == "resume":
                        paused = False
                        if delayed:
                            (root / "resume-completed").touch()
                        out = {"ok": True}
                    else:
                        if delayed and not (root / "resume-completed").exists():
                            (root / "wrong-order").touch()
                        paused = True
                        Path(sys.argv[2]).touch()
                        out = {"ok": True}
                conn.sendall(json.dumps(out).encode() + b"\\n")
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(sys.argv[1])
            os.chmod(sys.argv[1], 0o600)
            server.listen()
            Path(sys.argv[3]).touch()
            while True:
                conn, _ = server.accept()
                threading.Thread(target=handle, args=(conn,), daemon=True).start()
        """.write(to: server, atomically: true, encoding: .utf8)
        let ready = directory.appendingPathComponent("ready")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [server.path, socket.path, restored.path, ready.path]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let listening = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: ready.path) }, object: nil
        )
        wait(for: [listening], timeout: 5)
        guard FileManager.default.fileExists(atPath: ready.path) else { return }

        let client = HomeVoiceClient(socketPath: socket.path)
        let delivery = HomeVoiceDelivery()
        client.ask(text: "blocked", audible: false, delivery: delivery) { _, _ in
            XCTFail("cancelled request must not deliver a callback")
        }
        let sent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in delivery.wasSent }, object: nil)
        wait(for: [sent], timeout: 5)
        client.cancelPendingAsks(voiceOnly: true)

        let replacement = expectation(description: "next ask completed and previous pause restored")
        client.ask(text: "next", audible: false) { ok, speech in
            XCTAssertTrue(ok)
            XCTAssertEqual(speech, "fresh reply")
            XCTAssertTrue(FileManager.default.fileExists(atPath: restored.path))
            replacement.fulfill()
        }
        wait(for: [replacement], timeout: 5)

        // Cancel while the remote server deliberately delays applying a complete resume frame.
        try FileManager.default.removeItem(at: restored)
        try Data().write(to: directory.appendingPathComponent("delay"))
        client.ask(text: "delayed", audible: false) { _, _ in XCTFail("must not deliver cancelled reply") }
        let resuming = directory.appendingPathComponent("resuming")
        wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: resuming.path) }, object: nil
        )], timeout: 5)
        client.cancelPendingAsks(voiceOnly: true)
        try Data().write(to: directory.appendingPathComponent("release"))
        wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: restored.path) }, object: nil
        )], timeout: 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("resume-completed").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("wrong-order").path))
    }
}
