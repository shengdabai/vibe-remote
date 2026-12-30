import Foundation
import VibeRemoteCore

/// Chooses the executor only. Actual commands are validated by the device and Home Voice policies.
enum VoiceRoute {
    static func codexFeedback(ok: Bool, speech: String) -> String {
        if ok && !speech.isEmpty { return speech }
        // Speak only this fixed failure notice. Never read raw diagnostic output.
        if speech == "语音未发送。请确认本机使用内置 Codex 登录，或为语音明确启用内置登录。" {
            return speech
        }
        return "本机问答暂时没有返回有效答复。"
    }

    static func shouldAskCodex(explicit: Bool, defaultCodex: Bool, outputQuery: Bool,
                               question: Bool, localTools: Bool) -> Bool {
        explicit || (defaultCodex && !outputQuery && (question || !localTools))
    }

    // Only the worker's sanitized spoken field may be read aloud. Its HUD text
    // can contain private input or a warning about clipboard restoration.
    static func deviceFeedback(_ result: DeviceControlResult, switched: String? = nil)
        -> (hud: String, speech: String) {
        let fallback = switched.map { result.ok ? $0 : $0 + "，其他操作未全部完成，请查看界面。" }
            ?? (result.ok ? "设备已响应。" : "设备操作失败，请查看界面。")
        let details = result.speech.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = result.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        return ((result.ok ? "" : "⚠️ ") + (details.isEmpty ? fallback : details),
                spoken.isEmpty ? fallback : spoken)
    }

    static let commandHotwords = [
        "备忘录", "计算器", "日历", "提醒事项", "飞书", "浏览器", "微信", "网易云音乐", "哔哩哔哩",
        "轻音乐", "音量", "竖屏", "亮度", "AirPods", "Codex", "Orca", "Claude Code", "Safari", "Chrome",
        "Cursor", "Ghostty", "VS Code", "主力手机", "备用手机", "远程 Mac"
    ]

    private static func compact(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace && !"，,。！？!?".contains($0) }
    }

    static func declinesAction(_ text: String) -> Bool {
        // The device worker handles clauses separately. Only a single unambiguous refusal gets this reply.
        let trailingPunctuation = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,；;、。！？.!?"))
        let utterance = text.trimmingCharacters(in: trailingPunctuation)
        if utterance.range(of: "[，,；;。！？.!?]|然后|接着|并且|顺便|同时", options: .regularExpression) != nil {
            return false
        }
        let value = compact(utterance)
        return value.range(of: "^(我|请|你|先|帮我|给我)*(不要|别|不用|不想|不必|甭)(?!忘|担心|着急|紧)(再|帮我|给我|把|去|在本机)*(播放|放|听|打开|启动|关闭|关掉|退出|执行|交给|切到|移动|暂停|继续|删除|发送)", options: .regularExpression) != nil
    }

    static func explicitCodexPrompt(_ text: String) -> String? {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["问codex", "让codex", "codex", "问ai", "让ai"].contains(where: lower.hasPrefix) else { return nil }
        return ActionPolicyEngine.extractHomeVoiceWakeCommand(from: text)
    }

    static func isCodexTask(_ text: String) -> Bool {
        compact(text).range(of: "^(请|帮我)?交给codex", options: .regularExpression) != nil
    }

    static func hasTargetedLiteralInput(_ text: String) -> Bool {
        text.range(
            of: "(?:^|然后|接着|[，,；;])\\s*(?:请|帮我|直接|先)*(?:去|到|在|给|往|打开|切到|进入)[^：:\n]{1,40}(?:输入|打字|写下)\\s*[：:]",
            options: .regularExpression
        ) != nil
    }

    static func isQuestion(_ text: String) -> Bool {
        let value = compact(text)
        return ["问codex", "问ai", "请问", "为什么", "怎么", "如何", "解释", "你知道", "请告诉我为什么",
                "请告诉我怎么", "请告诉我如何"].contains(where: value.hasPrefix) ||
               ["吗", "么", "呢", "行不行", "好不好"].contains(where: value.hasSuffix) ||
               ["是什么", "怎么", "为何", "为什么", "如何", "有什么好处", "是不是", "还是"].contains(where: value.contains) ||
               text.trimmingCharacters(in: .whitespacesAndNewlines).last.map { "？?".contains($0) } == true
    }

    // Only this read-only query can bypass the generic question route. The
    // isolated Q&A process does not know which audio device is actually in use.
    static func isOutputQuery(_ text: String) -> Bool {
        let value = text.filter { !$0.isWhitespace }
        return value.range(
            of: "^(?:现在)?(?:的)?声音(?:是)?从哪(?:里|儿|个设备)?(?:出|输出|播放|出来)(?:的|来的)?(?:呢)?[。.!！?？]*$",
            options: .regularExpression
        ) != nil
    }

    static func usesLocalTools(_ text: String, target: RemoteControlTarget) -> Bool {
        guard target == .localMac else { return false }
        let value = compact(text)
        if isQuestion(text) || declinesAction(text) { return false }
        if value.range(of: "^(?:请|帮我)?(?:换首歌|停一下|停掉音乐|前一首|上首|切回上一首)$",
                       options: .regularExpression) != nil { return true }
        let verbs = ["播放","音乐","放点","放首","放个","放一","放歌","放些","听歌","听点","想听","来一首",
                     "下一首","下一曲","上一首","上一曲","切歌","换一首","暂停","继续","停止","恢复",
                     "打开","启动","关闭","退出","切换","移到","挪到","放到","全屏","最大化","最小化","窗口",
                     "电脑","本机","音量","声音","亮度","静音","息屏","竖屏","屏幕","蓝牙","夜览","深色模式",
                     "交给codex","隐私模式","任务状态",
                     "创建","新建","整理","点击","搜索","查找","输入","执行","删除","发送","付款","重启","关机"]
        return verbs.contains(where: value.contains) || value.hasPrefix("放") || value.hasPrefix("听")
    }

    /// Fallback context for unresolved music and compound Mac requests. Ask the worker about the full command first.
    static func beforeDevice(_ text: String, target: RemoteControlTarget) -> Bool {
        guard usesLocalTools(text, target: target) else { return false }
        let value = compact(text)
        if isCodexTask(text) { return true }
        if ["手机","电视","android","iphone","安卓","空调","投屏","macbook","笔记本","air","平板","遥控器"].contains(where: value.contains) {
            return false
        }
        if ["输入","打字","听写"].contains(where: value.contains) { return false }
        return ["播放", "放音乐", "放首", "放一首", "下一首", "放点", "暂停音乐", "想听", "来一首",
                "然后", "接着", "并且"].contains(where: value.contains)
    }
}
