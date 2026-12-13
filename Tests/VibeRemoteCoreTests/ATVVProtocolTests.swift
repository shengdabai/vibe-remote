import Foundation
import XCTest
@testable import VibeRemoteCore

final class ATVVProtocolTests: XCTestCase {
    func testCapabilitiesParseV10AndV04Including20ByteFrameSize() {
        // v1.0 with frameSize=20: [0]=0x0B, [1..2]=0x0100, [3]=0x01(codec), [4]=0x03(interaction), [5..6]=20, [7..8]=20
        let v10 = Data([0x0B, 0x01, 0x00, 0x01, 0x03, 0x00, 0x14, 0x00, 0x14])
        let parsed10 = ATVVCapabilities.parse(v10)
        XCTAssertNotNil(parsed10)
        XCTAssertEqual(parsed10?.version, 0x0100)
        XCTAssertEqual(parsed10?.streamMode, .v1Headerless)
        XCTAssertEqual(parsed10?.selectedCodec, 0x01)
        XCTAssertEqual(parsed10?.sampleRate, 16_000)
        XCTAssertEqual(parsed10?.frameSize, 20)
        XCTAssertEqual(parsed10?.bytesPerCharacteristic, 20)

        // v0.4: [0]=0x0B, [1..2]=0x0004, [3..4]=0x0001, [5..6]=128, [7..8]=20
        let v04 = Data([0x0B, 0x00, 0x04, 0x00, 0x01, 0x00, 0x80, 0x00, 0x14])
        let parsed04 = ATVVCapabilities.parse(v04)
        XCTAssertNotNil(parsed04)
        XCTAssertEqual(parsed04?.version, 0x0004)
        XCTAssertEqual(parsed04?.streamMode, .v04FramedHeader)
        XCTAssertEqual(parsed04?.selectedCodec, 0x01)
        XCTAssertEqual(parsed04?.sampleRate, 8_000)
        XCTAssertEqual(parsed04?.frameSize, 128)
    }

    func testATVVV1HeaderlessContinuousDecodingAndAudioSync() {
        var original: [Int16] = []
        for i in 0..<240 {
            let v = sin(2.0 * .pi * 440.0 * Double(i) / 16000.0) * 12000.0
            original.append(Int16(v))
        }

        // In v1.0 headerless mode, AUDIO_SYNC sets predictor=0, stepIndex=55, and all 120 payload bytes are pure ADPCM
        let encoded = IMAADPCMDecoder.encodeATVV(samples: original, initialPredictor: 0, initialStepIndex: 55)
        XCTAssertEqual(encoded.count, 120)

        var assembler = ATVVFrameAssembler(frameSize: 20, mode: .v1Headerless)
        assembler.applySync(sequenceNumber: 0, prevSample: 0, stepIndex: 55)

        var decoded: [Int16] = []
        // Fragment across odd chunk boundaries (17 bytes each) to test reassembly
        var offset = 0
        while offset < encoded.count {
            let end = min(encoded.count, offset + 17)
            let chunk = Data(encoded[offset..<end])
            for frame in assembler.appendChunk(chunk) {
                decoded.append(contentsOf: frame.samples)
            }
            offset = end
        }
        if let rem = assembler.drainRemainder() {
            decoded.append(contentsOf: rem.samples)
        }

        XCTAssertEqual(decoded.count, original.count)
        XCTAssertEqual(assembler.decodedFrameCount, 6)
        let maxAbsErr = zip(original, decoded).map { abs(Int($0) - Int($1)) }.max() ?? 99999
        XCTAssertLessThan(maxAbsErr, 650)

        // Independent golden vector check (stepIndex 0 -> step 7: 0x04 => +7 (stepIndex->2, step=9); 0x0C => 7 - (1+9) = -3)
        var golden = IMAADPCMDecoder()
        golden.reset(predictor: 0, stepIndex: 0)
        XCTAssertEqual(golden.decodeNibble(0x04), 7)
        XCTAssertEqual(golden.decodeNibble(0x0C), -3)
    }

    func testATVVV04FramedHeaderSequenceGapCountingAndSyncResync() {
        var assembler = ATVVFrameAssembler(frameSize: 128, mode: .v04FramedHeader)
        let dummyPayload = Data(repeating: 0x00, count: 122)

        var f0 = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        f0.append(dummyPayload)
        let r0 = assembler.appendChunk(f0)
        XCTAssertEqual(r0.first?.droppedFrames, 0)

        // Jump to seq 3 (missed seq 1 and 2)
        var f3 = Data([0x00, 0x03, 0x00, 0x00, 0x00, 0x00])
        f3.append(dummyPayload)
        let r3 = assembler.appendChunk(f3)
        XCTAssertEqual(r3.first?.droppedFrames, 2)
        XCTAssertEqual(assembler.totalDroppedFrames, 2)

        // Partial chunk followed by AUDIO_SYNC must discard stale partial bytes
        _ = assembler.appendChunk(Data(repeating: 0xAA, count: 15))
        assembler.applySync(sequenceNumber: 10, prevSample: 100, stepIndex: 5)

        var f10 = Data([0x00, 0x0A, 0x00, 0x00, 0x64, 0x05])
        f10.append(dummyPayload)
        let r10 = assembler.appendChunk(f10)
        XCTAssertEqual(r10.count, 1)
        XCTAssertEqual(r10.first?.sequenceNumber, 10)
        XCTAssertEqual(r10.first?.droppedFrames, 0)
    }

    func testControlEventParsing() {
        XCTAssertEqual(ATVVControlEvent.parse(Data([0x08])), .startSearch)
        XCTAssertEqual(ATVVControlEvent.parse(Data([0x04, 0x00, 0x02, 0x07])), .audioStart(reason: 0x00, codec: 0x02, sessionID: 0x07))
        XCTAssertEqual(ATVVControlEvent.parse(Data([0x00, 0x02])), .audioStop(reason: 0x02))
        XCTAssertEqual(ATVVControlEvent.parse(Data([0x0C, 0x00, 0x05])), .micOpenError(code: 5))
    }

    func testDelayedCloseAckDoesNotCancelNextRecordingBeforeOrAfterAuth() {
        let coord = ATVVVoiceCoordinator()
        let sessionB1 = VoiceSessionAuthorization(
            sessionID: "b1",
            target: ActionPolicyEngine.homeVoiceTarget,
            focusGeneration: 1,
            destination: .homeVoice
        )
        let sessionB2 = VoiceSessionAuthorization(
            sessionID: "b2",
            target: ActionPolicyEngine.homeVoiceTarget,
            focusGeneration: 1,
            destination: .homeVoice
        )
        let chunk1 = Data([0x11, 0x22, 0x33])
        let chunk2 = Data([0x44, 0x55, 0x66])

        // Window 1: delayed AUDIO_STOP(0x00) arrives while B1 is still authorizing
        let startA1 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 1, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptA1) = startA1.last else {
            return XCTFail("Expected auth request for A1")
        }
        let rejectA1 = coord.resolveRemoteStartAuthorization(attemptID: attemptA1, session: nil)
        XCTAssertTrue(rejectA1.contains(.sendMicClose(sessionID: 1)))
        _ = coord.handleMicOpenTimeout(attemptID: attemptA1)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        let startB1 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 2, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptB1) = startB1.last else {
            return XCTFail("Expected auth request for B1")
        }
        XCTAssertEqual(coord.handleAudioStop(reason: 0x00), [])
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 0)
        if case .authorizingRemoteStart(_, _, _, _, _, let pendingStop) = coord.voiceState {
            XCTAssertNil(pendingStop)
        } else {
            XCTFail("Expected B1 to remain in authorizingRemoteStart after absorbing stale AUDIO_STOP(0x00)")
        }

        let authB1 = coord.resolveRemoteStartAuthorization(attemptID: attemptB1, session: sessionB1)
        XCTAssertFalse(authB1.contains(where: { if case .finishActiveSession = $0 { return true }; return false }))
        XCTAssertEqual(coord.handleAudioChunk(chunk1), [.processAudio(chunk1)])
        let stopB1 = coord.handleAudioStop(reason: 0x02)
        XCTAssertTrue(stopB1.contains(.finishActiveSession(session: sessionB1, reason: "remote_stop_2", cancelled: false)))

        // Window 2: delayed AUDIO_STOP(0x00) arrives AFTER B2 has already become active
        let startA2 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 3, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptA2) = startA2.last else {
            return XCTFail("Expected auth request for A2")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptA2, session: nil)
        _ = coord.handleMicOpenTimeout(attemptID: attemptA2)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        let startB2 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 4, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptB2) = startB2.last else {
            return XCTFail("Expected auth request for B2")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptB2, session: sessionB2)
        guard case .active(_, let curSession) = coord.voiceState, curSession == sessionB2 else {
            return XCTFail("Expected B2 to be active")
        }
        XCTAssertEqual(coord.handleAudioStop(reason: 0x00), [])
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 0)
        if case .active(_, let stillSession) = coord.voiceState {
            XCTAssertEqual(stillSession, sessionB2)
        } else {
            XCTFail("Expected B2 to remain active after delayed AUDIO_STOP(0x00)")
        }
        XCTAssertEqual(coord.handleAudioChunk(chunk2), [.processAudio(chunk2)])
        let stopB2 = coord.handleAudioStop(reason: 0x02)
        XCTAssertTrue(stopB2.contains(.finishActiveSession(session: sessionB2, reason: "remote_stop_2", cancelled: false)))

        // Window 3: delayed AUDIO_STOP(0x00) arrives during a LATER recording C after B released with 0x02
        let sessionC1 = VoiceSessionAuthorization(sessionID: "c1", target: ActionPolicyEngine.homeVoiceTarget, focusGeneration: 1, destination: .homeVoice)
        let sessionC2 = VoiceSessionAuthorization(sessionID: "c2", target: ActionPolicyEngine.homeVoiceTarget, focusGeneration: 1, destination: .homeVoice)
        let startA3 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 5, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptA3) = startA3.last else {
            return XCTFail("Expected auth request for A3")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptA3, session: nil)
        _ = coord.handleMicOpenTimeout(attemptID: attemptA3)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        // Short recording B releases with 0x02 BEFORE A3's delayed 0x00 arrives
        let startC1 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 6, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptC1) = startC1.last else {
            return XCTFail("Expected auth request for C1")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptC1, session: sessionC1)
        _ = coord.handleAudioStop(reason: 0x02)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        // Later recording C2 starts -> A3's delayed 0x00 finally arrives -> absorbed, C2 survives!
        let startC2 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 7, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptC2) = startC2.last else {
            return XCTFail("Expected auth request for C2")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptC2, session: sessionC2)
        XCTAssertEqual(coord.handleAudioStop(reason: 0x00), [])
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 0)
        XCTAssertEqual(coord.handleAudioChunk(chunk1), [.processAudio(chunk1)])
        let stopC2 = coord.handleAudioStop(reason: 0x02)
        XCTAssertTrue(stopC2.contains(.finishActiveSession(session: sessionC2, reason: "remote_stop_2", cancelled: false)))

        // Window 4: host-initiated START_SEARCH -> MIC_OPEN (.awaitingAudioStart) survives delayed 0x00 AND preserves count across non-0x00 stop
        let sessionD1 = VoiceSessionAuthorization(sessionID: "d1", target: ActionPolicyEngine.homeVoiceTarget, focusGeneration: 1, destination: .homeVoice)
        let sessionD2 = VoiceSessionAuthorization(sessionID: "d2", target: ActionPolicyEngine.homeVoiceTarget, focusGeneration: 1, destination: .homeVoice)
        let startA4 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 8, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptA4) = startA4.last else {
            return XCTFail("Expected auth request for A4")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptA4, session: nil)
        _ = coord.handleMicOpenTimeout(attemptID: attemptA4)
        // Clear awaitingRemoteSync into idle via a host-cancelled START_SEARCH/AUDIO_START? Wait: remote starts B4 cleanly:
        let startB4 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 9, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptB4) = startB4.last else {
            return XCTFail("Expected auth request for B4")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptB4, session: sessionC1)
        _ = coord.handleAudioStop(reason: 0x02)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        let searchD1 = coord.handleStartSearch(hasPeripheralAndTx: true)
        guard case .requestHostAuthorizationForSearch(let searchAttemptD1) = searchD1.first else {
            return XCTFail("Expected search auth request for D1")
        }
        let openD1 = coord.resolveSearchAuthorization(attemptID: searchAttemptD1, session: sessionD1, selectedCodec: 0x02, hasPeripheralAndTx: true)
        XCTAssertTrue(openD1.contains(.sendMicOpen(codec: 0x02)))
        // Non-0x00 stop fails D1 WITHOUT clearing pendingStaleCloseAckCount
        let failD1 = coord.handleAudioStop(reason: 0x01)
        XCTAssertTrue(failD1.contains(.notifySessionFailed(session: sessionD1, reason: "remote_stop_1")))
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        // Next host-initiated START_SEARCH -> MIC_OPEN (.awaitingAudioStart) receives delayed 0x00 -> absorbed cleanly!
        let searchD2 = coord.handleStartSearch(hasPeripheralAndTx: true)
        guard case .requestHostAuthorizationForSearch(let searchAttemptD2) = searchD2.first else {
            return XCTFail("Expected search auth request for D2")
        }
        _ = coord.resolveSearchAuthorization(attemptID: searchAttemptD2, session: sessionD2, selectedCodec: 0x02, hasPeripheralAndTx: true)
        XCTAssertEqual(coord.handleAudioStop(reason: 0x00), [])
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 0)
        let beginD2 = coord.handleAudioStart(reason: 0x00, codec: 0x02, sessionID: 10, capabilitiesVersion: 0x0100)
        XCTAssertTrue(beginD2.contains(where: { if case .beginActiveSession(_, let s, _, _, _) = $0 { return s == sessionD2 }; return false }))
        let stopD2 = coord.handleAudioStop(reason: 0x02)
        XCTAssertTrue(stopD2.contains(.finishActiveSession(session: sessionD2, reason: "remote_stop_2", cancelled: false)))

        // Window 5: two closes (A times out, B closes and settles on 0x00) followed by C -> A's delayed 0x00 still absorbed without ending C
        let sessionE = VoiceSessionAuthorization(sessionID: "e", target: ActionPolicyEngine.homeVoiceTarget, focusGeneration: 1, destination: .homeVoice)
        let startCloseA = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 11, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptCloseA) = startCloseA.last else {
            return XCTFail("Expected auth request for closeA")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptCloseA, session: nil)
        _ = coord.handleMicOpenTimeout(attemptID: attemptCloseA)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        // Second session B starts and is closed cleanly by 0x00 while in .awaitingCloseAck -> must preserve A's unacked count!
        let startCloseB = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 12, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptCloseB) = startCloseB.last else {
            return XCTFail("Expected auth request for closeB")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptCloseB, session: nil)
        _ = coord.handleAudioStop(reason: 0x00)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        // Third recording E starts -> A's delayed 0x00 arrives -> absorbed cleanly, E survives and completes!
        let startE = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 13, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptE) = startE.last else {
            return XCTFail("Expected auth request for E")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptE, session: sessionE)
        XCTAssertEqual(coord.handleAudioStop(reason: 0x00), [])
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 0)
        XCTAssertEqual(coord.handleAudioChunk(chunk2), [.processAudio(chunk2)])
        let stopE = coord.handleAudioStop(reason: 0x02)
        XCTAssertTrue(stopE.contains(.finishActiveSession(session: sessionE, reason: "remote_stop_2", cancelled: false)))

        // Window 6: in .awaitingCloseAck, button release (0x02) settles before MIC_CLOSE ack (0x00) -> delayed 0x00 still absorbed when F starts!
        let sessionF = VoiceSessionAuthorization(sessionID: "f", target: ActionPolicyEngine.homeVoiceTarget, focusGeneration: 1, destination: .homeVoice)
        let startCloseF = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 14, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptCloseF) = startCloseF.last else {
            return XCTFail("Expected auth request for closeF")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptCloseF, session: nil)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 0)
        _ = coord.handleAudioStop(reason: 0x02)
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 1)

        let startF = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 15, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptF) = startF.last else {
            return XCTFail("Expected auth request for F")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptF, session: sessionF)
        XCTAssertEqual(coord.handleAudioStop(reason: 0x00), [])
        XCTAssertEqual(coord.pendingStaleCloseAckCount, 0)
        XCTAssertEqual(coord.handleAudioChunk(chunk1), [.processAudio(chunk1)])
        let stopF = coord.handleAudioStop(reason: 0x02)
        XCTAssertTrue(stopF.contains(.finishActiveSession(session: sessionF, reason: "remote_stop_2", cancelled: false)))
    }

    func testSecondPressDuringPendingHandoffPreservesBothSessions() {
        let coord = ATVVVoiceCoordinator()
        let sessionA = VoiceSessionAuthorization(
            sessionID: "a",
            target: ActionPolicyEngine.homeVoiceTarget,
            focusGeneration: 1,
            destination: .homeVoice
        )
        let sessionB = VoiceSessionAuthorization(
            sessionID: "b",
            target: ActionPolicyEngine.homeVoiceTarget,
            focusGeneration: 1,
            destination: .homeVoice
        )
        let chunkA = Data([0x01, 0x02])
        let chunkB1 = Data([0x03, 0x04])
        let chunkB2 = Data([0x05, 0x06])

        // 1. START(A) -> AUDIO(A) -> STOP(A) -> START(B) -> AUDIO(B1) -> handoff(A) -> handoff(B) -> AUDIO(B2) -> STOP(B)
        let startA = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 10, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptA) = startA.last else {
            return XCTFail("Expected auth request for A")
        }
        _ = coord.handleAudioChunk(chunkA)
        _ = coord.handleAudioStop(reason: 0x02)
        _ = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 11, capabilitiesVersion: 0x0100)
        _ = coord.handleAudioChunk(chunkB1)

        let completeA = coord.resolveRemoteStartAuthorization(attemptID: attemptA, session: sessionA)
        XCTAssertTrue(completeA.contains(.replayBufferedEvents([.audio(chunkA)])))
        XCTAssertTrue(completeA.contains(.finishActiveSession(session: sessionA, reason: "remote_stop_2", cancelled: false)))
        guard case .requestHostAuthorizationForRemoteStart(let attemptB) = completeA.last else {
            return XCTFail("Expected immediate promotion to B handoff after A completed")
        }

        let completeBAuth = coord.resolveRemoteStartAuthorization(attemptID: attemptB, session: sessionB)
        XCTAssertTrue(completeBAuth.contains(.replayBufferedEvents([.audio(chunkB1)])))
        XCTAssertEqual(coord.handleAudioChunk(chunkB2), [.processAudio(chunkB2)])
        let stopB = coord.handleAudioStop(reason: 0x02)
        XCTAssertTrue(stopB.contains(.finishActiveSession(session: sessionB, reason: "remote_stop_2", cancelled: false)))

        // 2. Variant where STOP(B) also arrives before handoff(A) completes
        let sessionC = VoiceSessionAuthorization(sessionID: "c", target: ActionPolicyEngine.homeVoiceTarget, focusGeneration: 1, destination: .homeVoice)
        let sessionD = VoiceSessionAuthorization(sessionID: "d", target: ActionPolicyEngine.homeVoiceTarget, focusGeneration: 1, destination: .homeVoice)
        let startC = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 12, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptC) = startC.last else {
            return XCTFail("Expected auth request for C")
        }
        _ = coord.handleAudioChunk(chunkA)
        _ = coord.handleAudioStop(reason: 0x02)
        _ = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 13, capabilitiesVersion: 0x0100)
        _ = coord.handleAudioChunk(chunkB1)
        _ = coord.handleAudioStop(reason: 0x02)

        let resC = coord.resolveRemoteStartAuthorization(attemptID: attemptC, session: sessionC)
        XCTAssertTrue(resC.contains(.finishActiveSession(session: sessionC, reason: "remote_stop_2", cancelled: false)))
        guard case .requestHostAuthorizationForRemoteStart(let attemptD) = resC.last else {
            return XCTFail("Expected promoted auth request for D")
        }
        let resD = coord.resolveRemoteStartAuthorization(attemptID: attemptD, session: sessionD)
        XCTAssertTrue(resD.contains(.replayBufferedEvents([.audio(chunkB1)])))
        XCTAssertTrue(resD.contains(.finishActiveSession(session: sessionD, reason: "remote_stop_2", cancelled: false)))
    }

    func testHardwareTimeoutReason8SeamlesslyReopensAndContinuesUntilRelease() {
        let coord = ATVVVoiceCoordinator()
        let session = VoiceSessionAuthorization(
            sessionID: "long-1",
            target: ActionPolicyEngine.homeVoiceTarget,
            focusGeneration: 1,
            destination: .codingDraft
        )
        let chunk1 = Data([0x10, 0x20, 0x30])
        let chunk2 = Data([0x40, 0x50, 0x60])

        let start1 = coord.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 70, capabilitiesVersion: 0x0100)
        guard case .requestHostAuthorizationForRemoteStart(let attemptID) = start1.last else {
            return XCTFail("Expected auth request")
        }
        _ = coord.resolveRemoteStartAuthorization(attemptID: attemptID, session: session)
        XCTAssertEqual(coord.handleAudioChunk(chunk1), [.processAudio(chunk1)])

        // Hardware 60s timeout (reason=8) arrives while Mic is still held: must reopen seamlessly without finishing!
        let timeoutEffects = coord.handleAudioStop(reason: 0x08)
        XCTAssertTrue(timeoutEffects.contains(.drainAssemblerRemainderIntoSamples))
        XCTAssertTrue(timeoutEffects.contains(.sendMicOpen(codec: 0x02)))
        XCTAssertFalse(timeoutEffects.contains(where: { if case .finishActiveSession = $0 { return true }; return false }))
        XCTAssertEqual(coord.voiceState.diagnosticName, "continuing_after_timeout")

        // Remote reopens stream with new sessionID=71
        let resumeEffects = coord.handleAudioStart(reason: 0x00, codec: 0x02, sessionID: 71, capabilitiesVersion: 0x0100)
        XCTAssertTrue(resumeEffects.contains(.continueActiveSession(attemptID: attemptID, session: session, codec: 0x02, sampleRate: 16_000)))
        XCTAssertEqual(coord.activeSessionID, 71)
        XCTAssertEqual(coord.handleAudioChunk(chunk2), [.processAudio(chunk2)])

        // User finally releases Mic button -> finishes full accumulated session
        let stopEffects = coord.handleAudioStop(reason: 0x02)
        XCTAssertTrue(stopEffects.contains(.finishActiveSession(session: session, reason: "remote_stop_2", cancelled: false)))
        XCTAssertEqual(coord.voiceState, .idle)
    }

    func testHardwareTimeoutReopenEdgeCasesPreserveCapturedAudio() {
        let session = VoiceSessionAuthorization(
            sessionID: "long-edge",
            target: ActionPolicyEngine.homeVoiceTarget,
            focusGeneration: 1,
            destination: .codingDraft
        )

        // 1. User releases button during reopen window
        let coord1 = ATVVVoiceCoordinator()
        guard case .requestHostAuthorizationForRemoteStart(let a1) = coord1.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 1, capabilitiesVersion: 0x0100).last else {
            return XCTFail("Expected auth")
        }
        _ = coord1.resolveRemoteStartAuthorization(attemptID: a1, session: session)
        _ = coord1.handleAudioStop(reason: 0x08)
        let releaseDuringReopen = coord1.handleAudioStop(reason: 0x02)
        XCTAssertTrue(releaseDuringReopen.contains(.finishActiveSession(session: session, reason: "remote_stop_2", cancelled: false)))
        XCTAssertEqual(coord1.voiceState, .idle)

        // 2. Remote rejects MIC_OPEN with error -> preserves captured audio instead of failing/dropping
        let coord2 = ATVVVoiceCoordinator()
        guard case .requestHostAuthorizationForRemoteStart(let a2) = coord2.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 2, capabilitiesVersion: 0x0100).last else {
            return XCTFail("Expected auth")
        }
        _ = coord2.resolveRemoteStartAuthorization(attemptID: a2, session: session)
        _ = coord2.handleAudioStop(reason: 0x08)
        let errEffects = coord2.handleMicOpenError(code: 5)
        XCTAssertTrue(errEffects.contains(.finishActiveSession(session: session, reason: "remote_timeout_reopen_error_5", cancelled: false)))
        XCTAssertEqual(coord2.voiceState, .idle)

        // 3. Reopen times out -> preserves captured audio and enters remote resync
        let coord3 = ATVVVoiceCoordinator()
        guard case .requestHostAuthorizationForRemoteStart(let a3) = coord3.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 3, capabilitiesVersion: 0x0100).last else {
            return XCTFail("Expected auth")
        }
        _ = coord3.resolveRemoteStartAuthorization(attemptID: a3, session: session)
        _ = coord3.handleAudioStop(reason: 0x08)
        let timeoutEffects = coord3.handleMicOpenTimeout(attemptID: a3)
        XCTAssertTrue(timeoutEffects.contains(.finishActiveSession(session: session, reason: "remote_timeout_reopen_timeout", cancelled: false)))
        XCTAssertEqual(coord3.voiceState, .awaitingRemoteSync(acceptsMicOpenError: true))

        // 4. Fresh remote press (reason=0x03) arriving during reopen window MUST finish old session first and request fresh host auth
        let coord4 = ATVVVoiceCoordinator()
        guard case .requestHostAuthorizationForRemoteStart(let a4) = coord4.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 4, capabilitiesVersion: 0x0100).last else {
            return XCTFail("Expected auth")
        }
        _ = coord4.resolveRemoteStartAuthorization(attemptID: a4, session: session)
        _ = coord4.handleAudioStop(reason: 0x08)
        let supersededEffects = coord4.handleAudioStart(reason: 0x03, codec: 0x02, sessionID: 5, capabilitiesVersion: 0x0100)
        guard let finishIdx = supersededEffects.firstIndex(of: .finishActiveSession(session: session, reason: "remote_timeout_superseded", cancelled: false)),
              let resetIdx = supersededEffects.firstIndex(of: .resetAssemblerAndSamples(sampleRate: 16_000)) else {
            return XCTFail("Expected finishActiveSession before resetAssemblerAndSamples, got \(supersededEffects)")
        }
        XCTAssertLessThan(finishIdx, resetIdx)
        XCTAssertTrue(supersededEffects.contains(where: { if case .requestHostAuthorizationForRemoteStart = $0 { return true }; return false }))
        XCTAssertEqual(coord4.voiceState.diagnosticName, "authorizing_remote_start")
    }
}
