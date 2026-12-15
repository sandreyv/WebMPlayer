import Foundation

public enum PlaybackScrollIntent: Equatable {
    case scrub(delta: Double)
    case pan(deltaX: Double, deltaY: Double)
    case finishScrub
    case ignore
}

public enum PlaybackScrollRouter {
    public static func intent(
        deltaX: Double,
        deltaY: Double,
        isMomentum: Bool,
        isVideoZoomed: Bool,
        isPlaybackControlLocation: Bool,
        minimumScrubDelta: Double = 0.001
    ) -> PlaybackScrollIntent {
        if isMomentum {
            return .ignore
        }

        if isVideoZoomed && !isPlaybackControlLocation {
            return .pan(deltaX: deltaX, deltaY: deltaY)
        }

        // The stronger axis wins. A sideways swipe with a 1-point vertical tremble used to scrub
        // by the tremble and drop the sideways motion: half the distance (report item 11).
        if abs(deltaY) >= abs(deltaX) {
            return abs(deltaY) >= minimumScrubDelta ? .scrub(delta: -deltaY) : .ignore
        }
        return abs(deltaX) >= minimumScrubDelta ? .scrub(delta: deltaX) : .ignore
    }

    public static func intent(
        deltaX: Double,
        deltaY: Double,
        momentumPhaseRawValue: UInt,
        isVideoZoomed: Bool,
        isPlaybackControlLocation: Bool,
        minimumScrubDelta: Double = 0.001
    ) -> PlaybackScrollIntent {
        let hasMomentum = momentumPhaseRawValue != 0
        let ended = (momentumPhaseRawValue & 8) != 0
        let cancelled = (momentumPhaseRawValue & 16) != 0

        if hasMomentum {
            return ended || cancelled ? .finishScrub : .ignore
        }

        return intent(
            deltaX: deltaX,
            deltaY: deltaY,
            isMomentum: false,
            isVideoZoomed: isVideoZoomed,
            isPlaybackControlLocation: isPlaybackControlLocation,
            minimumScrubDelta: minimumScrubDelta
        )
    }
}
