public enum TimelineDisplayTime {
    public static func resolve(
        duration: Double,
        engineTime: Double?,
        sliderValue: Double,
        isTimelineTracking: Bool,
        gestureTargetTime: Double?
    ) -> Double {
        if isTimelineTracking {
            return TrackpadScrubTuning.clampTime(sliderValue, duration: duration)
        }

        if let gestureTargetTime {
            return TrackpadScrubTuning.clampTime(gestureTargetTime, duration: duration)
        }

        return TrackpadScrubTuning.clampTime(engineTime ?? 0, duration: duration)
    }
}

public enum ProjectedPlaybackTime {
    public static func shouldRelease(
        actualTime: Double,
        targetTime: Double,
        initialActualTime: Double?,
        tolerance: Double
    ) -> Bool {
        if abs(actualTime - targetTime) <= tolerance {
            return true
        }

        guard let initialActualTime else {
            return false
        }

        let initialDistance = abs(targetTime - initialActualTime)
        guard initialDistance > tolerance else {
            return true
        }

        let currentDistance = abs(targetTime - actualTime)
        if currentDistance <= max(tolerance, initialDistance * 0.08) {
            return true
        }

        let direction = targetTime - initialActualTime
        if direction > 0, actualTime >= targetTime {
            return true
        }
        if direction < 0, actualTime <= targetTime {
            return true
        }

        let movedTowardTarget = abs(actualTime - initialActualTime) >= initialDistance * 0.75
        return movedTowardTarget && currentDistance < initialDistance
    }
}
