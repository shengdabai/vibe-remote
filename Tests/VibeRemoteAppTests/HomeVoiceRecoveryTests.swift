import Foundation
import XCTest
@testable import VibeRemoteApp

final class HomeVoiceRecoveryTests: XCTestCase {
    func testStopReleasesBlockedSocketAndLegacyAckRestoresPause() throws {
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("vr-(UUID().uuidString.prefix(12))")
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
        def handle(conn):
            global paused
            with conn:
                q = json.loads(conn.makefile("rb").readline())
                cmd = q["command"]
                if q.get("text") == "blocked":
                    time.sleep(15)
                    return
                with state:
                    if cmd == "ask":
                        out = {"ok": not paused, "speech": "fresh reply" if not paused else ""}
                    elif cmd == "status":
                        out = {"ok": True, "paused": paused, "working": False}
                    elif cmd == "resume":
                        paused = False
                        out = {"ok": True}
                    else:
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
    }
}
