public struct TrackpadScrubSession {
    public private(set) var isActive = false
    public private(set) var startedWhilePaused = true

    public init() {}

    @discardableResult
    public mutating func begin(wasPaused: Bool) -> Bool {
        isActive = true
        startedWhilePaused = wasPaused
        return !wasPaused
    }

    @discardableResult
    public mutating func finish() -> Bool {
        let shouldResume = isActive && !startedWhilePaused
        reset()
        return shouldResume
    }

    @discardableResult
    public mutating func cancel() -> Bool {
        let shouldResume = isActive && !startedWhilePaused
        reset()
        return shouldResume
    }

    public mutating func reset() {
        isActive = false
        startedWhilePaused = true
    }
}
