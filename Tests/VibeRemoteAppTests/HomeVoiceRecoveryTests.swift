import Foundation
import XCTest
@testable import VibeRemoteApp

final class HomeVoiceRecoveryTests: XCTestCase {
    func testStopReleasesBlockedSocketWithoutResumingPausedMicrophone() throws {
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("vr-\(UUID().uuidString.prefix(12))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("test.sock")
        let server = directory.appendingPathComponent("server.py")
        let mutations = directory.appendingPathComponent("mutations")
        let ready = directory.appendingPathComponent("ready")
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
                        if q.get("text") == "auth denied":
                            out = {"ok": False, "speech": " ", "error": " 权限被拒绝 ", "error_type": "PermissionError"}
                        else:
                            out = {"ok": not paused, "speech": "fresh reply" if not paused else ""}
                    elif cmd == "status":
                        out = {"ok": True, "paused": paused, "working": False}
                    elif cmd in {"resume", "pause"}:
                        paused = cmd == "pause"
                        with Path(sys.argv[2]).open("a") as log:
                            log.write(cmd + "\\n")
                        out = {"ok": True}
                    else:
                        out = {"ok": False}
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
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [server.path, socket.path, mutations.path, ready.path]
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

        let replacement = expectation(description: "next ask responds while the microphone stays paused")
        client.ask(text: "next", audible: false) { ok, speech in
            XCTAssertFalse(ok)
            XCTAssertTrue(speech.contains("手动恢复"))
            replacement.fulfill()
        }
        wait(for: [replacement], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mutations.path))

        let authDenied = expectation(description: "the server's explicit error survives a paused microphone")
        client.ask(text: "auth denied", audible: false) { ok, speech in
            XCTAssertFalse(ok)
            XCTAssertEqual(speech, "权限被拒绝")
            authDenied.fulfill()
        }
        wait(for: [authDenied], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mutations.path))

        let manualResume = expectation(description: "explicit resume accepts a legacy ack")
        client.toggleFarFieldPause { ok, paused in
            XCTAssertTrue(ok)
            XCTAssertFalse(paused)
            manualResume.fulfill()
        }
        wait(for: [manualResume], timeout: 5)
        XCTAssertEqual(try String(contentsOf: mutations, encoding: .utf8), "resume\n")

        let answered = expectation(description: "an explicitly resumed daemon answers")
        client.ask(text: "after manual resume", audible: false) { ok, speech in
            XCTAssertTrue(ok)
            XCTAssertEqual(speech, "fresh reply")
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        XCTAssertEqual(try String(contentsOf: mutations, encoding: .utf8), "resume\n")
    }
}
