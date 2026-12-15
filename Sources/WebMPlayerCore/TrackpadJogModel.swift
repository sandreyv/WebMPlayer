public struct TrackpadJogUpdate: Equatable {
    public let latestTarget: Double
    public let stepSeconds: Double
    public let eventInterval: Double
    public let dispatchTarget: Double?

    public init(latestTarget: Double, stepSeconds: Double, eventInterval: Double, dispatchTarget: Double?) {
        self.latestTarget = latestTarget
        self.stepSeconds = stepSeconds
        self.eventInterval = eventInterval
        self.dispatchTarget = dispatchTarget
    }
}

public struct TrackpadJogModel {
    public private(set) var targetTime: Double?
    public private(set) var duration: Double?

    private var liveSeekCoalescer: ScrubLiveSeekCoalescer
    private var lastEventTime: Double?

    public init(
        liveSeekCoalescer: ScrubLiveSeekCoalescer = ScrubLiveSeekCoalescer()
    ) {
        self.liveSeekCoalescer = liveSeekCoalescer
    }

    public var isActive: Bool {
        targetTime != nil
    }

    public mutating func begin(currentTime: Double, duration: Double?) {
        self.targetTime = TrackpadScrubTuning.clampTime(currentTime, duration: duration)
        self.duration = duration
        liveSeekCoalescer = ScrubLiveSeekCoalescer()
        lastEventTime = nil
    }

    public mutating func handle(delta: Double, now: Double) -> TrackpadJogUpdate? {
        applyScrubStep(
            TrackpadScrubTuning.directSeconds(forTrackpadDelta: delta, duration: duration),
            now: now
        )
    }

    public mutating func tick(now: Double) -> Double? {
        liveSeekCoalescer.flushIfDue(now: now)
    }

    public mutating func finish() -> Double? {
        let target = targetTime
        reset()
        return target
    }

    public mutating func reset() {
        targetTime = nil
        duration = nil
        liveSeekCoalescer = ScrubLiveSeekCoalescer()
        lastEventTime = nil
    }

    private mutating func applyScrubStep(_ seconds: Double, now: Double) -> TrackpadJogUpdate? {
        guard abs(seconds) > 0.000_001, let currentTarget = targetTime else { return nil }

        let nextTarget = TrackpadScrubTuning.clampTime(currentTarget + seconds, duration: duration)
        guard abs(nextTarget - currentTarget) > 0.000_001 else { return nil }

        targetTime = nextTarget
        let eventInterval = lastEventTime.map { max(now - $0, TrackpadScrubTuning.frameInterval) }
            ?? TrackpadScrubTuning.frameInterval
        lastEventTime = now

        return TrackpadJogUpdate(
            latestTarget: nextTarget,
            stepSeconds: nextTarget - currentTarget,
            eventInterval: eventInterval,
            dispatchTarget: liveSeekCoalescer.request(target: nextTarget, now: now)
        )
    }
}
