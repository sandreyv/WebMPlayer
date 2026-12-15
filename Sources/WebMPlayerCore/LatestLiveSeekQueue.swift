public struct LatestLiveSeekQueue {
    public private(set) var isInFlight = false
    public private(set) var pendingTarget: Double?

    public init() {}

    public mutating func request(_ target: Double) -> Double? {
        pendingTarget = target
        return dispatchIfReady()
    }

    public mutating func completeInFlight() -> Double? {
        isInFlight = false
        return dispatchIfReady()
    }

    public mutating func settle() {
        pendingTarget = nil
        isInFlight = false
    }

    private mutating func dispatchIfReady() -> Double? {
        guard !isInFlight, let target = pendingTarget else {
            return nil
        }

        pendingTarget = nil
        isInFlight = true
        return target
    }
}
