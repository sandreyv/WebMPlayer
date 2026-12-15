import AppKit
import WebMPlayerCore

/// Trackpad scrub: maps finger motion onto absolute media time and frame-scrubs there
/// (QuickTime-style position lock — not velocity playback).
@MainActor
final class TrackpadScrubEngine {
    weak var playbackEngine: MpvPlaybackEngine?

    /// Optional 1 fps strip. When it returns an image, decode seeks are skipped during drag.
    var previewImageProvider: ((Double) -> NSImage?)?
    var onPreviewImage: ((NSImage?) -> Void)?

    private var isActive = false
    private var targetTime: Double?
    private var duration: Double?
    private var wasPlayingBeforeScrub = false
    /// Counts exact landings; only the latest one may hide the preview.
    private var landingCount: UInt64 = 0
    /// A mouse wheel sends no gesture phases, so "fingers lifted" never comes and the scrub
    /// stood paused for good (report item 10). Such a scrub lands by itself after a short quiet time.
    private var phaselessFinishTimer: Timer?
    static let phaselessFinishDelay: TimeInterval = 0.3
    /// A classic wheel counts lines, a trackpad counts points. AppKit scroll views take a line
    /// as 10 points; the same count gives the wheel the trackpad tuning.
    static let pointsPerWheelLine = 10.0

    var onDisplayTimeChanged: (() -> Void)?
    /// An exact landing finished (for a message when the file ends before the target).
    var onLanding: ((MpvPlaybackEngine.ScrubLanding) -> Void)?

    var isScrubbing: Bool {
        isActive
    }

    /// Thumb/finger media time while scrubbing — UI should show this, not demuxer lag.
    var displayTime: Double? {
        targetTime
    }

    /// `isPreciseDelta` is `NSEvent.hasPreciseScrollingDeltas`: false for a classic wheel (lines, not points).
    func handle(delta: CGFloat, phase: NSEvent.Phase, isPreciseDelta: Bool = true) {
        guard let playbackEngine else { return }

        if phase.contains(.ended) || phase.contains(.cancelled) {
            finishNow()
            return
        }

        if !isActive {
            begin(with: playbackEngine)
        }
        if phase.isEmpty {
            schedulePhaselessFinish()
        } else {
            phaselessFinishTimer?.invalidate()
            phaselessFinishTimer = nil
        }

        guard var currentTarget = targetTime else { return }

        let points = isPreciseDelta ? Double(delta) : Double(delta) * Self.pointsPerWheelLine
        let step = TrackpadScrubTuning.directSeconds(forTrackpadDelta: points, duration: duration)
        guard abs(step) > 0.000_001 else { return }

        currentTarget = TrackpadScrubTuning.clampTime(currentTarget + step, duration: duration)
        targetTime = currentTarget
        applyScrub(to: currentTarget, engine: playbackEngine)
        onDisplayTimeChanged?()
    }

    func finishNow() {
        guard let playbackEngine, isActive else {
            reset()
            return
        }

        let finalTarget = targetTime
        // Exact land while the preview still covers the GL surface; the overlay goes away when
        // the frame is there. The window keeps working meanwhile (on 4K it stood still ~1.5 s).
        landingCount &+= 1
        let landing = landingCount
        playbackEngine.endPositionScrub(at: finalTarget, resumeIfNeeded: wasPlayingBeforeScrub) { [weak self] result in
            self?.landingFinished(landing, result: result)
        }
        reset()
        onDisplayTimeChanged?()
    }

    func cancel() {
        if isActive {
            // Honor last finger time on cancel too (don't drop back to demuxer time).
            landingCount &+= 1
            let landing = landingCount
            playbackEngine?.endPositionScrub(at: targetTime, resumeIfNeeded: false) { [weak self] result in
                self?.landingFinished(landing, result: result)
            }
        } else {
            playbackEngine?.cancelLiveSeekPreview()
            onPreviewImage?(nil)
        }
        reset()
        onDisplayTimeChanged?()
    }

    /// Exact landing done: hide the preview unless a new scrub has started since.
    private func landingFinished(_ landing: UInt64, result: MpvPlaybackEngine.ScrubLanding) {
        guard landing == landingCount, !isActive else { return }
        onPreviewImage?(nil)
        onDisplayTimeChanged?()
        onLanding?(result)
    }

    private func begin(with playbackEngine: MpvPlaybackEngine) {
        _ = playbackEngine.refreshPausedState()
        // During the last exact landing mpv stands paused; what counts is whether it will play on.
        wasPlayingBeforeScrub = playbackEngine.pendingLandingWillResume ?? !playbackEngine.isPaused
        duration = playbackEngine.duration()
        targetTime = playbackEngine.displayTime() ?? playbackEngine.currentTime() ?? 0
        isActive = true
        playbackEngine.beginPositionScrub(wasPlaying: wasPlayingBeforeScrub)
        if let targetTime {
            applyScrub(to: targetTime, engine: playbackEngine)
        }
    }

    private func applyScrub(to time: Double, engine: MpvPlaybackEngine) {
        // Prefer cache whenever provider returns a frame (includes nearest-second fallback).
        if let image = previewImageProvider?(time) {
            onPreviewImage?(image)
            engine.noteScrubPreviewTime(time, wasPlayingIfStarting: wasPlayingBeforeScrub)
            return
        }
        onPreviewImage?(nil)
        engine.scrubToPosition(time)
    }

    private func schedulePhaselessFinish() {
        phaselessFinishTimer?.invalidate()
        let timer = Timer(timeInterval: Self.phaselessFinishDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.phaselessFinishTimer = nil
                self.finishNow()
            }
        }
        phaselessFinishTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func reset() {
        phaselessFinishTimer?.invalidate()
        phaselessFinishTimer = nil
        isActive = false
        targetTime = nil
        duration = nil
        wasPlayingBeforeScrub = false
    }
}
