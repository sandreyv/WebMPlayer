import Foundation
import WebMPlayerCore

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func checkClose(_ actual: Double, _ expected: Double, tolerance: Double, _ message: String) {
    check(abs(actual - expected) <= tolerance, "\(message): got \(actual), expected \(expected)")
}

private let packageRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func sourceText(_ relativePath: String) -> String {
    let url = packageRoot.appendingPathComponent(relativePath)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
        fputs("FAIL: could not read source file \(relativePath)\n", stderr)
        exit(1)
    }
    return text
}

for extensionName in SupportedVideoFile.supportedExtensions {
    check(
        SupportedVideoFile.canOpen(URL(fileURLWithPath: "/tmp/Movie.\(extensionName.uppercased())")),
        "accepts case-insensitive .\(extensionName)"
    )
}
for extensionName in ["webm", "mkv", "mp4", "mov", "avi", "m2ts", "ogv", "wmv", "mxf"] {
    check(
        SupportedVideoFile.supportedExtensions.contains(extensionName),
        "popular container registry includes .\(extensionName)"
    )
}
check(!SupportedVideoFile.canOpen(URL(fileURLWithPath: "/tmp/Movie.txt")), "rejects a non-video text file")
check(!SupportedVideoFile.canOpen(URL(fileURLWithPath: "/tmp/Movie.jpeg")), "rejects a still image")
check(
    SupportedVideoFile.displayName(for: URL(fileURLWithPath: "/tmp/archive.clip.mkv")) == "archive.clip",
    "drops only final extension"
)

checkClose(
    TrackpadScrubTuning.directSeconds(forTrackpadDelta: 1, duration: 12),
    0.01944,
    tolerance: 0.00001,
    "short videos keep tiny trackpad deltas visible"
)
checkClose(
    TrackpadScrubTuning.directSeconds(forTrackpadDelta: -1, duration: 12),
    -0.01944,
    tolerance: 0.00001,
    "negative trackpad deltas scrub backward symmetrically"
)
checkClose(
    TrackpadScrubTuning.directSeconds(forTrackpadDelta: 1, duration: 7_200),
    0.0972,
    tolerance: 0.00001,
    "long videos use a capped per-delta unit"
)
checkClose(TrackpadScrubTuning.clampTime(-4, duration: 12), 0, tolerance: 0, "scrub target clamps to start")
checkClose(TrackpadScrubTuning.clampTime(20, duration: 12), 12, tolerance: 0, "scrub target clamps to duration")
checkClose(
    TrackpadScrubTuning.liveSeekMinimumInterval,
    TrackpadScrubTuning.frameInterval,
    tolerance: 0.000_001,
    "live seek is capped to display-frame cadence"
)
check(
    TrackpadScrubTuning.finishDelay >= 0.80,
    "scrub finish debounce should not exact-land during normal trackpad event gaps"
)
check(
    TrackpadScrubTuning.jogIdleDelay >= 0.20,
    "jog playback should survive normal trackpad event gaps instead of stop-starting"
)
checkClose(
    TrackpadScrubTuning.jogSpeed(forStepSeconds: 1.0 / 60.0, eventInterval: 1.0 / 60.0),
    1,
    tolerance: 0.000_001,
    "jog speed maps one frame of finger motion per frame to realtime playback"
)
checkClose(
    TrackpadScrubTuning.jogSpeed(forStepSeconds: 4, eventInterval: 0.01),
    TrackpadScrubTuning.jogMaximumSpeed,
    tolerance: 0.000_001,
    "jog speed clamps aggressive trackpad bursts"
)
check(
    TrackpadScrubTuning.jogMaximumSpeed >= 32,
    "jog max speed must cover fast QuickTime-style scrubber drags"
)
check(
    TrackpadScrubTuning.jogClickLandThreshold > 0 && TrackpadScrubTuning.jogClickLandThreshold < 1.0,
    "click-land is only for the first mouseDown sample, not continuous drag"
)
check(
    TrackpadScrubTuning.jogLiveCatchUpLag > TrackpadScrubTuning.jogCatchUpLagThreshold,
    "live catch-up lag must be above fine speed catch-up"
)
checkClose(
    TrackpadScrubTuning.jogStepSeconds(from: 10, to: 10.2, actualTime: 10.1, eventInterval: 1.0 / 60.0),
    0.2,
    tolerance: 0.000_001,
    "in-sync scrubber motion uses pure velocity step"
)
check(
    TrackpadScrubTuning.jogStepSeconds(from: 10, to: 10.05, actualTime: 9.5, eventInterval: 1.0 / 60.0) > 0.05,
    "lagging playback inflates jog step to catch the scrubber"
)
checkClose(
    TrackpadScrubTuning.jogStepSeconds(from: 12, to: 11.5, actualTime: 11.55, eventInterval: 1.0 / 60.0),
    -0.5,
    tolerance: 0.000_001,
    "backward scrubber motion keeps a negative step"
)

var coalescer = ScrubLiveSeekCoalescer(minimumInterval: 0.10)
checkClose(coalescer.request(target: 1, now: 0) ?? -1, 1, tolerance: 0, "first live seek dispatches immediately")
check(coalescer.request(target: 2, now: 0.03) == nil, "rapid live seek is held")
check(coalescer.request(target: 3, now: 0.06) == nil, "newer target replaces older held target")
checkClose(coalescer.flushIfDue(now: 0.11) ?? -1, 3, tolerance: 0, "coalescer dispatches latest held target")
check(coalescer.flushIfDue(now: 0.12) == nil, "coalescer does not redispatch without a pending target")

switch PlaybackScrollRouter.intent(
    deltaX: 0,
    deltaY: 4,
    isMomentum: false,
    isVideoZoomed: false,
    isPlaybackControlLocation: false
) {
case .scrub(let delta):
    checkClose(delta, -4, tolerance: 0, "vertical playback scroll maps to timeline scrub")
default:
    check(false, "vertical playback scroll must scrub")
}

switch PlaybackScrollRouter.intent(
    deltaX: 0,
    deltaY: 0.005,
    isMomentum: false,
    isVideoZoomed: false,
    isPlaybackControlLocation: false
) {
case .scrub(let delta):
    checkClose(delta, -0.005, tolerance: 0, "micro vertical playback scroll maps to timeline scrub")
default:
    check(false, "micro vertical playback scroll must not be ignored")
}

switch PlaybackScrollRouter.intent(
    deltaX: 3,
    deltaY: 0,
    isMomentum: false,
    isVideoZoomed: false,
    isPlaybackControlLocation: false
) {
case .scrub(let delta):
    checkClose(delta, 3, tolerance: 0, "horizontal playback scroll maps to timeline scrub")
default:
    check(false, "horizontal playback scroll must scrub")
}

switch PlaybackScrollRouter.intent(
    deltaX: 2,
    deltaY: -6,
    isMomentum: false,
    isVideoZoomed: true,
    isPlaybackControlLocation: false
) {
case .pan(let deltaX, let deltaY):
    checkClose(deltaX, 2, tolerance: 0, "zoomed scroll outside controls pans x")
    checkClose(deltaY, -6, tolerance: 0, "zoomed scroll outside controls pans y")
default:
    check(false, "zoomed scroll outside controls must pan the video")
}

switch PlaybackScrollRouter.intent(
    deltaX: 2,
    deltaY: -6,
    isMomentum: false,
    isVideoZoomed: true,
    isPlaybackControlLocation: true
) {
case .scrub(let delta):
    checkClose(delta, 6, tolerance: 0, "zoomed scroll over controls still scrubs playback")
default:
    check(false, "zoomed scroll over controls must scrub playback")
}

// Report item 11: a sideways swipe with a small vertical tremble scrubbed by the tremble.
switch PlaybackScrollRouter.intent(
    deltaX: 5,
    deltaY: 1,
    isMomentum: false,
    isVideoZoomed: false,
    isPlaybackControlLocation: false
) {
case .scrub(let delta):
    checkClose(delta, 5, tolerance: 0, "sideways swipe with a vertical tremble scrubs by the sideways motion")
default:
    check(false, "sideways swipe with a vertical tremble must scrub")
}

switch PlaybackScrollRouter.intent(
    deltaX: 1,
    deltaY: -5,
    isMomentum: false,
    isVideoZoomed: false,
    isPlaybackControlLocation: false
) {
case .scrub(let delta):
    checkClose(delta, 5, tolerance: 0, "vertical swipe with a sideways tremble scrubs by the vertical motion")
default:
    check(false, "vertical swipe with a sideways tremble must scrub")
}

check(
    PlaybackScrollRouter.intent(
        deltaX: 12,
        deltaY: 0,
        isMomentum: true,
        isVideoZoomed: false,
        isPlaybackControlLocation: true
    ) == .ignore,
    "legacy momentum bool ignores instead of prematurely finishing scrub"
)

check(
    PlaybackScrollRouter.intent(
        deltaX: 12,
        deltaY: 0,
        momentumPhaseRawValue: 4,
        isVideoZoomed: false,
        isPlaybackControlLocation: true
    ) == .ignore,
    "momentum changed does not finish scrub early"
)

check(
    PlaybackScrollRouter.intent(
        deltaX: 0,
        deltaY: 0,
        momentumPhaseRawValue: 8,
        isVideoZoomed: false,
        isPlaybackControlLocation: true
    ) == .finishScrub,
    "momentum ended finishes scrub"
)

check(
    PlaybackScrollRouter.intent(
        deltaX: 0,
        deltaY: 0,
        momentumPhaseRawValue: 16,
        isVideoZoomed: false,
        isPlaybackControlLocation: true
    ) == .finishScrub,
    "momentum cancelled finishes scrub"
)

var liveSeekQueue = LatestLiveSeekQueue()
checkClose(liveSeekQueue.request(1) ?? -1, 1, tolerance: 0, "first live seek queues immediately")
check(liveSeekQueue.request(2) == nil, "second live seek waits while one is in flight")
check(liveSeekQueue.request(3) == nil, "new live seek replaces older pending target")
checkClose(liveSeekQueue.pendingTarget ?? -1, 3, tolerance: 0, "pending live seek stores only latest target")
checkClose(liveSeekQueue.completeInFlight() ?? -1, 3, tolerance: 0, "completion dispatches latest pending target")
check(liveSeekQueue.pendingTarget == nil, "dispatch clears stale pending target")
check(liveSeekQueue.request(4) == nil, "request during new in-flight seek waits")
checkClose(liveSeekQueue.pendingTarget ?? -1, 4, tolerance: 0, "new request replaces any stale target after dispatch")
liveSeekQueue.settle()
check(!liveSeekQueue.isInFlight, "settle clears in-flight state")
check(liveSeekQueue.pendingTarget == nil, "settle clears pending live target")

checkClose(
    TimelineDisplayTime.resolve(
        duration: 100,
        engineTime: 4,
        sliderValue: 8,
        isTimelineTracking: false,
        gestureTargetTime: 42
    ),
    42,
    tolerance: 0,
    "gesture target wins over stale mpv time while trackpad scrubbing"
)
checkClose(
    TimelineDisplayTime.resolve(
        duration: 100,
        engineTime: 4,
        sliderValue: 8,
        isTimelineTracking: true,
        gestureTargetTime: 42
    ),
    8,
    tolerance: 0,
    "direct timeline drag wins over gesture target"
)
checkClose(
    TimelineDisplayTime.resolve(
        duration: 100,
        engineTime: 4,
        sliderValue: 8,
        isTimelineTracking: false,
        gestureTargetTime: 120
    ),
    100,
    tolerance: 0,
    "timeline display clamps gesture target to duration"
)
checkClose(
    TimelineDisplayTime.resolve(
        duration: 100,
        engineTime: nil,
        sliderValue: 8,
        isTimelineTracking: false,
        gestureTargetTime: nil
    ),
    0,
    tolerance: 0,
    "timeline display falls back to zero without engine time"
)
check(
    !ProjectedPlaybackTime.shouldRelease(
        actualTime: 80,
        targetTime: 40,
        initialActualTime: 80,
        tolerance: 0.08
    ),
    "projected time holds target while mpv still reports the old backward-seek time"
)
check(
    ProjectedPlaybackTime.shouldRelease(
        actualTime: 40.03,
        targetTime: 40,
        initialActualTime: 80,
        tolerance: 0.08
    ),
    "projected time releases when mpv reaches backward-seek target"
)
check(
    ProjectedPlaybackTime.shouldRelease(
        actualTime: 60.2,
        targetTime: 60,
        initialActualTime: 20,
        tolerance: 0.08
    ),
    "projected time releases after forward seek crosses target"
)
check(
    ProjectedPlaybackTime.shouldRelease(
        actualTime: 43,
        targetTime: 40,
        initialActualTime: 80,
        tolerance: 0.08
    ),
    "projected time releases when mpv has clearly moved most of the way toward a backward target"
)

var pausedSession = TrackpadScrubSession()
check(!pausedSession.begin(wasPaused: true), "paused scrub session does not pause playback again")
check(pausedSession.isActive, "paused scrub session becomes active")
check(!pausedSession.finish(), "paused scrub session does not resume playback")
check(!pausedSession.isActive, "finish clears paused scrub session")

var playingSession = TrackpadScrubSession()
check(playingSession.begin(wasPaused: false), "playing scrub session pauses playback while scrubbing")
check(!playingSession.startedWhilePaused, "playing scrub session records original playback state")
check(playingSession.finish(), "playing scrub session resumes playback after exact seek")
check(!playingSession.isActive, "finish clears playing scrub session")

var cancelledPlayingSession = TrackpadScrubSession()
check(cancelledPlayingSession.begin(wasPaused: false), "playing scrub session pauses before cancellable scrub")
check(cancelledPlayingSession.cancel(), "cancel resumes playback only when scrub started while playing")
check(!cancelledPlayingSession.isActive, "cancel clears playing scrub session")

var jog = TrackpadJogModel()
jog.begin(currentTime: 5, duration: 12)
let firstJogDispatch = jog.handle(delta: 1, now: 0)
check(firstJogDispatch?.dispatchTarget != nil, "first jog delta dispatches a visible live seek")
checkClose(firstJogDispatch?.latestTarget ?? -1, jog.targetTime ?? -2, tolerance: 0, "first jog update exposes latest target for immediate UI")
check(firstJogDispatch?.stepSeconds ?? 0 > 0, "first positive jog update exposes forward live motion")
checkClose(firstJogDispatch?.eventInterval ?? -1, TrackpadScrubTuning.frameInterval, tolerance: 0, "first jog update uses display-frame interval")
check(jog.targetTime ?? 0 > 5, "positive jog delta advances target time")
let previousJogTarget = jog.targetTime ?? 0
let heldJogDispatch = jog.handle(delta: 1, now: 0.01)
check(heldJogDispatch?.dispatchTarget == nil, "rapid jog deltas coalesce instead of overdriving mpv")
check(heldJogDispatch?.stepSeconds ?? 0 > 0, "coalesced positive jog still exposes forward live motion")
checkClose(heldJogDispatch?.eventInterval ?? -1, TrackpadScrubTuning.frameInterval, tolerance: 0, "rapid jog interval is clamped to display-frame cadence")
check(jog.targetTime ?? 0 > previousJogTarget, "coalesced jog still updates target time")
checkClose(heldJogDispatch?.latestTarget ?? -1, jog.targetTime ?? -2, tolerance: 0, "coalesced jog exposes latest target before mpv dispatch")
let latestJogTarget = jog.targetTime ?? 0
checkClose(jog.tick(now: 0.04) ?? -1, latestJogTarget, tolerance: 0, "jog tick dispatches latest coalesced target")
let targetAfterDispatch = jog.targetTime ?? -1
check(jog.tick(now: 0.08) == nil, "jog tick does not synthesize motion after pending target dispatches")
checkClose(jog.targetTime ?? -1, targetAfterDispatch, tolerance: 0, "jog target stays still without new finger delta")
let expectedExactJogTarget = jog.targetTime ?? -1
let exactJogTarget = jog.finish()
checkClose(exactJogTarget ?? -1, expectedExactJogTarget, tolerance: 0, "finish returns exact target before resetting jog state")
check(!jog.isActive, "finish deactivates jog model")

var clampedJog = TrackpadJogModel()
clampedJog.begin(currentTime: 0.01, duration: 1)
_ = clampedJog.handle(delta: -20, now: 0)
checkClose(clampedJog.targetTime ?? -1, 0, tolerance: 0, "negative jog clamps at video start")
clampedJog.begin(currentTime: 0.99, duration: 1)
_ = clampedJog.handle(delta: 20, now: 0)
checkClose(clampedJog.targetTime ?? -1, 1, tolerance: 0, "positive jog clamps at video end")

let aspectFitCrop = try VisibleVideoRegionMapper.sourceCrop(
    sourceWidth: 1920,
    sourceHeight: 1080,
    geometry: MPVRenderedVideoGeometry(
        viewportWidth: 1000,
        viewportHeight: 600,
        marginLeft: 0,
        marginRight: 0,
        marginTop: 18.75,
        marginBottom: 18.75
    )
)
check(
    aspectFitCrop == SourcePixelCrop(x: 0, y: 0, width: 1920, height: 1080),
    "letterbox bars outside the rendered video must not shrink the native source crop"
)

let centeredZoomCrop = try VisibleVideoRegionMapper.sourceCrop(
    sourceWidth: 1920,
    sourceHeight: 1080,
    geometry: MPVRenderedVideoGeometry(
        viewportWidth: 1000,
        viewportHeight: 500,
        marginLeft: -500,
        marginRight: -500,
        marginTop: -250,
        marginBottom: -250
    )
)
check(
    centeredZoomCrop == SourcePixelCrop(x: 480, y: 270, width: 960, height: 540),
    "centered 2x mpv zoom must select the central half of source pixels"
)

let pannedZoomCrop = try VisibleVideoRegionMapper.sourceCrop(
    sourceWidth: 1920,
    sourceHeight: 1080,
    geometry: MPVRenderedVideoGeometry(
        viewportWidth: 1000,
        viewportHeight: 500,
        marginLeft: -750,
        marginRight: -250,
        marginTop: -100,
        marginBottom: -400
    )
)
check(
    pannedZoomCrop == SourcePixelCrop(x: 720, y: 108, width: 960, height: 540),
    "asymmetric mpv pan must move the source crop without changing its visible size"
)

let outwardRoundedCrop = try VisibleVideoRegionMapper.sourceCrop(
    sourceWidth: 100,
    sourceHeight: 100,
    geometry: MPVRenderedVideoGeometry(
        viewportWidth: 10,
        viewportHeight: 10,
        marginLeft: -1,
        marginRight: -2,
        marginTop: -2,
        marginBottom: -1
    )
)
check(
    outwardRoundedCrop == SourcePixelCrop(x: 7, y: 15, width: 78, height: 78),
    "subpixel viewport boundaries must round outward so no visible source pixel is lost"
)

let rotatedZoomCrop = try VisibleVideoRegionMapper.sourceCrop(
    sourceWidth: 1080,
    sourceHeight: 1920,
    geometry: MPVRenderedVideoGeometry(
        viewportWidth: 1000,
        viewportHeight: 500,
        marginLeft: -500,
        marginRight: -500,
        marginTop: -250,
        marginBottom: -250
    )
)
check(
    rotatedZoomCrop == SourcePixelCrop(x: 270, y: 480, width: 540, height: 960),
    "90-degree display rotation must map against the rotated source dimensions"
)

do {
    _ = try VisibleVideoRegionMapper.sourceCrop(
        sourceWidth: 1920,
        sourceHeight: 1080,
        geometry: MPVRenderedVideoGeometry(
            viewportWidth: 10,
            viewportHeight: 10,
            marginLeft: 20,
            marginRight: -20,
            marginTop: 0,
            marginBottom: 0
        )
    )
    check(false, "a video fully outside the viewport must fail closed")
} catch VisibleVideoRegionError.videoOutsideViewport {
    // Expected.
}

let packageSource = sourceText("Package.swift")
let playerWindowSource = sourceText("Sources/WebMPlayer/PlayerWindowController.swift")
let playbackEngineSource = sourceText("Sources/WebMPlayer/MpvPlaybackEngine.swift")
let visibleVideoRegionSource = sourceText("Sources/WebMPlayerCore/VisibleVideoRegion.swift")
let mpvShimSource = sourceText("Sources/WebMPlayerMpvShim/MpvShim.c")
let processResourceLimitsSource = sourceText("Sources/WebMPlayer/ProcessResourceLimits.swift")
let buildScriptSource = sourceText("script/build_and_run.sh")
let appSource = sourceText("Sources/WebMPlayer/WebMPlayerApp.swift")
let mainSource = sourceText("Sources/WebMPlayer/main.swift")
let infoPlistSource = sourceText("Resources/Info.plist")
let temporalFrameRestorerSource = sourceText("Sources/WebMPlayer/TemporalFrameRestorer.swift")
let frameRestorationRunnerSource = sourceText("Sources/WebMPlayer/FrameRestorationProcessRunner.swift")
let enhancementCancellationSource = sourceText("Sources/WebMPlayer/EnhancementCancellation.swift")
let processLogHandleSource = sourceText("Sources/WebMPlayer/ProcessLogHandle.swift")
let sourceLockedRunnerSource = sourceText("script/source_locked_frame_runner.py")
let adaptiveMultiFrameSource = sourceText("script/adaptive_multi_frame_fusion.py")
let sourceLockedWrapperSource = sourceText("script/webmplayer-source-locked-restorer")
check(
    appSource.contains("ProcessResourceLimits.raiseOpenFileLimit()") &&
    processResourceLimitsSource.contains("RLIMIT_NOFILE") &&
    processResourceLimitsSource.contains("targetOpenFileLimit: rlim_t = 8_192"),
    "app launch must raise the open-file limit"
)
check(
    appSource.contains("final class WebMPlayerAppDelegate") &&
    !appSource.contains("PictureAppDelegate") &&
    !appSource.contains("pictureController"),
    "the app has one delegate: WebM Player; Picture is removed"
)
check(
    mainSource.contains("let delegate = WebMPlayerAppDelegate()") &&
    mainSource.contains("PlayerWindowController().uiSmokeTestPayload()") &&
    !mainSource.contains("PictureAppDelegate") &&
    !mainSource.contains("--cli"),
    "launch must start only WebM Player without legacy alternate entry points"
)
check(
    !appSource.contains("scheduleDefaultImageWindow") &&
    !appSource.contains("defaultImageWindowWorkItem") &&
    !appSource.contains("imageWindowController"),
    "WebM Player launch must not schedule or own the old conversion window"
)
check(
    appSource.contains("func application(_ sender: NSApplication, openFile filename: String) -> Bool"),
    "document-open launch must support Finder openFile callbacks"
)
check(
    appSource.contains("func application(_ sender: NSApplication, openFiles filenames: [String])"),
    "document-open launch must support multi-file LaunchServices callbacks"
)
check(
    appSource.contains("private func handleOpenURLs(_ urls: [URL])"),
    "document-open callbacks must use one shared route"
)
check(
    appSource.contains("urls.first(where: { SupportedVideoFile.canOpen($0) })"),
    "LaunchServices callbacks must route only registered video paths"
)
check(
    appSource.contains("Open Video...") &&
    playerWindowSource.contains("panel.allowedContentTypes = Self.supportedVideoTypes") &&
    playerWindowSource.contains("SupportedVideoFile.sortedSupportedExtensions"),
    "menus and OpenPanel must use the shared popular-video registry instead of a WebM-only filter"
)
check(
    infoPlistSource.contains("<string>mkv</string>") &&
    infoPlistSource.contains("<string>mp4</string>") &&
    infoPlistSource.contains("<string>mov</string>") &&
    infoPlistSource.contains("<string>avi</string>") &&
    infoPlistSource.contains("<string>webm</string>") &&
    infoPlistSource.contains("<string>video/x-matroska</string>"),
    "the installed bundle must advertise common containers to Finder and LaunchServices"
)
check(
    appSource.contains("private func openVideo(_ url: URL)"),
    "video-file launch must use the dedicated video route"
)
check(
    appSource.contains("playerController().chooseFile()"),
    "Open video menu must route only through the player controller"
)
check(
    !playerWindowSource.contains("EnhancementWindowController") &&
    !playerWindowSource.contains("enhanceButton") &&
    !playerWindowSource.contains("prepareCurrentFrameForEnhancement"),
    "WebM Player must not retain controls or code paths that open Picture"
)
check(
    playerWindowSource.contains("captureCurrentFramePressed") &&
    playerWindowSource.contains("camera.fill") &&
    playerWindowSource.contains(".desktopDirectory") &&
    playerWindowSource.contains("appendingPathComponent(\"\\(baseName).png\"") &&
    playerWindowSource.contains("waitForCompletedPNG"),
    "WebM Player must expose one-button native PNG capture to Desktop and verify that writing completed"
)
check(
    playerWindowSource.contains("temporalRestoreButton") &&
    playerWindowSource.contains("sparkles.rectangle.stack.fill") &&
    playerWindowSource.contains("title: \"Exact Frame 4x\"") &&
    playerWindowSource.contains("views: [muteButton, volumeSlider, backward, playPauseButton, forward, captureFrameButton, temporalRestoreButton, stop, speedPopup]") &&
    playerWindowSource.contains("restoreCurrentFrameTemporallyPressed") &&
    playerWindowSource.contains("action: #selector(restoreCurrentFrameTemporallyPressed)") &&
    playerWindowSource.contains("TemporalFrameRestorer.default") &&
    playerWindowSource.contains("let captureTime = engine.displayTime() ?? engine.currentTime() ?? 0") &&
    playerWindowSource.contains("let visibleSnapshot = try engine.visibleVideoSnapshot()") &&
    playerWindowSource.contains("try engine.displayScreenshot(to: sourceURL, turned: false)") &&
    playerWindowSource.contains("VisibleVideoRegionMapper.sourceCrop") &&
    playerWindowSource.contains("frame: sourceURL") &&
    playerWindowSource.contains("neighborVideo: currentURL") &&
    playerWindowSource.contains("neighborTime: captureTime") &&
    playerWindowSource.contains("crop: crop") &&
    playerWindowSource.contains("label: \"Exact Frame 4x — visible region\"") &&
    playerWindowSource.contains("adaptive neighboring frames, central fallback") &&
    !playerWindowSource.contains("RealBasicVSR") &&
    playerWindowSource.contains("Visible region saved to Desktop"),
    "Exact Frame 4x must map the visible mpv viewport to a source-locked native crop before 4x processing"
)
check(
    temporalFrameRestorerSource.contains("Adaptive Multi-Frame Source-Locked 4x") &&
    temporalFrameRestorerSource.contains("webmplayer-source-locked-restorer") &&
    temporalFrameRestorerSource.contains("https://docs.opencv.org/4.x/d4/dee/tutorial_optical_flow.html") &&
    temporalFrameRestorerSource.contains("--input-frame") &&
    temporalFrameRestorerSource.contains("--input-video") &&
    temporalFrameRestorerSource.contains("--rotation\", String(normalizedRotation)") &&
    temporalFrameRestorerSource.contains("--crop-x") &&
    temporalFrameRestorerSource.contains("--crop-height") &&
    temporalFrameRestorerSource.contains("SelectedRegionBase.size(for: crop)") &&
    temporalFrameRestorerSource.contains("--stored-frame") &&
    temporalFrameRestorerSource.contains("--neighbour-color-matrix") &&
    temporalFrameRestorerSource.contains("--neighbour-color-range") &&
    temporalFrameRestorerSource.contains("--target-base-width") &&
    temporalFrameRestorerSource.contains("--candidate-pool") &&
    temporalFrameRestorerSource.contains("acceptedCandidateCount") &&
    temporalFrameRestorerSource.contains("METRICS: ") &&
    temporalFrameRestorerSource.contains("selectedRegionOutputSize") &&
    temporalFrameRestorerSource.contains("restored.pixelFormat == \"rgb48be\"") &&
    temporalFrameRestorerSource.contains("FrameRestorationProcessRunner.default.runTemporalRestorationProcess") &&
    temporalFrameRestorerSource.contains("webmplayer-temporal-cache-") &&
    temporalFrameRestorerSource.contains("environment[\"TMPDIR\"] = temporaryParent.path") &&
    temporalFrameRestorerSource.contains("environment[\"PYTHONDONTWRITEBYTECODE\"] = \"1\"") &&
    temporalFrameRestorerSource.contains("removeItem(at: temporaryParent)") &&
    temporalFrameRestorerSource.contains("bundledRunnerFolder = \"FrameRestoration\"") &&
    !temporalFrameRestorerSource.contains("AI-Models") &&
    !temporalFrameRestorerSource.contains("FrameEnhancer"),
    "the Swift bridge must run the formulas shipped inside the app, preserve rotation/crop, validate 4x RGB48 output, keep Python from writing into the signed bundle, and remove its neighbour cache"
)
check(
    sourceLockedRunnerSource.contains("LUMA_SHARPEN_AMOUNT = 0.15") &&
    sourceLockedRunnerSource.contains("MINIMUM_LARGE_FRAME_SSIM = 0.985") &&
    sourceLockedRunnerSource.contains("DEFAULT_CANDIDATE_POOL = 121") &&
    sourceLockedRunnerSource.contains("adaptive_temporal_restore") &&
    sourceLockedRunnerSource.contains("emit_metrics") &&
    sourceLockedRunnerSource.contains("flags=lanczos+accurate_rnd+full_chroma_int") &&
    sourceLockedRunnerSource.contains("unsharp=5:5:") &&
    sourceLockedRunnerSource.contains("roundtrip_ssim") &&
    sourceLockedRunnerSource.contains("Fidelity gate rejected frame") &&
    sourceLockedRunnerSource.contains("crop=w={crop.width}:h={crop.height}:x={crop.x}:y={crop.y}:exact=1") &&
    sourceLockedRunnerSource.contains("--crop-width") &&
    sourceLockedRunnerSource.contains("--target-base-width") &&
    sourceLockedRunnerSource.contains("base_height = max(") &&
    sourceLockedRunnerSource.contains("output_width = base_width * SCALE") &&
    sourceLockedRunnerSource.contains("-pix_fmt\", \"rgb48be") &&
    sourceLockedRunnerSource.contains("TemporaryDirectory(prefix=\"webmplayer-source-locked-\"") &&
    sourceLockedRunnerSource.contains("\"-fps_mode\",\n        \"passthrough\"") &&
    !sourceLockedRunnerSource.contains("\"-vsync\"") &&
    !sourceLockedRunnerSource.contains("torch") &&
    !sourceLockedRunnerSource.contains("RealBasicVSR") &&
    adaptiveMultiFrameSource.contains("calcOpticalFlowFarneback") &&
    adaptiveMultiFrameSource.contains("forward_backward") &&
    adaptiveMultiFrameSource.contains("MIN_PIXEL_NEIGHBOURS = 2") &&
    adaptiveMultiFrameSource.contains("self.central_uint16.copy()") &&
    !adaptiveMultiFrameSource.contains("torch") &&
    !adaptiveMultiFrameSource.contains("RealBasicVSR") &&
    sourceLockedWrapperSource.contains("RUNNER=\"$SCRIPT_DIR/source_locked_frame_runner.py\"") &&
    sourceLockedWrapperSource.contains("/opt/homebrew/bin/python3") &&
    sourceLockedWrapperSource.contains("import cv2, numpy"),
    "the 4x runner must use adaptive confidence-masked neighbours, an exact central fallback, Lanczos 4x with RGB48/fidelity output, and no neural models"
)
check(
    frameRestorationRunnerSource.contains("maximumRuntime: 18 * 60 * 60") &&
    frameRestorationRunnerSource.contains("stallTimeout: 30 * 60") &&
    frameRestorationRunnerSource.contains("cancellation?.register(process)") &&
    frameRestorationRunnerSource.contains("cancellation?.unregister(process)") &&
    frameRestorationRunnerSource.contains("kill(process.processIdentifier, SIGKILL)") &&
    frameRestorationRunnerSource.contains("ProcessLogHandle.open(") &&
    frameRestorationRunnerSource.contains("\"LocalBackendLogs\"") &&
    frameRestorationRunnerSource.contains("maximumResidentMemoryMB") &&
    !frameRestorationRunnerSource.contains("ESRGAN") &&
    !frameRestorationRunnerSource.contains("Image2") &&
    !frameRestorationRunnerSource.contains("Picture"),
    "the 4x process runner must stop the runner on cancel, time, stall or memory limits and keep only the formula runner"
)
check(
    processLogHandleSource.contains("enum ProcessLogHandle") &&
    processLogHandleSource.contains("O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC") &&
    processLogHandleSource.contains("FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)"),
    "process log files must be opened with POSIX O_CLOEXEC handles instead of leaking inherited descriptors"
)
check(
    enhancementCancellationSource.contains("final class EnhancementCancellation") &&
    enhancementCancellationSource.contains("process.terminate()") &&
    enhancementCancellationSource.contains("kill(process.processIdentifier, SIGKILL)"),
    "the 4x stop button must terminate the runner and kill it if it does not exit"
)
check(
    buildScriptSource.contains("PLAYER_FRAME_RESTORATION=\"$PLAYER_RESOURCES/FrameRestoration\"") &&
    buildScriptSource.contains("webmplayer-source-locked-restorer source_locked_frame_runner.py adaptive_multi_frame_fusion.py") &&
    buildScriptSource.contains("chmod +x \"$PLAYER_FRAME_RESTORATION/webmplayer-source-locked-restorer\"") &&
    !buildScriptSource.contains("AI-Models"),
    "build must ship the 4x formulas inside the app, before signing"
)
check(
    playbackEngineSource.contains("wmpv_screenshot_to_file") &&
    playbackEngineSource.contains("video-params/w") &&
    playbackEngineSource.contains("video-params/h") &&
    playbackEngineSource.contains("osd-dimensions/ml") &&
    playbackEngineSource.contains("osd-dimensions/mb") &&
    playbackEngineSource.contains("video-params/rotate") &&
    playbackEngineSource.contains("video-rotate") &&
    visibleVideoRegionSource.contains("let visibleLeft = max(0, renderedLeft)") &&
    visibleVideoRegionSource.contains("Int(floor(sourceLeft))") &&
    visibleVideoRegionSource.contains("Int(ceil(sourceRight))"),
    "frame capture must use the current libmpv frame and map its exact rendered viewport to outward-rounded source pixels"
)
check(
    mpvShimSource.contains("{ \"screenshot-to-file\", path, \"video\", NULL }") &&
    mpvShimSource.contains("\"screenshot-format\", \"png\"") &&
    mpvShimSource.contains("\"screenshot-high-bit-depth\", \"yes\"") &&
    mpvShimSource.contains("\"screenshot-tag-colorspace\", \"yes\"") &&
    mpvShimSource.contains("\"screenshot-png-compression\", \"0\"") &&
    mpvShimSource.contains("\"screenshot-png-filter\", \"0\"") &&
    mpvShimSource.contains("\"screenshot-sw\", \"yes\""),
    "libmpv capture must be native-resolution, color-tagged, high-bit-depth lossless PNG independent of window scaling"
)
check(
    mainSource.contains("--ui-smoke-test") &&
    playerWindowSource.contains("func uiSmokeTestPayload() -> [String: String]") &&
    playerWindowSource.contains("playPauseButton.action == #selector(togglePlayPausePressed)") &&
    playerWindowSource.contains("captureFrameButton.action == #selector(captureCurrentFramePressed)") &&
    playerWindowSource.contains("let buttonIsAttached = temporalRestoreButton.superview != nil") &&
    playerWindowSource.contains("let buttonIsWired = temporalRestoreButton.action == #selector(restoreCurrentFrameTemporallyPressed)") &&
    playerWindowSource.contains("let progressIsAttached = temporalProgressIndicator.superview != nil") &&
    playerWindowSource.contains("let progressIsDeterminate = !temporalProgressIndicator.isIndeterminate") &&
    playerWindowSource.contains("let progressUpdates = !temporalProgressIndicator.isHidden") &&
    playerWindowSource.contains("abs(temporalProgressIndicator.doubleValue - 42) < 0.001") &&
    playerWindowSource.contains("let runtimeIsInstalled = TemporalFrameRestorer.default.isInstalled") &&
    playerWindowSource.contains("showTemporalRestorationProgress") &&
    playerWindowSource.contains("onProgress: { workerProgress in"),
    "the installed player must expose a UI-construction smoke test for playback, capture, the 4x action, its determinate progress and its bundled formulas"
)
check(
    packageSource.contains("\"-lmpv\"") &&
    packageSource.contains(".linkedFramework(\"OpenGL\")") &&
    !packageSource.contains(".linkedFramework(\"CoreML\")") &&
    !packageSource.contains(".linkedFramework(\"Vision\")") &&
    !packageSource.contains(".linkedFramework(\"NaturalLanguage\")") &&
    !packageSource.contains(".linkedFramework(\"PDFKit\")"),
    "the player links libmpv and OpenGL and no longer links the frameworks of the removed Picture app"
)
check(
    buildScriptSource.contains("PLAYER_APP_BUNDLE") &&
    buildScriptSource.contains("Resources/Info.plist") &&
    !buildScriptSource.contains("PICTURE_") &&
    !buildScriptSource.contains("Picture"),
    "build must package only WebM Player; Picture is removed"
)
check(
    !enhancementCancellationSource.contains("Thread.sleep") &&
    enhancementCancellationSource.contains("asyncAfter"),
    "cancelling the 4x action never sleeps on the window thread (report item 33)"
)
check(
    !temporalFrameRestorerSource.contains("Output PNG created, but failed to delete"),
    "a leftover temp folder after a ready PNG is not a failure that deletes the PNG (report item 34)"
)
check(
    appSource.contains("func menuNeedsUpdate(_ menu: NSMenu)") &&
    appSource.contains("fillRecentMenu(menu)") &&
    appSource.contains("NSWindow.performMiniaturize(_:)") &&
    appSource.contains("NSApplication.hide(_:)") &&
    playerWindowSource.contains("addLocalMonitorForEvents(matching: .keyDown)"),
    "the menu shows recent files, ⌘H and ⌘M, and the window answers space and arrows (report items 19, 21)"
)
let bundledToolsSource = sourceText("Sources/WebMPlayer/BundledTools.swift")
let scrubFrameCacheSource = sourceText("Sources/WebMPlayer/ScrubFrameCache.swift")
check(
    bundledToolsSource.contains("Bundle.main.url(forAuxiliaryExecutable: name)") &&
    temporalFrameRestorerSource.contains("BundledTools.preferredURL(for: \"ffmpeg\")") &&
    temporalFrameRestorerSource.contains("BundledTools.preferredURL(for: \"ffprobe\")") &&
    scrubFrameCacheSource.contains("BundledTools.url(for: \"ffmpeg\")") &&
    !scrubFrameCacheSource.contains("/opt/homebrew/bin/ffmpeg"),
    "ffmpeg and ffprobe come from the app first and from Homebrew only outside the app (report item 40)"
)
let bundleScriptSource = sourceText("script/bundle_mpv_ffmpeg.sh")
let bundlesBeforeSigning: Bool = {
    guard let bundling = buildScriptSource.range(of: "script/bundle_mpv_ffmpeg.sh\" \"$PLAYER_BINARY\" \"$PLAYER_FRAMEWORKS\""),
          let signing = buildScriptSource.range(of: "codesign --force --deep --sign -") else {
        return false
    }
    return bundling.lowerBound < signing.lowerBound
}()
check(
    bundlesBeforeSigning &&
    buildScriptSource.contains("PLAYER_FRAMEWORKS=\"$PLAYER_CONTENTS/Frameworks\"") &&
    bundleScriptSource.contains("for tool in ffmpeg ffprobe; do") &&
    bundleScriptSource.contains("install_name_tool -id \"@rpath/$(basename \"$library\")\"") &&
    bundleScriptSource.contains("install_name_tool -change \"$dep\" \"@rpath/$(basename \"$dep\")\"") &&
    bundleScriptSource.contains("-add_rpath \"@executable_path/../Frameworks\"") &&
    bundleScriptSource.contains("still link to $HOMEBREW_PREFIX") &&
    packageSource.contains("\"-Xlinker\", \"-rpath\", \"-Xlinker\", \"@executable_path/../Frameworks\""),
    "packaging copies mpv, ffmpeg and their Homebrew libraries into the app before signing and points every link at them (report item 40)"
)

let landscapeBase = SelectedRegionBase.size(for: SourcePixelCrop(x: 0, y: 0, width: 1920, height: 1080))
let portraitBase = SelectedRegionBase.size(for: SourcePixelCrop(x: 0, y: 0, width: 1080, height: 1920))
let squareBase = SelectedRegionBase.size(for: SourcePixelCrop(x: 0, y: 0, width: 1080, height: 1080))
check(
    landscapeBase == (3840, 2160) &&
    portraitBase == (2160, 3840) &&
    squareBase == (3840, 3840),
    "SelectedRegionBase must cap the longer side at 3840 for landscape, upright and square crops (report 15.12, item 1)"
)
check(
    sourceLockedRunnerSource.contains("-noautorotate") &&
    sourceLockedRunnerSource.contains("summarize_tool_error") &&
    sourceLockedRunnerSource.contains("--stored-frame") &&
    sourceLockedRunnerSource.contains("--neighbour-color-matrix") &&
    playerWindowSource.contains("whenShownFrameIsReady") &&
    playerWindowSource.contains("missingPictureReason") &&
    playerWindowSource.contains("pruneMissingRecents") &&
    playerWindowSource.contains("isOnUnmountedVolume") &&
    scrubFrameCacheSource.contains("purgeBeforeQuit") &&
    scrubFrameCacheSource.contains("struct HDRMapping") &&
    appSource.contains("Quit WebM Player") &&
    appSource.contains("NSMenu(title: \"File\")"),
    "15.12 fixes: upright 4x, rotation/SAR/color, ready frame wait, audio-only message, cache cleanup/budget/HDR, recents pruning and Russian menu"
)

print("WebMPlayerCoreChecks passed")
