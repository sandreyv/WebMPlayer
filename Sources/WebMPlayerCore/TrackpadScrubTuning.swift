import Foundation

public enum TrackpadScrubTuning {
    public static let frameInterval = 1.0 / 60.0
    public static let liveSeekMinimumInterval = frameInterval
    public static let finishDelay = 0.90
    public static let jogIdleDelay = 0.45
    public static let jogMinimumSpeed = 0.05
    /// Fast scrubber drags need headroom; mpv speed is still finite so catch-up uses live seeks when lag is huge.
    public static let jogMaximumSpeed = 64.0
    public static let jogSpeedUpdateThreshold = 0.03
    /// Only the *first* click on the timeline may hard-land; continuous drag never uses this as a pause+seek.
    public static let jogClickLandThreshold = 0.35
    /// If playback lags the scrubber by more than this, boost speed to close the gap.
    public static let jogCatchUpLagThreshold = 0.12
    /// Beyond this lag, velocity play alone cannot keep up — soft keyframe catch-up while still playing.
    public static let jogLiveCatchUpLag = 1.75

    public static func directSeconds(forTrackpadDelta delta: Double, duration: Double?) -> Double {
        let magnitude = abs(delta)
        guard magnitude > 0 else { return 0 }

        let unit = min(max((duration ?? 120) / 4_500.0, 0.018), 0.09)
        let base = magnitude * unit
        let acceleration = pow(magnitude, 1.12) * unit * 0.08
        return (delta >= 0 ? 1 : -1) * (base + acceleration)
    }

    public static func jogSpeed(forStepSeconds seconds: Double, eventInterval: Double) -> Double {
        // Allow longer event gaps during slow thumb motion without collapsing speed to near-zero.
        let interval = min(max(eventInterval, frameInterval), 0.20)
        let rawSpeed = abs(seconds) / interval
        guard rawSpeed.isFinite, rawSpeed > 0 else { return jogMinimumSpeed }
        return min(max(rawSpeed, jogMinimumSpeed), jogMaximumSpeed)
    }

    /// Maps scrubber motion to a signed media step for velocity jog.
    /// When lag behind the target grows, inflate the step so playback catches the thumb.
    public static func jogStepSeconds(
        from previousTarget: Double,
        to target: Double,
        actualTime: Double?,
        eventInterval: Double
    ) -> Double {
        let velocityStep = target - previousTarget
        guard let actualTime else {
            return velocityStep
        }

        let error = target - actualTime
        if abs(error) <= jogCatchUpLagThreshold {
            return velocityStep
        }

        let interval = min(max(eventInterval, frameInterval), 0.20)
        let maxCatchUp = jogMaximumSpeed * interval
        let catchUpMagnitude = min(abs(error), max(abs(error) * 0.9, maxCatchUp))
        let catchUpStep = copysign(catchUpMagnitude, error)

        // Same direction as the hand (or thumb still): push catch-up hard.
        let sameDirection = velocityStep == 0 || (velocityStep > 0) == (error > 0)
        if sameDirection {
            return abs(catchUpStep) >= abs(velocityStep) ? catchUpStep : velocityStep
        }
        // Hand reversed against residual lag: follow the hand.
        return velocityStep
    }

    public static func clampTime(_ value: Double, duration: Double?) -> Double {
        let lowerBound = 0.0
        if let duration {
            return min(max(value, lowerBound), duration)
        }
        return max(value, lowerBound)
    }
}

public struct ScrubLiveSeekCoalescer {
    private let minimumInterval: Double
    private var lastDispatchTime = -Double.greatestFiniteMagnitude
    private var pendingTarget: Double?

    public init(minimumInterval: Double = TrackpadScrubTuning.liveSeekMinimumInterval) {
        self.minimumInterval = minimumInterval
    }

    public var hasPendingTarget: Bool {
        pendingTarget != nil
    }

    public mutating func request(target: Double, now: Double, force: Bool = false) -> Double? {
        pendingTarget = target

        if force || now - lastDispatchTime >= minimumInterval {
            return dispatch(now: now)
        }

        return nil
    }

    public mutating func flushIfDue(now: Double) -> Double? {
        guard pendingTarget != nil, now - lastDispatchTime >= minimumInterval else {
            return nil
        }

        return dispatch(now: now)
    }

    public mutating func flushNow(now: Double) -> Double? {
        guard pendingTarget != nil else { return nil }
        return dispatch(now: now)
    }

    private mutating func dispatch(now: Double) -> Double? {
        let target = pendingTarget
        pendingTarget = nil
        lastDispatchTime = now
        return target
    }
}
