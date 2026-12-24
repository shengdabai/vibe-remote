import Foundation

public enum GestureEvent: Equatable, Sendable {
    case down(button: RemoteButton, source: InputSourceKind, generation: UInt64)
    case shortPress(button: RemoteButton, source: InputSourceKind, generation: UInt64, holdDuration: TimeInterval)
    case longPressTriggered(button: RemoteButton, threshold: TimeInterval, source: InputSourceKind, generation: UInt64)
    case longPressReleased(button: RemoteButton, holdDuration: TimeInterval, source: InputSourceKind, generation: UInt64)
    case repeatTick(button: RemoteButton, source: InputSourceKind, generation: UInt64)
    case upAfterCancel(button: RemoteButton, source: InputSourceKind, generation: UInt64)
}

public extension GestureEvent {
    var source: InputSourceKind {
        switch self {
        case .down(_, let source, _),
             .shortPress(_, let source, _, _),
             .longPressTriggered(_, _, let source, _),
             .longPressReleased(_, _, let source, _),
             .repeatTick(_, let source, _),
             .upAfterCancel(_, let source, _):
            return source
        }
    }
    /// True for an action event whose gesture was invalidated after the event was generated
    /// (for example by an earlier event in the same snapshot batch). Cleanup events never count.
    func isStaleAction(currentGeneration: UInt64) -> Bool {
        switch self {
        case .shortPress(_, _, let gen, _), .longPressTriggered(_, _, _, let gen),
             .longPressReleased(_, _, _, let gen), .repeatTick(_, _, let gen):
            return gen != currentGeneration
        case .down, .upAfterCancel:
            return false
        }
    }
}

public struct GestureConfig: Equatable, Sendable {
    public var debounceSeconds: TimeInterval = 0.03
    public var longPressStandardSeconds: TimeInterval = 0.55
    public var longPressElevatedSeconds: TimeInterval = 0.80
    public var repeatInitialDelaySeconds: TimeInterval = 0.38
    public var repeatIntervalSeconds: TimeInterval = 0.11
    public var maxOrdinaryHoldSeconds: TimeInterval = 10.0
    public var maxMicHoldSeconds: TimeInterval? = nil

    public init(
        debounceSeconds: TimeInterval = 0.03,
        longPressStandardSeconds: TimeInterval = 0.55,
        longPressElevatedSeconds: TimeInterval = 0.80,
        repeatInitialDelaySeconds: TimeInterval = 0.38,
        repeatIntervalSeconds: TimeInterval = 0.11,
        maxOrdinaryHoldSeconds: TimeInterval = 10.0,
        maxMicHoldSeconds: TimeInterval? = nil
    ) {
        self.debounceSeconds = debounceSeconds
        self.longPressStandardSeconds = longPressStandardSeconds
        self.longPressElevatedSeconds = longPressElevatedSeconds
        self.repeatInitialDelaySeconds = repeatInitialDelaySeconds
        self.repeatIntervalSeconds = repeatIntervalSeconds
        self.maxOrdinaryHoldSeconds = maxOrdinaryHoldSeconds
        self.maxMicHoldSeconds = maxMicHoldSeconds
    }
}

/// Deterministic button gesture FSM supporting injectable fake clock and explicit HID event timestamps.
/// Guarantees:
/// - Switch-bounce suppression.
/// - Mode/context generation invalidation: one physical press across mode changes never fires a second action.
/// - `.mic` supports unlimited push-to-talk hold by default (`maxMicHoldSeconds == nil`), while ordinary buttons keep the 10s stuck-key timeout.
/// - Repeat is restricted strictly to buttons allowed in the current context (`repeatEnabled`).
public final class GestureStateMachine {
    public let config: GestureConfig
    private let clock: () -> TimeInterval
    private let longPressThresholdProvider: (RemoteButton) -> TimeInterval?
    private let repeatAllowedProvider: (RemoteButton) -> Bool
    public var repeatEnabled: Bool = true

    private struct ActivePress {
        let button: RemoteButton
        let source: InputSourceKind
        let downAt: TimeInterval
        let generation: UInt64
        let longPressThreshold: TimeInterval?
        let allowsRepeat: Bool
        var longFired: Bool = false
        var invalidated: Bool = false
        var lastRepeatAt: TimeInterval?
    }

    private var activePresses: [RemoteButton: ActivePress] = [:]
    private var lastReleaseAt: [RemoteButton: TimeInterval] = [:]
    private var physicalPressed: [InputSourceKind: Set<RemoteButton>] = [:]
    private var suppressedUntilRelease: [InputSourceKind: Set<RemoteButton>] = [:]
    private var generation: UInt64 = 1

    public init(
        config: GestureConfig = GestureConfig(),
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        longPressThresholdProvider: @escaping (RemoteButton) -> TimeInterval? = { button in
            switch button {
            case .ok, .back, .mute, .input, .power: return 0.80
            case .netflix: return 0.55
            default: return nil
            }
        },
        repeatAllowedProvider: @escaping (RemoteButton) -> Bool = { button in
            button == .up || button == .down
        }
    ) {
        self.config = config
        self.clock = clock
        self.longPressThresholdProvider = longPressThresholdProvider
        self.repeatAllowedProvider = repeatAllowedProvider
    }

    public var currentGeneration: UInt64 { generation }

    /// Marks all currently held buttons as invalidated so releasing them will never fire a second action.
    public func invalidateActiveGestures() {
        generation &+= 1
        for key in activePresses.keys {
            activePresses[key]?.invalidated = true
        }
    }

    /// Marks all currently held presses from a stopped input source as invalidated and suppressed
    /// until an explicit release snapshot from that source arrives (whether disconnect happens
    /// before or after the 10s ordinary stuck-key timeout).
    public func invalidateActivePresses(source: InputSourceKind) {
        generation &+= 1
        var suppressed = suppressedUntilRelease[source] ?? []
        for (button, press) in activePresses where press.source == source {
            activePresses[button]?.invalidated = true
            suppressed.insert(button)
        }
        if let heldPhysically = physicalPressed[source] {
            suppressed.formUnion(heldPhysically)
        }
        if !suppressed.isEmpty {
            suppressedUntilRelease[source] = suppressed
        }
    }

    /// Updates the full snapshot of currently pressed ordinary buttons from a HID/log frame.
    public func applySnapshot(
        _ pressedButtons: Set<RemoteButton>,
        source: InputSourceKind,
        eventTimestamp: TimeInterval? = nil
    ) -> [GestureEvent] {
        let now = eventTimestamp ?? clock()
        var events: [GestureEvent] = []
        let ordinaryPressed = pressedButtons.subtracting([.mic])
        if ordinaryPressed.isEmpty {
            physicalPressed.removeValue(forKey: source)
        } else {
            physicalPressed[source] = ordinaryPressed
        }

        if var suppressed = suppressedUntilRelease[source] {
            suppressed = suppressed.intersection(ordinaryPressed)
            if suppressed.isEmpty {
                suppressedUntilRelease.removeValue(forKey: source)
            } else {
                suppressedUntilRelease[source] = suppressed
            }
        }

        for (button, press) in activePresses where button != .mic && !pressedButtons.contains(button) {
            if press.source == source {
                events.append(contentsOf: handleRelease(button: button, press: press, now: now))
            }
        }

        let stillSuppressed = suppressedUntilRelease[source] ?? []
        for button in pressedButtons.sorted(by: { $0.rawValue < $1.rawValue }) where button != .mic {
            if stillSuppressed.contains(button) {
                continue
            }
            if activePresses[button] == nil {
                if let lastUp = lastReleaseAt[button], (now - lastUp) < config.debounceSeconds {
                    continue
                }
                let press = ActivePress(
                    button: button,
                    source: source,
                    downAt: now,
                    generation: generation,
                    longPressThreshold: longPressThresholdProvider(button),
                    allowsRepeat: repeatEnabled && repeatAllowedProvider(button)
                )
                activePresses[button] = press
                events.append(.down(button: button, source: source, generation: press.generation))
            }
        }

        return events
    }

    /// Handles an explicit single-button down/up edge (e.g., Mic ATVV key).
    public func handleEdge(
        button: RemoteButton,
        isDown: Bool,
        source: InputSourceKind,
        eventTimestamp: TimeInterval? = nil
    ) -> [GestureEvent] {
        let now = eventTimestamp ?? clock()
        if isDown {
            if activePresses[button] != nil { return [] }
            if let lastUp = lastReleaseAt[button], (now - lastUp) < config.debounceSeconds {
                return []
            }
            let press = ActivePress(
                button: button,
                source: source,
                downAt: now,
                generation: generation,
                longPressThreshold: longPressThresholdProvider(button),
                allowsRepeat: repeatEnabled && repeatAllowedProvider(button)
            )
            activePresses[button] = press
            return [.down(button: button, source: source, generation: press.generation)]
        } else {
            guard let press = activePresses[button] else { return [] }
            return handleRelease(button: button, press: press, now: now)
        }
    }

    /// Advances timers (long-press triggers, repeat ticks, and stuck-key safety release).
    public func tick() -> [GestureEvent] {
        let now = clock()
        var events: [GestureEvent] = []

        for button in Array(activePresses.keys).sorted(by: { $0.rawValue < $1.rawValue }) {
            guard var press = activePresses[button] else { continue }
            let elapsed = now - press.downAt
            let maxHold: TimeInterval? = (button == .mic) ? config.maxMicHoldSeconds : config.maxOrdinaryHoldSeconds

            if let maxHold, elapsed >= maxHold {
                activePresses.removeValue(forKey: button)
                lastReleaseAt[button] = now
                events.append(.upAfterCancel(button: button, source: press.source, generation: press.generation))
                continue
            }

            if press.invalidated || press.generation != generation {
                continue
            }

            if let threshold = press.longPressThreshold, !press.longFired, elapsed >= threshold {
                press.longFired = true
                activePresses[button] = press
                events.append(.longPressTriggered(button: button, threshold: threshold, source: press.source, generation: press.generation))
                continue
            }

            if repeatEnabled && press.allowsRepeat && !press.longFired && elapsed >= config.repeatInitialDelaySeconds {
                let lastTick = press.lastRepeatAt ?? (press.downAt + config.repeatInitialDelaySeconds - config.repeatIntervalSeconds)
                if (now - lastTick) >= config.repeatIntervalSeconds {
                    press.lastRepeatAt = now
                    activePresses[button] = press
                    events.append(.repeatTick(button: button, source: press.source, generation: press.generation))
                }
            }
        }

        return events
    }

    private func handleRelease(button: RemoteButton, press: ActivePress, now: TimeInterval) -> [GestureEvent] {
        activePresses.removeValue(forKey: button)
        lastReleaseAt[button] = now
        if press.invalidated || press.generation != generation {
            return [.upAfterCancel(button: button, source: press.source, generation: press.generation)]
        }
        let duration = max(0, now - press.downAt)
        if press.longFired {
            return [.longPressReleased(button: button, holdDuration: duration, source: press.source, generation: press.generation)]
        }
        if let threshold = press.longPressThreshold, duration >= threshold {
            return [
                .longPressTriggered(button: button, threshold: threshold, source: press.source, generation: press.generation),
                .longPressReleased(button: button, holdDuration: duration, source: press.source, generation: press.generation)
            ]
        }
        if press.lastRepeatAt != nil {
            return [.upAfterCancel(button: button, source: press.source, generation: press.generation)]
        }
        return [.shortPress(button: button, source: press.source, generation: press.generation, holdDuration: duration)]
    }
}
