import XCTest
@testable import VibeRemoteApp
import VibeRemoteCore

final class VoiceFeedbackTests: XCTestCase {
    func testFarFieldSuppressionEncodesABooleanAndRetainsLegacyCommand() throws {
        let encoded = try JSONSerialization.data(withJSONObject: HomeVoiceClient.standDownRequest)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(payload["command"] as? String, "stand_down")
        XCTAssertEqual(payload["suppress_only"] as? Bool, true)
    }

    func testLocalIntentsAvoidChatAndOtherTargetsStaySeparate() {
        for text in ["给我放音乐。","给我放一首韩红的歌", "打开飞书", "把备忘录移到竖屏",
                     "切到下一首", "继续播放音乐", "在本机打开日历", "交给 Codex 处理：整理今天的草稿"] {
            XCTAssertTrue(VoiceRoute.usesLocalTools(text, target: .localMac), text)
        }
        for text in ["今天几号", "解释 Swift 的类型", "问Codex：如何播放音乐", "为什么打不开飞书"] {
            XCTAssertFalse(VoiceRoute.usesLocalTools(text, target: .localMac), text)
        }
    }

    func testQuestionsAndExplicitCodexRequestsUseQuestionLane() {
        XCTAssertNil(VoiceRoute.explicitCodexPrompt("去备忘录输入：付款了吗？"))
        XCTAssertTrue(VoiceRoute.hasTargetedLiteralInput("先输入格式，然后去未知软件输入：付款了吗？"))
        XCTAssertFalse(VoiceRoute.hasTargetedLiteralInput("解释在备忘录输入：内容"))
        XCTAssertEqual(VoiceRoute.explicitCodexPrompt("问Codex，帮我总结今天改了什么"), "帮我总结今天改了什么")
        XCTAssertTrue(VoiceRoute.isQuestion("打开飞书可以吗？"))
        XCTAssertFalse(VoiceRoute.usesLocalTools("帮我查明天日程", target: .localMac))
        for singleRefusal in ["不要播放音乐，", "别帮我打开飞书。", "不要在本机打开日历？！"] {
            XCTAssertTrue(VoiceRoute.declinesAction(singleRefusal))
        }
        XCTAssertFalse(VoiceRoute.declinesAction("别忘了播放音乐"))
        for compound in ["不要打开电视，然后打开备忘录", "不要打开电视，关掉空调",
                         "不要打开电视，切到备用手机", "不要打开电视，去备忘录输入：付款了吗？"] {
            XCTAssertFalse(VoiceRoute.declinesAction(compound))
        }
    }

    func testHomeVoiceSilenceAndDiagnostics() {
        for response: [String: Any] in [
            ["ok": true, "speech": "", "action": "busy"],
            ["ok": true, "speech": "", "action": "stand_down"],
            ["ok": true, "speech": "", "action": "adjust_done"],
            ["ok": true, "speech": "", "action": "system"],
            ["ok": true, "speech": "画面已关闭", "intentional_silence": true]
        ] {
            XCTAssertTrue(HomeVoiceClient.feedback(for: response).silent)
        }
        let failed = HomeVoiceClient.feedback(for: ["ok": false, "error": "internal_status"])
        XCTAssertFalse(failed.silent)
        XCTAssertFalse(failed.checkPaused)
        XCTAssertTrue(failed.speech.isEmpty)
        XCTAssertFalse(HomeVoiceClient.feedback(for: ["ok": false, "error_type": "ActionError"]).checkPaused)
        XCTAssertTrue(HomeVoiceClient.feedback(for: ["ok": false, "speech": ""]).checkPaused)
        let ordinary = HomeVoiceClient.feedback(for: ["ok": true, "speech": "已打开日历。"])
        XCTAssertFalse(ordinary.silent)
        XCTAssertEqual(ordinary.speech, "已打开日历。")
    }

    func testExplicitChineseVoiceAndNoOptionInjection() {
        XCTAssertEqual(CodexVoiceClient.speechArguments, ["-v", "Tingting", "-r", "190"])
        XCTAssertEqual(CodexVoiceClient.spokenLine("-o /tmp/file\n好了"), "-o /tmp/file 好了")
        XCTAssertFalse(CodexVoiceClient.spokenLine("[[slnc 90000]]你好").contains("[["))
        XCTAssertLessThanOrEqual(CodexVoiceClient.spokenLine(String(repeating: "字", count: 1000)).count, 160)
    }
}

extension VoiceFeedbackTests {
    func testLocalPlayerAliasesAndExactOutputQuery() {
        for text in ["帮我换首歌。", "请停一下", "停掉音乐。", "前一首", "帮我切回上一首"] {
            XCTAssertTrue(VoiceRoute.usesLocalTools(text, target: .localMac), text)
        }
        for text in ["现在声音从哪里播放的？", "声音是从哪个设备播放的", "现在声音从哪出来"] {
            XCTAssertTrue(VoiceRoute.isOutputQuery(text))
        }
        for text in ["现在声音从哪里播放的？然后暂停", "解释声音从哪里播放的", "不要切到耳机", "怎么换首歌？"] {
            XCTAssertFalse(VoiceRoute.isOutputQuery(text))
        }
        XCTAssertFalse(VoiceRoute.usesLocalTools("帮我换首歌？", target: .localMac))
    }

    func testDispatchBoundaries() {
        let other = RemoteControlTarget.device(id: "phone", name: "手机", kind: "phone")
        for text in ["不要播放音乐", "别帮我打开飞书", "不要在本机打开日历"] {
            XCTAssertTrue(VoiceRoute.declinesAction(text))
            XCTAssertFalse(VoiceRoute.beforeDevice(text, target: .localMac))
        }
        for text in ["你知道播放音乐有什么好处吗", "请告诉我为什么电脑屏幕会闪", "播放音乐是什么意思？"] {
            XCTAssertTrue(VoiceRoute.isQuestion(text))
            XCTAssertFalse(VoiceRoute.usesLocalTools(text, target: .localMac))
        }
        XCTAssertTrue(VoiceRoute.beforeDevice("播放一首歌", target: .localMac))
        XCTAssertFalse(VoiceRoute.beforeDevice("播放一首歌", target: other))
        XCTAssertFalse(VoiceRoute.beforeDevice("手机播放音乐", target: .localMac))
        XCTAssertFalse(VoiceRoute.beforeDevice("打开备忘录，然后输入买牛奶", target: .localMac))
        XCTAssertTrue(VoiceRoute.beforeDevice("打开备忘录然后把这句话提炼成三点", target: .localMac))
    }

    func testIdleExitDoesNotKillWorkAndNextRequestRestarts() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appendingPathComponent("asr.py")
        try """
        import os, json, sys, time
        for line in sys.stdin:
            req = json.loads(line)
            if req['cmd'] == 'shutdown':
                break
            if req['cmd'] == 'transcribe_pcm':
                time.sleep(1.0)
            print(json.dumps(dict(id=req['id'], v=1, ok=True, text=str(os.getpid()))), flush=True)
        """.write(to: stub, atomically: true, encoding: .utf8)
        let client = ASRWorkerClient(pythonPath: "/usr/bin/python3", workerScriptPath: stub.path,
                                     modelDirPath: folder.path, idleUnloadSeconds: 0.6)
        defer { client.stop() }
        var pid: String?
        let started = expectation(description: "running")
        client.ping { first in
            XCTAssertTrue(first.ok)
            pid = first.text
            started.fulfill()
        }
        wait(for: [started], timeout: 10)
        let completed = expectation(description: "request outlasts idle interval")
        client.transcribe(pcm16Samples: [0, 0]) { reply in
            XCTAssertTrue(reply.ok)
            XCTAssertEqual(reply.text, pid)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 10)
        let oldPID = try XCTUnwrap(pid.flatMap(Int32.init))
        let until = Date().addingTimeInterval(4)
        while Date() < until && kill(oldPID, 0) == 0 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        }
        XCTAssertNotEqual(kill(oldPID, 0), 0)
        let restarted = expectation(description: "new process")
        client.ping { reply in
            XCTAssertTrue(reply.ok)
            XCTAssertNotEqual(reply.text, pid)
            restarted.fulfill()
        }
        wait(for: [restarted], timeout: 10)
    }

    func testFeedbackCannotDetachAnActiveLogRequestFromCancellation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appendingPathComponent("ask.py")
        let pidFile = folder.appendingPathComponent("pid")
        try """
        import pathlib, os, time
        pathlib.Path(__file__).with_name("pid").write_text(str(os.getpid()))
        time.sleep(15)
        """.write(to: stub, atomically: true, encoding: .utf8)
        let client = CodexVoiceClient(scriptPathOverride: stub.path)
        defer { client.cancelPendingAsks() }
        client.ask(text: "example", audible: false, logGeneration: 7) { _, _ in
            XCTFail("Cancelled work returned")
        }
        let deadline = Date().addingTimeInterval(8)
        var pid: Int32?
        while pid == nil && Date() < deadline {
            pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap(Int32.init)
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        let child = try XCTUnwrap(pid)
        client.speakFeedback("测试", launchGate: { _ in false })
        client.cancelLogWork(through: 7)
        let until = Date().addingTimeInterval(3)
        while kill(child, 0) == 0 && Date() < until {
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        }
        XCTAssertNotEqual(kill(child, 0), 0)
        XCTAssertFalse(client.hasActiveWork)
    }
}

extension VoiceFeedbackTests {
    func testBackendSelectionAndRedactedMultiActionReceipts() {
        let safe = "语音未发送。请确认本机使用内置 Codex 登录，或为语音明确启用内置登录。"
        XCTAssertEqual(VoiceRoute.codexFeedback(ok: false, speech: safe), safe)
        XCTAssertNotEqual(VoiceRoute.codexFeedback(ok: false, speech: "内部诊断"), "内部诊断")
        for useCodex in [false, true] {
            XCTAssertEqual(VoiceRoute.shouldAskCodex(explicit: false, defaultCodex: useCodex, outputQuery: false,
                                                     question: true, localTools: false), useCodex)
            XCTAssertTrue(VoiceRoute.shouldAskCodex(explicit: true, defaultCodex: useCodex, outputQuery: false,
                                                    question: true, localTools: false))
            XCTAssertFalse(VoiceRoute.shouldAskCodex(explicit: false, defaultCodex: useCodex, outputQuery: true,
                                                     question: true, localTools: true))
            XCTAssertFalse(VoiceRoute.shouldAskCodex(explicit: false, defaultCodex: useCodex, outputQuery: false,
                                                     question: false, localTools: true))
        }
        let result = DeviceControlResult(ok: false, matched: true, speech: "已切换。剪贴板恢复失败，私密正文",
                                         spoken: "已切换；输入失败，请查看界面")
        let feedback = VoiceRoute.deviceFeedback(result, switched: "已切换")
        XCTAssertTrue(feedback.hud.contains("剪贴板恢复失败"))
        XCTAssertEqual(feedback.speech, result.spoken)
        let missing = DeviceControlResult(ok: false, matched: true, speech: "私密正文")
        XCTAssertFalse(VoiceRoute.deviceFeedback(missing, switched: "已切换").speech.contains("私密正文"))
        XCTAssertNil(ActionPolicyEngine.extractDictateCommand(from: "帮我输入法切换到英文"))
        XCTAssertNil(ActionPolicyEngine.extractDictateCommand(from: "帮我输入法怎么切？"))
        XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "帮我输入：法切换到英文"), "法切换到英文")
        XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "帮我输入法律常识"), "法律常识")
    }
}

extension VoiceFeedbackTests {
    func testMethodDiscussionAndLiteralWriting() {
        for phrase in ["法治建设", "法庭", "法学专业", "法式面包", "法律常识", "法官的工作是什么？"] {
            XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "帮我输入" + phrase), phrase)
        }
        for instruction in ["输入法切换：中文", "输入法的设置在哪？", "输入法怎么换", "输入法改成英文",
                            "输入法打不开", "输入法换成拼音", "输入法设置", "输入法，切换到英文"] {
            XCTAssertNil(ActionPolicyEngine.extractDictateCommand(from: "帮我" + instruction))
        }
        XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "帮我输入：法切换：中文"), "法切换：中文")
    }

    func testPrefixSpaceIsLocalAndRetainsQuestionMarks() {
        for name in ["问Codex", "问 Codex", "问  CODEX", "让 AI"] {
            XCTAssertEqual(VoiceRoute.explicitCodexPrompt(name + "：打开 Notes 可以吗？"), "打开 Notes 可以吗？")
        }
        XCTAssertNil(VoiceRoute.explicitCodexPrompt("问 CodexKit：如何配置"))
        XCTAssertNil(VoiceRoute.explicitCodexPrompt("输入：问 Codex：几点了"))
        XCTAssertEqual(ActionPolicyEngine.extractHomeVoiceWakeCommand(from: "家庭助手，打开日历？"), "打开日历？")
    }
}

extension VoiceFeedbackTests {
    func testAmbiguousInputMethodNeedsExplicitColon() {
        for prefix in ["帮我输入", "帮我输入 ", "输入，", "输入 "] {
            for message in ["法的快捷键是什么？", "法好用吗？", "法换一下", "法新增五笔", "法，怎么切换？", "法，的设置在哪？",
                            "法添加英文", "法测试未知操作", "法切换：英文"] {
                XCTAssertNil(ActionPolicyEngine.extractDictateCommand(from: prefix + message), prefix + message)
                XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: prefix + "：" + message), message)
            }
            for message in ["法治宣传", "法庭调查", "法官的工作是什么？", "法式面包", "法律常识"] {
                XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: prefix + message), message)
            }
        }
    }
}
