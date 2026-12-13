import Foundation

public enum PendingRemoteStreamEvent: Equatable, Sendable {
    case audio(Data)
    case sync(seq: UInt16, prev: Int16, step: UInt8)
}

public struct ATVVQueuedRemoteStart: Equatable, Sendable {
    public let sessionID: UInt8
    public let codec: UInt8
    public let sampleRate: Int
    public var bufferedEvents: [PendingRemoteStreamEvent]
    public var pendingStopReason: String?

    public init(
        sessionID: UInt8,
        codec: UInt8,
        sampleRate: Int,
        bufferedEvents: [PendingRemoteStreamEvent] = [],
        pendingStopReason: String? = nil
    ) {
        self.sessionID = sessionID
        self.codec = codec
        self.sampleRate = sampleRate
        self.bufferedEvents = bufferedEvents
        self.pendingStopReason = pendingStopReason
    }
}

public enum ATVVVoiceState: Equatable, Sendable {
    case idle
    case authorizing(attemptID: UInt64)
    case authorizingRemoteStart(
        attemptID: UInt64,
        sessionID: UInt8,
        codec: UInt8,
        sampleRate: Int,
        bufferedEvents: [PendingRemoteStreamEvent],
        pendingStopReason: String?
    )
    case awaitingAudioStart(attemptID: UInt64, session: VoiceSessionAuthorization)
    case cancellingPendingOpen(attemptID: UInt64)
    case awaitingCloseAck(attemptID: UInt64, sessionID: UInt8)
    case active(attemptID: UInt64, session: VoiceSessionAuthorization)
    case continuingAfterTimeout(attemptID: UInt64, session: VoiceSessionAuthorization, codec: UInt8)
    case awaitingRemoteSync(acceptsMicOpenError: Bool)

    public var diagnosticName: String {
        switch self {
        case .idle: return "idle"
        case .authorizing: return "authorizing"
        case .authorizingRemoteStart: return "authorizing_remote_start"
        case .awaitingAudioStart: return "awaiting_audio_start"
        case .cancellingPendingOpen: return "cancelling_pending_open"
        case .awaitingCloseAck: return "awaiting_close_ack"
        case .active: return "active"
        case .continuingAfterTimeout: return "continuing_after_timeout"
        case .awaitingRemoteSync: return "awaiting_remote_sync"
        }
    }
}

public enum ATVVCoordinatorEffect: Equatable, Sendable {
    case cancelTimers
    case cancelMicOpenTimer
    case scheduleMicOpenTimeout(attemptID: UInt64, seconds: TimeInterval)
    case sendMicOpen(codec: UInt8)
    case sendMicClose(sessionID: UInt8)
    case requestHostAuthorizationForSearch(attemptID: UInt64)
    case requestHostAuthorizationForRemoteStart(attemptID: UInt64)
    case resetAssemblerAndSamples(sampleRate: Int)
    case drainAssemblerRemainderIntoSamples
    case beginActiveSession(attemptID: UInt64, session: VoiceSessionAuthorization, codec: UInt8, sampleRate: Int, resetAssembler: Bool)
    case continueActiveSession(attemptID: UInt64, session: VoiceSessionAuthorization, codec: UInt8, sampleRate: Int)
    case replayBufferedEvents([PendingRemoteStreamEvent])
    case processSync(seq: UInt16, prev: Int16, step: UInt8)
    case processAudio(Data)
    case finishActiveSession(session: VoiceSessionAuthorization, reason: String, cancelled: Bool)
    case notifySessionFailed(session: VoiceSessionAuthorization?, reason: String)
    case notifyState(String)
    case restoreConnectedStatus
}

/// Deterministic ATVV voice session state machine extracted for direct unit verification.
public final class ATVVVoiceCoordinator {
    public static let maxBufferedEvents = 512

    public var autoExtendOnTimeout: Bool = true

    public private(set) var voiceState: ATVVVoiceState = .idle
    public private(set) var nextVoiceAttemptID: UInt64 = 0
    public private(set) var activeSessionID: UInt8 = 0
    public private(set) var activeCodec: UInt8 = 0x02
    public private(set) var activeSampleRate: Int = 16_000
    public private(set) var lastClosedSessionID: UInt8? = nil
    public private(set) var pendingStaleCloseAckCount: Int = 0
    public private(set) var queuedRemoteStart: ATVVQueuedRemoteStart? = nil

    public init() {}

    public func resetConnectionState() {
        voiceState = .idle
        activeSessionID = 0
        lastClosedSessionID = nil
        pendingStaleCloseAckCount = 0
        queuedRemoteStart = nil
    }

    public func closeSessionIDForManualReset() -> UInt8 {
        switch voiceState {
        case .authorizingRemoteStart(_, let sid, _, _, _, _):
            return sid
        case .awaitingCloseAck(_, let sid):
            return sid
        default:
            return activeSessionID
        }
    }

    public func closeVoiceFromHost(cancel: Bool, capabilitiesVersion: UInt16) -> [ATVVCoordinatorEffect] {
        queuedRemoteStart = nil
        switch voiceState {
        case .idle, .cancellingPendingOpen, .awaitingCloseAck, .awaitingRemoteSync:
            return []
        case .authorizing:
            voiceState = .idle
            return [.cancelMicOpenTimer, .notifySessionFailed(session: nil, reason: "cancelled_before_start")]
        case .authorizingRemoteStart(let attemptID, let sid, _, _, _, let pendingStopReason):
            if pendingStopReason != nil {
                voiceState = .idle
                activeSessionID = 0
                return [.notifySessionFailed(session: nil, reason: "cancelled_before_start")]
            }
            enterAwaitingCloseAck(attemptID: attemptID, sessionID: sid)
            return [
                .sendMicClose(sessionID: sid),
                .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5),
                .notifySessionFailed(session: nil, reason: "cancelled_before_start")
            ]
        case .awaitingAudioStart(let attemptID, let session):
            voiceState = .cancellingPendingOpen(attemptID: attemptID)
            return [
                .sendMicClose(sessionID: 0),
                .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5),
                .notifySessionFailed(session: session, reason: "cancelled_before_start")
            ]
        case .active(let attemptID, let session):
            let closingSID = activeSessionID
            activeSessionID = 0
            enterAwaitingCloseAck(attemptID: attemptID, sessionID: closingSID)
            return [
                .cancelTimers,
                .sendMicClose(sessionID: closingSID),
                .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5),
                .finishActiveSession(
                    session: session,
                    reason: cancel ? "cancelled" : "host_stop",
                    cancelled: cancel
                )
            ]
        case .continuingAfterTimeout(let attemptID, let session, _):
            activeSessionID = 0
            voiceState = .cancellingPendingOpen(attemptID: attemptID)
            return [
                .cancelTimers,
                .sendMicClose(sessionID: 0),
                .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5),
                .finishActiveSession(
                    session: session,
                    reason: cancel ? "cancelled" : "host_stop",
                    cancelled: cancel
                )
            ]
        }
    }

    public func handleStartSearch(hasPeripheralAndTx: Bool) -> [ATVVCoordinatorEffect] {
        switch voiceState {
        case .awaitingRemoteSync:
            return [.sendMicClose(sessionID: 0), .notifyState("ATVV 等待遥控器复位（请稍候或从菜单重置）")]
        case .authorizingRemoteStart, .active, .continuingAfterTimeout:
            return []
        case .idle:
            guard hasPeripheralAndTx else { return [] }
            nextVoiceAttemptID &+= 1
            let attemptID = nextVoiceAttemptID
            voiceState = .authorizing(attemptID: attemptID)
            return [.requestHostAuthorizationForSearch(attemptID: attemptID)]
        case .authorizing, .awaitingAudioStart, .cancellingPendingOpen, .awaitingCloseAck:
            return []
        }
    }

    public func resolveSearchAuthorization(
        attemptID: UInt64,
        session: VoiceSessionAuthorization?,
        selectedCodec: UInt8,
        hasPeripheralAndTx: Bool
    ) -> [ATVVCoordinatorEffect] {
        guard case .authorizing(let cur) = voiceState, cur == attemptID else {
            if let session {
                return [.notifySessionFailed(session: session, reason: "cancelled_before_open")]
            }
            return []
        }
        guard let session, hasPeripheralAndTx else {
            voiceState = .idle
            if let session {
                return [.notifySessionFailed(session: session, reason: "ble_not_ready")]
            }
            return []
        }
        voiceState = .awaitingAudioStart(attemptID: attemptID, session: session)
        return [
            .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 2.5),
            .sendMicOpen(codec: selectedCodec)
        ]
    }

    public func handleAudioStart(
        reason: UInt8,
        codec: UInt8,
        sessionID: UInt8,
        capabilitiesVersion: UInt16
    ) -> [ATVVCoordinatorEffect] {
        let sr = ATVVCapabilities.sampleRate(forVersion: capabilitiesVersion, codec: codec)
        switch voiceState {
        case .cancellingPendingOpen(let attemptID):
            enterAwaitingCloseAck(attemptID: attemptID, sessionID: sessionID)
            return [.sendMicClose(sessionID: sessionID), .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5)]

        case .awaitingRemoteSync:
            if (reason == 0x01 || reason == 0x03) && (lastClosedSessionID == nil || sessionID != lastClosedSessionID) {
                lastClosedSessionID = nil
                return startRemoteAuthorization(codec: codec, sampleRate: sr, sessionID: sessionID, cancelTimerFirst: true)
            }
            nextVoiceAttemptID &+= 1
            let attemptID = nextVoiceAttemptID
            enterAwaitingCloseAck(attemptID: attemptID, sessionID: sessionID)
            return [
                .cancelMicOpenTimer,
                .sendMicClose(sessionID: sessionID),
                .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5)
            ]

        case .awaitingCloseAck(let attemptID, let closedSID):
            if (reason == 0x01 || reason == 0x03) && sessionID != closedSID {
                pendingStaleCloseAckCount += 1
                lastClosedSessionID = nil
                return startRemoteAuthorization(codec: codec, sampleRate: sr, sessionID: sessionID, cancelTimerFirst: true)
            }
            enterAwaitingCloseAck(attemptID: attemptID, sessionID: sessionID)
            return [.sendMicClose(sessionID: sessionID), .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5)]

        case .awaitingAudioStart(let attemptID, let session):
            lastClosedSessionID = nil
            activeSessionID = sessionID
            activeCodec = codec
            activeSampleRate = sr
            voiceState = .active(attemptID: attemptID, session: session)
            return [
                .cancelTimers,
                .beginActiveSession(attemptID: attemptID, session: session, codec: codec, sampleRate: sr, resetAssembler: true)
            ]

        case .idle:
            if reason == 0x01 || reason == 0x03 {
                lastClosedSessionID = nil
                return startRemoteAuthorization(codec: codec, sampleRate: sr, sessionID: sessionID, cancelTimerFirst: false)
            }
            nextVoiceAttemptID &+= 1
            let attemptID = nextVoiceAttemptID
            enterAwaitingCloseAck(attemptID: attemptID, sessionID: sessionID)
            return [.sendMicClose(sessionID: sessionID), .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5)]

        case .authorizing:
            nextVoiceAttemptID &+= 1
            let closeID = nextVoiceAttemptID
            enterAwaitingCloseAck(attemptID: closeID, sessionID: sessionID)
            return [
                .sendMicClose(sessionID: sessionID),
                .scheduleMicOpenTimeout(attemptID: closeID, seconds: 1.5),
                .notifySessionFailed(session: nil, reason: "unexpected_audio_start")
            ]

        case .authorizingRemoteStart(_, let curSID, _, _, _, let pendingStopReason):
            // Queue the follow-up press when A already received AUDIO_STOP while awaiting host handoff.
            if (reason == 0x01 || reason == 0x03), pendingStopReason != nil, sessionID != curSID {
                queuedRemoteStart = ATVVQueuedRemoteStart(
                    sessionID: sessionID,
                    codec: codec,
                    sampleRate: sr,
                    bufferedEvents: [],
                    pendingStopReason: nil
                )
            }
            return []

        case .active:
            return []

        case .continuingAfterTimeout(let attemptID, let session, _):
            if reason == 0x00 {
                lastClosedSessionID = nil
                activeSessionID = sessionID
                activeCodec = codec
                activeSampleRate = sr
                voiceState = .active(attemptID: attemptID, session: session)
                return [
                    .cancelTimers,
                    .continueActiveSession(attemptID: attemptID, session: session, codec: codec, sampleRate: sr)
                ]
            }
            if reason == 0x01 || reason == 0x03 {
                lastClosedSessionID = nil
                activeSessionID = 0
                var effects: [ATVVCoordinatorEffect] = [
                    .cancelTimers,
                    .finishActiveSession(session: session, reason: "remote_timeout_superseded", cancelled: false)
                ]
                effects.append(contentsOf: startRemoteAuthorization(codec: codec, sampleRate: sr, sessionID: sessionID, cancelTimerFirst: false))
                return effects
            }
            nextVoiceAttemptID &+= 1
            let closeAttemptID = nextVoiceAttemptID
            activeSessionID = 0
            enterAwaitingCloseAck(attemptID: closeAttemptID, sessionID: sessionID)
            return [
                .cancelTimers,
                .finishActiveSession(session: session, reason: "remote_timeout_unexpected_start_\(reason)", cancelled: false),
                .sendMicClose(sessionID: sessionID),
                .scheduleMicOpenTimeout(attemptID: closeAttemptID, seconds: 1.5)
            ]
        }
    }

    public func resolveRemoteStartAuthorization(
        attemptID: UInt64,
        session: VoiceSessionAuthorization?
    ) -> [ATVVCoordinatorEffect] {
        guard case .authorizingRemoteStart(
            let cur,
            let sid,
            let c,
            let sampleRate,
            let bufferedEvents,
            let pendingStopReason
        ) = voiceState, cur == attemptID else {
            if let session {
                return [.notifySessionFailed(session: session, reason: "cancelled_before_open")]
            }
            return []
        }

        let queued = queuedRemoteStart
        queuedRemoteStart = nil

        guard let session else {
            if let queued {
                var effects: [ATVVCoordinatorEffect] = []
                if pendingStopReason == nil {
                    pendingStaleCloseAckCount += 1
                    effects.append(.sendMicClose(sessionID: sid))
                }
                lastClosedSessionID = nil
                effects.append(contentsOf: promoteQueuedRemoteStart(queued))
                return effects
            }
            if pendingStopReason != nil {
                lastClosedSessionID = nil
                voiceState = .idle
                activeSessionID = 0
                return []
            }
            enterAwaitingCloseAck(attemptID: attemptID, sessionID: sid)
            return [.sendMicClose(sessionID: sid), .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5)]
        }

        lastClosedSessionID = nil
        activeSessionID = sid
        activeCodec = c
        activeSampleRate = sampleRate
        voiceState = .active(attemptID: attemptID, session: session)

        var effects: [ATVVCoordinatorEffect] = [
            .cancelTimers,
            .beginActiveSession(attemptID: attemptID, session: session, codec: c, sampleRate: sampleRate, resetAssembler: false)
        ]
        if !bufferedEvents.isEmpty {
            effects.append(.replayBufferedEvents(bufferedEvents))
        }
        if let stopReason = pendingStopReason {
            voiceState = .idle
            activeSessionID = 0
            effects.append(.cancelTimers)
            effects.append(.finishActiveSession(session: session, reason: stopReason, cancelled: false))
        }
        if let queued {
            effects.append(contentsOf: promoteQueuedRemoteStart(queued))
        }
        return effects
    }

    public func handleAudioSync(sequenceNumber: UInt16, prevSample: Int16, stepIndex: UInt8) -> [ATVVCoordinatorEffect] {
        if var queued = queuedRemoteStart {
            if queued.pendingStopReason == nil && queued.bufferedEvents.count < Self.maxBufferedEvents {
                queued.bufferedEvents.append(.sync(seq: sequenceNumber, prev: prevSample, step: stepIndex))
                queuedRemoteStart = queued
            }
            return []
        }
        if case .authorizingRemoteStart(let attemptID, let sid, let c, let sr, var bufferedEvents, let pendingStopReason) = voiceState {
            if pendingStopReason == nil && bufferedEvents.count < Self.maxBufferedEvents {
                bufferedEvents.append(.sync(seq: sequenceNumber, prev: prevSample, step: stepIndex))
                voiceState = .authorizingRemoteStart(
                    attemptID: attemptID,
                    sessionID: sid,
                    codec: c,
                    sampleRate: sr,
                    bufferedEvents: bufferedEvents,
                    pendingStopReason: pendingStopReason
                )
            }
            return []
        }
        if case .active = voiceState {
            return [.processSync(seq: sequenceNumber, prev: prevSample, step: stepIndex)]
        }
        return []
    }

    public func handleAudioChunk(_ data: Data) -> [ATVVCoordinatorEffect] {
        if var queued = queuedRemoteStart {
            if queued.pendingStopReason == nil && queued.bufferedEvents.count < Self.maxBufferedEvents {
                queued.bufferedEvents.append(.audio(data))
                queuedRemoteStart = queued
            }
            return []
        }
        if case .authorizingRemoteStart(let attemptID, let sid, let c, let sr, var bufferedEvents, let pendingStopReason) = voiceState {
            if pendingStopReason == nil && bufferedEvents.count < Self.maxBufferedEvents {
                bufferedEvents.append(.audio(data))
                voiceState = .authorizingRemoteStart(
                    attemptID: attemptID,
                    sessionID: sid,
                    codec: c,
                    sampleRate: sr,
                    bufferedEvents: bufferedEvents,
                    pendingStopReason: pendingStopReason
                )
            }
            return []
        }
        if case .active = voiceState {
            return [.processAudio(data)]
        }
        return []
    }

    public func handleAudioStop(reason: UInt8) -> [ATVVCoordinatorEffect] {
        if var queued = queuedRemoteStart {
            if reason == 0x00 && pendingStaleCloseAckCount > 0 {
                pendingStaleCloseAckCount -= 1
                return []
            }
            if queued.pendingStopReason == nil {
                queued.pendingStopReason = "remote_stop_\(reason)"
                queuedRemoteStart = queued
            }
            return []
        }

        switch voiceState {
        case .active(let attemptID, let session):
            if reason == 0x00 && pendingStaleCloseAckCount > 0 {
                pendingStaleCloseAckCount -= 1
                return []
            }
            if reason == 0x08 && autoExtendOnTimeout {
                let reopenCodec = activeCodec
                lastClosedSessionID = nil
                activeSessionID = 0
                voiceState = .continuingAfterTimeout(attemptID: attemptID, session: session, codec: reopenCodec)
                return [
                    .cancelTimers,
                    .drainAssemblerRemainderIntoSamples,
                    .sendMicOpen(codec: reopenCodec),
                    .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5)
                ]
            }
            lastClosedSessionID = nil
            voiceState = .idle
            activeSessionID = 0
            return [
                .cancelTimers,
                .finishActiveSession(session: session, reason: "remote_stop_\(reason)", cancelled: false)
            ]

        case .continuingAfterTimeout(_, let session, _):
            if reason == 0x00 && pendingStaleCloseAckCount > 0 {
                pendingStaleCloseAckCount -= 1
                return []
            }
            lastClosedSessionID = nil
            voiceState = .idle
            activeSessionID = 0
            return [
                .cancelTimers,
                .finishActiveSession(session: session, reason: "remote_stop_\(reason)", cancelled: false)
            ]

        case .authorizingRemoteStart(let attemptID, let sid, let c, let sr, let bufferedEvents, _):
            if reason == 0x00 && pendingStaleCloseAckCount > 0 {
                pendingStaleCloseAckCount -= 1
                return []
            }
            voiceState = .authorizingRemoteStart(
                attemptID: attemptID,
                sessionID: sid,
                codec: c,
                sampleRate: sr,
                bufferedEvents: bufferedEvents,
                pendingStopReason: "remote_stop_\(reason)"
            )
            return []

        case .cancellingPendingOpen, .awaitingCloseAck:
            lastClosedSessionID = nil
            if reason != 0x00 {
                pendingStaleCloseAckCount += 1
            }
            voiceState = .idle
            activeSessionID = 0
            return [.cancelMicOpenTimer, .restoreConnectedStatus]

        case .awaitingRemoteSync:
            lastClosedSessionID = nil
            if reason == 0x00 && pendingStaleCloseAckCount > 0 {
                pendingStaleCloseAckCount -= 1
            }
            voiceState = .idle
            activeSessionID = 0
            return [.cancelMicOpenTimer, .restoreConnectedStatus]

        case .awaitingAudioStart(_, let session):
            if reason == 0x00 && pendingStaleCloseAckCount > 0 {
                pendingStaleCloseAckCount -= 1
                return []
            }
            lastClosedSessionID = nil
            voiceState = .idle
            activeSessionID = 0
            return [.cancelMicOpenTimer, .notifySessionFailed(session: session, reason: "remote_stop_\(reason)")]

        case .idle, .authorizing:
            lastClosedSessionID = nil
            if reason == 0x00 && pendingStaleCloseAckCount > 0 {
                pendingStaleCloseAckCount -= 1
            }
            return []
        }
    }

    public func handleMicOpenError(code: UInt16) -> [ATVVCoordinatorEffect] {
        switch voiceState {
        case .awaitingAudioStart(_, let session):
            lastClosedSessionID = nil
            voiceState = .idle
            activeSessionID = 0
            return [.cancelMicOpenTimer, .notifySessionFailed(session: session, reason: "mic_open_error_\(code)")]
        case .continuingAfterTimeout(_, let session, _):
            lastClosedSessionID = nil
            voiceState = .idle
            activeSessionID = 0
            return [
                .cancelTimers,
                .finishActiveSession(session: session, reason: "remote_timeout_reopen_error_\(code)", cancelled: false)
            ]
        case .cancellingPendingOpen:
            lastClosedSessionID = nil
            voiceState = .idle
            activeSessionID = 0
            return [.cancelMicOpenTimer, .restoreConnectedStatus]
        case .awaitingRemoteSync(acceptsMicOpenError: true):
            lastClosedSessionID = nil
            if pendingStaleCloseAckCount > 0 {
                pendingStaleCloseAckCount -= 1
            }
            voiceState = .idle
            activeSessionID = 0
            return [.cancelMicOpenTimer, .restoreConnectedStatus]
        case .idle, .authorizing, .authorizingRemoteStart, .active, .awaitingCloseAck, .awaitingRemoteSync(acceptsMicOpenError: false):
            return []
        }
    }

    public func handleMaxDurationTimeout() -> [ATVVCoordinatorEffect] {
        guard case .active(let attemptID, let session) = voiceState else { return [] }
        let closingSID = activeSessionID
        activeSessionID = 0
        enterAwaitingCloseAck(attemptID: attemptID, sessionID: closingSID)
        return [
            .cancelTimers,
            .sendMicClose(sessionID: closingSID),
            .scheduleMicOpenTimeout(attemptID: attemptID, seconds: 1.5),
            .finishActiveSession(session: session, reason: "max_duration_limit", cancelled: false)
        ]
    }

    public func handleMicOpenTimeout(attemptID: UInt64) -> [ATVVCoordinatorEffect] {
        switch voiceState {
        case .awaitingAudioStart(let currentID, let session) where currentID == attemptID:
            voiceState = .awaitingRemoteSync(acceptsMicOpenError: true)
            activeSessionID = 0
            pendingStaleCloseAckCount += 1
            return [
                .cancelMicOpenTimer,
                .sendMicClose(sessionID: 0),
                .notifyState("ATVV 响应超时，等待遥控器同步或菜单重置"),
                .notifySessionFailed(session: session, reason: "mic_open_timeout")
            ]
        case .continuingAfterTimeout(let currentID, let session, _) where currentID == attemptID:
            voiceState = .awaitingRemoteSync(acceptsMicOpenError: true)
            activeSessionID = 0
            pendingStaleCloseAckCount += 1
            return [
                .cancelMicOpenTimer,
                .sendMicClose(sessionID: 0),
                .finishActiveSession(session: session, reason: "remote_timeout_reopen_timeout", cancelled: false)
            ]
        case .cancellingPendingOpen(let currentID) where currentID == attemptID:
            voiceState = .awaitingRemoteSync(acceptsMicOpenError: true)
            activeSessionID = 0
            pendingStaleCloseAckCount += 1
            return [
                .cancelMicOpenTimer,
                .notifyState("ATVV 关闭待确认，等待遥控器同步或菜单重置")
            ]
        case .awaitingCloseAck(let currentID, _) where currentID == attemptID:
            voiceState = .awaitingRemoteSync(acceptsMicOpenError: false)
            activeSessionID = 0
            pendingStaleCloseAckCount += 1
            return [
                .cancelMicOpenTimer,
                .restoreConnectedStatus
            ]
        default:
            return []
        }
    }

    public func abortOrFinishOnLifecycleEnd(reason: String) -> [ATVVCoordinatorEffect] {
        lastClosedSessionID = nil
        pendingStaleCloseAckCount = 0
        queuedRemoteStart = nil
        switch voiceState {
        case .active(_, let session), .continuingAfterTimeout(_, let session, _):
            voiceState = .idle
            activeSessionID = 0
            return [
                .cancelTimers,
                .finishActiveSession(session: session, reason: reason, cancelled: true)
            ]
        case .awaitingAudioStart(_, let session):
            voiceState = .idle
            activeSessionID = 0
            return [
                .cancelTimers,
                .resetAssemblerAndSamples(sampleRate: activeSampleRate),
                .notifySessionFailed(session: session, reason: reason)
            ]
        case .authorizing, .authorizingRemoteStart:
            voiceState = .idle
            activeSessionID = 0
            return [
                .cancelTimers,
                .resetAssemblerAndSamples(sampleRate: activeSampleRate),
                .notifySessionFailed(session: nil, reason: reason)
            ]
        case .cancellingPendingOpen, .awaitingCloseAck, .awaitingRemoteSync, .idle:
            voiceState = .idle
            activeSessionID = 0
            return [.cancelTimers, .resetAssemblerAndSamples(sampleRate: activeSampleRate)]
        }
    }

    // MARK: - Private Helpers

    private func enterAwaitingCloseAck(attemptID: UInt64, sessionID: UInt8) {
        lastClosedSessionID = sessionID
        voiceState = .awaitingCloseAck(attemptID: attemptID, sessionID: sessionID)
    }

    private func startRemoteAuthorization(
        codec: UInt8,
        sampleRate: Int,
        sessionID: UInt8,
        cancelTimerFirst: Bool
    ) -> [ATVVCoordinatorEffect] {
        nextVoiceAttemptID &+= 1
        let attemptID = nextVoiceAttemptID
        activeCodec = codec
        activeSampleRate = sampleRate
        voiceState = .authorizingRemoteStart(
            attemptID: attemptID,
            sessionID: sessionID,
            codec: codec,
            sampleRate: sampleRate,
            bufferedEvents: [],
            pendingStopReason: nil
        )
        var effects: [ATVVCoordinatorEffect] = []
        if cancelTimerFirst {
            effects.append(.cancelMicOpenTimer)
        }
        effects.append(.resetAssemblerAndSamples(sampleRate: sampleRate))
        effects.append(.requestHostAuthorizationForRemoteStart(attemptID: attemptID))
        return effects
    }

    private func promoteQueuedRemoteStart(_ queued: ATVVQueuedRemoteStart) -> [ATVVCoordinatorEffect] {
        nextVoiceAttemptID &+= 1
        let attemptID = nextVoiceAttemptID
        activeCodec = queued.codec
        activeSampleRate = queued.sampleRate
        voiceState = .authorizingRemoteStart(
            attemptID: attemptID,
            sessionID: queued.sessionID,
            codec: queued.codec,
            sampleRate: queued.sampleRate,
            bufferedEvents: queued.bufferedEvents,
            pendingStopReason: queued.pendingStopReason
        )
        return [
            .resetAssemblerAndSamples(sampleRate: queued.sampleRate),
            .requestHostAuthorizationForRemoteStart(attemptID: attemptID)
        ]
    }
}
