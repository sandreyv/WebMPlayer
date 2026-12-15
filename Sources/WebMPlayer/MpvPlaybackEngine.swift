import AppKit
import ImageIO
import WebMPlayerCore
import WebMPlayerMpvShim

struct VisibleVideoSnapshot: Sendable {
    let geometry: MPVRenderedVideoGeometry
    let displayRotationDegrees: Int
}

@MainActor
final class MpvPlaybackEngine {
    private var player: OpaquePointer?
    weak var renderView: MpvRenderView?
    private var hasRenderContext = false

    private(set) var isRunning = false
    /// Pause state the engine last set. `isPaused` asks mpv first: mpv pauses by itself on the
    /// last frame (keep-open), and the remembered flag kept saying "playing" there.
    private var pausedFallback = false
    var isPaused: Bool {
        guard let player else { return pausedFallback }
        var paused: Int32 = 0
        guard wmpv_get_pause(player, &paused) >= 0 else { return pausedFallback }
        return paused != 0
    }
    private(set) var speed: Double = 1
    /// The speed picked in the window's list. A new file used to start at 1 while the list still
    /// showed 2x (report item 8); now the next file starts at the picked speed.
    private var chosenSpeed: Double = 1
    private(set) var volume: Double = 0
    private(set) var isMuted = true
    /// Volume the speaker button brings back when the video plays at volume 0 (every file opens
    /// silent): unmuting alone left the volume at 0, and nothing was heard.
    private var lastAudibleVolume: Double = 100
    /// mpv `target-prim` set for the current screen.
    /// mpv `target-prim` set for the screen: `display-p3` on a P3 screen.
    private(set) var targetPrimaries: String?
    /// Keeps the screen on while a video plays.
    private var displaySleepActivity: NSObjectProtocol?
    private var playbackStateTimer: Timer?
    private var pendingLanding: PendingLanding?
    private var landingTimer: Timer?
    private var landingGeneration: UInt64 = 0
    private var zoomSettleTimer: Timer?
    /// Waiting for the frame of the shown position (`whenShownFrameIsReady`).
    private var frameWaitTimer: Timer?
    private var frameWaitBodies: [() -> Void] = []
    private var frameWaitStartedAt: TimeInterval = 0
    private(set) var videoZoom: Double = 0
    private(set) var videoPanX: Double = 0
    private(set) var videoPanY: Double = 0
    private(set) var rotationDegrees = 0
    private var scrubTargetTime: Double?
    private var scrubTargetInitialActualTime: Double?
    private var scrubTargetStartedAt: TimeInterval?
    private var scrubTargetCanExpire = true
    private var hasPendingLiveSeek = false
    private var jogScrubRestoreState: JogScrubRestoreState?
    private var jogScrubDirectionBackward: Bool?
    private var jogScrubLastSpeed: Double?
    private var jogScrubIsPlaying = false
    private var positionScrubRestore: PositionScrubRestoreState?
    private var positionScrubPumpTimer: Timer?
    private var positionScrubLastTarget: Double?
    private var positionScrubPendingTarget: Double?
    private var positionScrubIsBusy = false
    private var positionScrubLogURL: URL = {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("webmplayer-scrub.log")
    }()
    private let projectedTimeTolerance = 0.08
    private let projectedTimeMaxAge: TimeInterval = 1.25
    private static let defaultStartupVolume: Double = 0
    private static let defaultStartupMuted = true

    private struct JogScrubRestoreState {
        let speed: Double
        let isMuted: Bool
    }

    private struct PositionScrubRestoreState {
        let speed: Double
        let isMuted: Bool
        let wasPlaying: Bool
    }

    /// Where an exact landing after a scrub ended up.
    struct ScrubLanding {
        let target: Double
        /// mpv time once the frame was there; nil when another action finished the landing first.
        let actual: Double?
        /// mpv stopped well before the target: the file ends earlier than its header says
        /// (for example, it is only partly downloaded).
        var stoppedShort: Bool {
            guard let actual else { return false }
            return target - actual > 1.0
        }
    }

    private struct PendingLanding {
        let generation: UInt64
        let target: Double
        let restore: PositionScrubRestoreState?
        let resumeIfNeeded: Bool
        let startedAt: TimeInterval
        var sawSeekStart: Int32 = 0
        let completion: (ScrubLanding) -> Void
    }

    /// Why the file did not open, in words for the window.
    enum LoadState {
        case loading
        case loaded
        case failed(String)
    }

    /// An exact landing waits at most this long for its frame (AV1 4K can take seconds).
    private static let landingTimeout: TimeInterval = 12

    /// Picture and sound further apart than this (mpv `avsync`, seconds) count as out of sync when
    /// the speed goes down; mpv itself warns about a desync from 0.5 s.
    private static let speedResyncLag = 0.5

    /// Slowing down from this speed or faster always goes on from the frame on screen. Measured on
    /// 03.12 with a light 720p VP9 file, where picture and sound stay together: one second after
    /// 16x → 1x the picture moved 7.2 s, after 8x → 1x 3.8 s, after 2x → 1x 1.4 s (report item 27).
    private static let speedResyncFrom = 4.0

    /// mpv `video-zoom` is log2 of the scale: 0.14 is about +10 %. Below that the picture counts as
    /// fitted, and a two-finger swipe scrubs. At 0.02 (+1.4 %) a barely noticed pinch turned every
    /// swipe into panning (report item 9).
    static let zoomedThreshold = 0.14

    var isVideoZoomed: Bool {
        videoZoom > Self.zoomedThreshold
    }

    func play(_ url: URL, in view: MpvRenderView) throws {
        destroy()

        guard let player = wmpv_create() else {
            throw PlayerError("mpv failed to create the playback engine.")
        }

        self.player = player
        renderView = view
        view.engine = self

        try check(wmpv_initialize(player), context: "mpv failed to initialize")
        applyStartupAudioDefaults()
        matchColors(to: view.window?.screen)
        try view.prepareForPlayback()
        try check(wmpv_load_file(player, url.path), context: "mpv failed to open video")
        applyStartupAudioDefaults()

        isRunning = true
        pausedFallback = false
        startPlaybackStateTimer()
        speed = 1
        if chosenSpeed != 1, wmpv_set_speed(player, chosenSpeed) >= 0 {
            speed = chosenSpeed
        }
        videoZoom = 0
        videoPanX = 0
        videoPanY = 0
        rotationDegrees = 0
        clearProjectedDisplayTime()
        hasPendingLiveSeek = false
        jogScrubRestoreState = nil
        jogScrubDirectionBackward = nil
        jogScrubLastSpeed = nil
        jogScrubIsPlaying = false
        stopPositionScrubPump()
        positionScrubRestore = nil
    }

    func createRenderContextIfNeeded(for view: MpvRenderView) throws {
        guard !hasRenderContext, let player else { return }

        view.openGLContext?.makeCurrentContext()
        let context = Unmanaged.passUnretained(view).toOpaque()
        try check(wmpv_create_render_context(player, mpvRenderUpdateCallback, context), context: "mpv failed to create the embedded renderer")
        hasRenderContext = true
    }

    func render(width: Int32, height: Int32) {
        guard let player else { return }
        wmpv_render(player, width, height)
    }

    func syncPresentation(from other: MpvPlaybackEngine) {
        guard player != nil else { return }

        _ = setVideoZoom(other.videoZoom)
        _ = setVideoPan(x: other.videoPanX, y: other.videoPanY)
        _ = setVideoRotation(other.rotationDegrees)
    }

    /// Runs `body` once the frame of the position the window shows is really there: after a
    /// landing, a live seek or an exact ±10 s seek. A screenshot taken at once got the old frame
    /// while its name already had the new time (report 15.12, item 4). The wait runs on a timer,
    /// so the window keeps drawing; after `landingTimeout` `body` runs anyway.
    func whenShownFrameIsReady(_ body: @escaping () -> Void) {
        settleLiveSeeksIfNeeded()
        if frameWaitBodies.isEmpty, isShownFrameReady {
            body()
            return
        }
        frameWaitBodies.append(body)
        guard frameWaitTimer == nil else { return }
        frameWaitStartedAt = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollShownFrame()
            }
        }
        frameWaitTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func pollShownFrame() {
        let elapsed = ProcessInfo.processInfo.systemUptime - frameWaitStartedAt
        guard isShownFrameReady || elapsed > Self.landingTimeout else { return }
        frameWaitTimer?.invalidate()
        frameWaitTimer = nil
        let bodies = frameWaitBodies
        frameWaitBodies = []
        bodies.forEach { $0() }
    }

    /// No landing or scrub in progress, mpv is not seeking, and mpv's own time has caught up with
    /// the time the window shows.
    private var isShownFrameReady: Bool {
        guard let player else { return true }
        guard pendingLanding == nil, !hasPendingLiveSeek, positionScrubRestore == nil,
              wmpv_is_seeking(player) == 0 else {
            return false
        }
        // displayTime() lets go of the shown target once mpv has reached it.
        _ = displayTime()
        return scrubTargetTime == nil
    }

    /// `turned: false` leaves the stored frame as mpv writes it. Exact Frame 4x requests this because it
    /// turns and crops the frame itself, and a frame that came already turned was turned twice
    /// (report 15.12, item 2: an error at 90°, an unturned picture at 180°).
    func displayScreenshot(to url: URL, turned: Bool = true) throws {
        guard let player else {
            throw PlayerError("No active video to capture a frame from.")
        }
        settleLiveSeeksIfNeeded()
        try check(wmpv_screenshot_to_file(player, url.path), context: "mpv failed to save the current frame")
        guard turned else { return }
        // A "video" screenshot is the stored frame: without the file's rotation (a phone video shot
        // upright) and without the user's rotation. Turn it the way the screen shows it (item 25).
        let fileRotation = integerProperty("video-dec-params/rotate") ?? 0
        let turn = ((fileRotation + rotationDegrees) % 360 + 360) % 360
        if turn == 90 || turn == 180 || turn == 270 {
            try Self.rotateImageFile(at: url, clockwiseDegrees: turn)
        }
    }

    /// Rewrites the PNG at `url` turned clockwise (mpv turns clockwise, CoreGraphics counter-clockwise).
    /// Keeps 16-bit depth and the colour space tag of mpv's screenshot.
    nonisolated static func rotateImageFile(at url: URL, clockwiseDegrees: Int) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw PlayerError("Failed to read captured frame for rotation.")
        }
        let swapsSides = clockwiseDegrees == 90 || clockwiseDegrees == 270
        let width = swapsSides ? image.height : image.width
        let height = swapsSides ? image.width : image.height
        let bits = image.bitsPerComponent > 8 ? 16 : 8
        let space: CGColorSpace
        if let own = image.colorSpace, own.model == .rgb, own.supportsOutput {
            space = own
        } else {
            space = CGColorSpace(name: CGColorSpace.sRGB)!
        }
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw PlayerError("Failed to rotate captured frame.")
        }
        context.interpolationQuality = .none
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: -CGFloat(clockwiseDegrees) * .pi / 180)
        context.draw(image, in: CGRect(
            x: -CGFloat(image.width) / 2, y: -CGFloat(image.height) / 2,
            width: CGFloat(image.width), height: CGFloat(image.height)))
        guard let turned = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw PlayerError("Failed to write rotated frame PNG.")
        }
        CGImageDestinationAddImage(destination, turned, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw PlayerError("Failed to write rotated frame PNG.")
        }
    }

    func nativeVideoSize() -> (width: Int, height: Int)? {
        guard let width = integerProperty("video-params/w"),
              let height = integerProperty("video-params/h"),
              width > 0,
              height > 0 else {
            return nil
        }
        return (width, height)
    }

    func visibleVideoSnapshot() throws -> VisibleVideoSnapshot {
        guard let geometry = currentOSDGeometry() else {
            throw PlayerError("mpv has not determined the visible video region yet")
        }

        // With an active render context mpv folds stream metadata and the
        // video-rotate option into video-params/rotate. Adding video-rotate a
        // second time would rotate the source crop twice.
        let mpvDisplayRotation = integerProperty("video-params/rotate") ??
            integerProperty("video-rotate") ?? rotationDegrees
        let displayRotation = ((mpvDisplayRotation % 360) + 360) % 360
        guard displayRotation.isMultiple(of: 90) else {
            throw PlayerError("Visible region rotation must be a multiple of 90°")
        }

        return VisibleVideoSnapshot(
            geometry: geometry,
            displayRotationDegrees: displayRotation
        )
    }

    /// Live mpv `osd-dimensions` (includes video-zoom / video-pan as margins).
    /// Margins may be negative when zoomed past the viewport.
    func currentOSDGeometry() -> MPVRenderedVideoGeometry? {
        guard let viewportWidth = doubleProperty("osd-dimensions/w"),
              let viewportHeight = doubleProperty("osd-dimensions/h"),
              let marginLeft = doubleProperty("osd-dimensions/ml"),
              let marginRight = doubleProperty("osd-dimensions/mr"),
              let marginTop = doubleProperty("osd-dimensions/mt"),
              let marginBottom = doubleProperty("osd-dimensions/mb"),
              viewportWidth > 1,
              viewportHeight > 1 else {
            return nil
        }
        return MPVRenderedVideoGeometry(
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            marginLeft: marginLeft,
            marginRight: marginRight,
            marginTop: marginTop,
            marginBottom: marginBottom
        )
    }

    /// Where the full video frame sits inside `viewBounds` (AppKit bottom-left).
    /// Prefer this for scrub-preview drawing so zoom/pan match OpenGL exactly.
    func renderedVideoFrameRect(in viewBounds: NSRect) -> NSRect? {
        guard let g = currentOSDGeometry(), g.viewportWidth > 0, g.viewportHeight > 0 else {
            return nil
        }
        let sx = viewBounds.width / g.viewportWidth
        let sy = viewBounds.height / g.viewportHeight
        // mpv: ml/mr/mt/mb are margins; mb is from the bottom of the window.
        // When zoomed, ml/mt/… can be negative (frame extends outside the viewport).
        let x = viewBounds.minX + g.marginLeft * sx
        let y = viewBounds.minY + g.marginBottom * sy
        let w = (g.viewportWidth - g.marginLeft - g.marginRight) * sx
        let h = (g.viewportHeight - g.marginTop - g.marginBottom) * sy
        guard w.isFinite, h.isFinite, w > 0.5, h > 0.5 else { return nil }
        return NSRect(x: x, y: y, width: w, height: h)
    }

    func currentTime() -> Double? {
        guard let player else { return nil }

        var current = 0.0
        guard wmpv_get_time(player, &current) >= 0 else {
            return nil
        }

        return current
    }

    private func propertyText(_ name: String) -> String? {
        guard let player else { return nil }

        var buffer = [CChar](repeating: 0, count: 64)
        let status = name.withCString { propertyName in
            buffer.withUnsafeMutableBufferPointer { pointer in
                wmpv_get_property_text(
                    player,
                    propertyName,
                    pointer.baseAddress,
                    Int32(pointer.count)
                )
            }
        }
        guard status >= 0 else { return nil }

        let end = buffer.firstIndex(of: 0) ?? buffer.count
        let bytes = buffer[..<end].map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func integerProperty(_ name: String) -> Int? {
        propertyText(name).flatMap(Int.init)
    }

    private func doubleProperty(_ name: String) -> Double? {
        propertyText(name).flatMap(Double.init)
    }

    func displayTime() -> Double? {
        guard let actualTime = currentTime() else {
            return scrubTargetTime
        }

        if let scrubTargetTime {
            let shouldRelease = ProjectedPlaybackTime.shouldRelease(
                actualTime: actualTime,
                targetTime: scrubTargetTime,
                initialActualTime: scrubTargetInitialActualTime,
                tolerance: projectedTimeTolerance
            )
            let isExpired = scrubTargetCanExpire && (scrubTargetStartedAt.map {
                ProcessInfo.processInfo.systemUptime - $0 > projectedTimeMaxAge
            } ?? false)

            if shouldRelease || isExpired {
                clearProjectedDisplayTime()
                return actualTime
            }
            return scrubTargetTime
        }

        return actualTime
    }

    private func setProjectedDisplayTime(_ target: Double, initialActualTime: Double? = nil, canExpire: Bool = true) {
        scrubTargetTime = max(target, 0)
        scrubTargetInitialActualTime = initialActualTime
        scrubTargetStartedAt = ProcessInfo.processInfo.systemUptime
        scrubTargetCanExpire = canExpire
    }

    private func clearProjectedDisplayTime() {
        scrubTargetTime = nil
        scrubTargetInitialActualTime = nil
        scrubTargetStartedAt = nil
        scrubTargetCanExpire = true
    }

    func duration() -> Double? {
        guard let player else { return nil }

        var duration = 0.0
        guard wmpv_get_duration(player, &duration) >= 0, duration > 0 else {
            return nil
        }

        return duration
    }

    func reportSwap() {
        guard let player else { return }
        wmpv_report_swap(player)
    }

    func togglePlayPause() {
        // The button decides play or pause, not the state the landing would restore.
        settlePendingLanding(resume: false)
        if isPaused, isAtEnd {
            // keep-open parks mpv on the last frame, paused: play from the start, like QuickTime.
            setPlaybackTime(0)
            _ = setPaused(false)
            return
        }
        _ = setPaused(!isPaused)
    }

    /// mpv stands on the last frame (keep-open); playing on needs a seek back first.
    var isAtEnd: Bool {
        propertyText("eof-reached") == "yes"
    }

    @discardableResult
    func setPaused(_ paused: Bool) -> Bool {
        guard let player else { return false }
        if wmpv_set_pause(player, paused ? 1 : 0) >= 0 {
            pausedFallback = paused
            updateDisplaySleepPrevention()
            return true
        }
        return false
    }

    @discardableResult
    func refreshPausedState() -> Bool {
        guard let player else { return false }
        var paused: Int32 = 0
        guard wmpv_get_pause(player, &paused) >= 0 else { return false }
        pausedFallback = paused != 0
        return true
    }

    func seek(by seconds: Double) {
        guard let player else { return }
        settlePendingLanding()
        settleLiveSeeksIfNeeded()
        let actualBeforeSeek = currentTime()
        if wmpv_seek_relative(player, seconds) >= 0 {
            if let actualBeforeSeek {
                setProjectedDisplayTime(actualBeforeSeek + seconds, initialActualTime: actualBeforeSeek)
            }
            presentCurrentFrame()
        } else {
            clearProjectedDisplayTime()
        }
    }

    func scrubLive(to target: Double) {
        guard let player else { return }

        settlePendingLanding()
        let actualBeforeSeek = currentTime()
        if wmpv_seek_absolute_live(player, max(target, 0)) >= 0 {
            hasPendingLiveSeek = true
            setProjectedDisplayTime(target, initialActualTime: actualBeforeSeek, canExpire: false)
            renderView?.needsDisplay = true
        }
    }

    func pumpLiveSeek() {
        guard hasPendingLiveSeek, let player else { return }
        if wmpv_pump_live_seek(player) >= 0 {
            renderView?.needsDisplay = true
        }
        hasPendingLiveSeek = wmpv_has_live_seek_work(player) != 0
    }

    func cancelLiveSeekPreview() {
        guard let player else { return }
        if wmpv_cancel_live_seek_nowait(player) >= 0 {
            hasPendingLiveSeek = false
        }
    }

    @discardableResult
    func scrubExact(to target: Double) -> Bool {
        guard let player else { return false }

        settlePendingLanding()
        abortLiveSeeksIfNeeded()
        let actualBeforeSeek = currentTime()
        if wmpv_seek_absolute(player, max(target, 0)) >= 0 {
            setProjectedDisplayTime(target, initialActualTime: actualBeforeSeek, canExpire: false)
            renderView?.needsDisplay = true
            return true
        }
        return false
    }

    @discardableResult
    func finishScrub(to target: Double) -> Bool {
        guard let player else { return false }

        settlePendingLanding()
        let clampedTarget = max(target, 0)
        let actualBeforeSeek = currentTime()
        if wmpv_finish_live_seek(player, clampedTarget) >= 0 {
            hasPendingLiveSeek = false
            setProjectedDisplayTime(clampedTarget, initialActualTime: actualBeforeSeek, canExpire: false)
            renderView?.needsDisplay = true
            return true
        }
        return false
    }

    var isJogScrubbing: Bool {
        jogScrubRestoreState != nil
    }

    var isPositionScrubbing: Bool {
        positionScrubRestore != nil
    }

    // MARK: - Position scrub (QuickTime-style: thumb time == displayed frame)

    /// Begin paused frame scrubbing. Slider/trackpad positions map 1:1 onto media time.
    func beginPositionScrub(wasPlaying: Bool) {
        guard let player else { return }
        // A new drag while the last one is still landing takes over: the state to restore is
        // the one from before the first drag (speed, sound, playing), not the paused landing.
        let carried = takeOverPendingLanding()
        if positionScrubRestore != nil {
            return
        }

        endJogScrub()
        abortLiveSeeksIfNeeded()
        positionScrubRestore = carried ?? PositionScrubRestoreState(
            speed: speed,
            isMuted: isMuted,
            wasPlaying: wasPlaying
        )
        _ = wmpv_begin_scrub_mode(player)
        _ = wmpv_set_play_direction(player, 0)
        if wmpv_set_speed(player, 1) >= 0 {
            speed = 1
        }
        setMuted(true)
        _ = setPaused(true)
        clearProjectedDisplayTime()
        positionScrubLastTarget = nil
        positionScrubPendingTarget = nil
        positionScrubIsBusy = false
        logScrub("begin")
        startPositionScrubPump()
    }

    /// Only update the UI clock / pause state — used when scrub preview comes from the frame cache.
    func noteScrubPreviewTime(_ target: Double, wasPlayingIfStarting: Bool? = nil) {
        if positionScrubRestore == nil {
            _ = refreshPausedState()
            let wasPlaying = wasPlayingIfStarting ?? !isPaused
            beginPositionScrub(wasPlaying: wasPlaying)
        }
        let clamped = max(target, 0)
        setProjectedDisplayTime(clamped, initialActualTime: currentTime(), canExpire: false)
        positionScrubLastTarget = clamped
        _ = setPaused(true)
    }

    /// Queue a scrub to `target`. Coalesces while a seek runs; always applies the latest thumb position.
    /// When `preferDecode` is false and a cache is driving the UI, callers should use `noteScrubPreviewTime` instead.
    func scrubToPosition(_ target: Double, precise: Bool = false) {
        guard player != nil else { return }

        if positionScrubRestore == nil {
            _ = refreshPausedState()
            beginPositionScrub(wasPlaying: !isPaused)
        }

        let clamped = max(target, 0)
        setProjectedDisplayTime(clamped, initialActualTime: currentTime(), canExpire: false)
        positionScrubLastTarget = clamped
        positionScrubPendingTarget = clamped
        logScrub("queue t=\(String(format: "%.3f", clamped)) precise=\(precise) busy=\(positionScrubIsBusy)")
        pumpPositionScrubQueue(forcePrecise: precise)
    }

    /// End position scrub; lands **exactly** on the thumb/cursor time (not the prior keyframe).
    ///
    /// Without `completion` the call blocks until the frame is there (up to 12 s; on 4K the
    /// window stood still for about 1.5 s). With `completion` it returns at once: the seek runs
    /// while the window keeps working, and `completion` comes when the frame is on screen or when
    /// another action (a new drag, play/pause, ±10 s) finishes the landing first.
    /// Callers must keep any scrub preview visible until the frame is there — during cache scrub
    /// mpv often still sits at the pre-drag time, so hiding GL early looks like a snap-back.
    func endPositionScrub(
        at finalTarget: Double? = nil,
        resumeIfNeeded: Bool = true,
        completion: ((ScrubLanding) -> Void)? = nil
    ) {
        guard let player else {
            stopPositionScrubPump()
            positionScrubRestore = nil
            positionScrubIsBusy = false
            completion?(ScrubLanding(target: max(finalTarget ?? 0, 0), actual: nil))
            return
        }

        let restore = positionScrubRestore
        stopPositionScrubPump()

        // Prefer explicit thumb time, then last preview target — never "current demuxer time"
        // alone, because cache-driven scrub never moved mpv during the drag.
        let land = max(
            finalTarget
                ?? positionScrubLastTarget
                ?? positionScrubPendingTarget
                ?? scrubTargetTime
                ?? currentTime()
                ?? 0,
            0
        )
        positionScrubPendingTarget = land
        setProjectedDisplayTime(land, initialActualTime: currentTime(), canExpire: false)

        while positionScrubIsBusy {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }

        // Re-enable hr-seek before the landing seek so absolute+exact is honored.
        _ = wmpv_end_scrub_mode(player)

        guard let completion else {
            // Exact seek: keyframe-only would snap back to the GOP start.
            applyScrubSeek(to: land, precise: true)
            finishLanding(land: land, restore: restore, resumeIfNeeded: resumeIfNeeded, waited: true)
            return
        }

        // Exact land without blocking the thread that draws the window.
        settlePendingLanding()
        _ = setPaused(true)
        positionScrubRestore = nil
        positionScrubLastTarget = nil
        positionScrubPendingTarget = nil
        guard wmpv_seek_scrub_start(player, land, 1) >= 0 else {
            completion(finishLanding(land: land, restore: restore, resumeIfNeeded: resumeIfNeeded, waited: true))
            return
        }
        logScrub("land start t=\(String(format: "%.3f", land))")
        landingGeneration &+= 1
        let generation = landingGeneration
        pendingLanding = PendingLanding(
            generation: generation,
            target: land,
            restore: restore,
            resumeIfNeeded: resumeIfNeeded,
            startedAt: ProcessInfo.processInfo.systemUptime,
            completion: completion
        )
        let timer = Timer(timeInterval: 0.004, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollPendingLanding(generation: generation)
            }
        }
        landingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// While an exact landing is pending: whether it will start playback again. A drag that
    /// starts meanwhile sees mpv paused and would otherwise take the video for stopped.
    var pendingLandingWillResume: Bool? {
        guard let pendingLanding else { return nil }
        return pendingLanding.resumeIfNeeded && (pendingLanding.restore?.wasPlaying ?? false)
    }

    private func pollPendingLanding(generation: UInt64) {
        guard var pending = pendingLanding, pending.generation == generation, let player else {
            landingTimer?.invalidate()
            landingTimer = nil
            return
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - pending.startedAt
        let elapsedMS = Int32(min(elapsed * 1000, 1_000_000))
        let landed = wmpv_poll_seek_landed(player, elapsedMS, &pending.sawSeekStart) != 0
        pendingLanding = pending
        guard landed || elapsed > Self.landingTimeout else { return }

        landingTimer?.invalidate()
        landingTimer = nil
        pendingLanding = nil
        let landing = finishLanding(
            land: pending.target,
            restore: pending.restore,
            resumeIfNeeded: pending.resumeIfNeeded,
            waited: true
        )
        logScrub(String(format: "land done dt=%.3fs", elapsed))
        pending.completion(landing)
    }

    /// Another action came during an exact landing: finish it now, without waiting for the frame.
    private func settlePendingLanding(resume: Bool = true) {
        guard let pending = pendingLanding else { return }
        landingTimer?.invalidate()
        landingTimer = nil
        pendingLanding = nil
        let landing = finishLanding(
            land: pending.target,
            restore: pending.restore,
            resumeIfNeeded: resume && pending.resumeIfNeeded,
            waited: false
        )
        pending.completion(landing)
    }

    /// A new drag during an exact landing: stop waiting and hand over the state to restore.
    private func takeOverPendingLanding() -> PositionScrubRestoreState? {
        guard let pending = pendingLanding else { return nil }
        landingTimer?.invalidate()
        landingTimer = nil
        pendingLanding = nil
        pending.completion(ScrubLanding(target: pending.target, actual: nil))
        return pending.restore
    }

    @discardableResult
    private func finishLanding(
        land: Double,
        restore: PositionScrubRestoreState?,
        resumeIfNeeded: Bool,
        waited: Bool
    ) -> ScrubLanding {
        guard let player else {
            return ScrubLanding(target: land, actual: nil)
        }

        settleLiveSeeksIfNeeded()
        presentCurrentFrame()

        let actual = currentTime() ?? -1
        logScrub("end land=\(String(format: "%.3f", land)) actual=\(String(format: "%.3f", actual))")
        // Hold projected time until demuxer is within tolerance so the slider doesn't jump.
        if actual >= 0, abs(actual - land) <= projectedTimeTolerance {
            clearProjectedDisplayTime()
        } else {
            setProjectedDisplayTime(land, initialActualTime: actual >= 0 ? actual : nil, canExpire: true)
        }

        if let restore {
            if wmpv_set_speed(player, restore.speed) >= 0 {
                speed = restore.speed
            }
            setMuted(restore.isMuted)
            _ = wmpv_set_play_direction(player, 0)
            if resumeIfNeeded, restore.wasPlaying {
                _ = setPaused(false)
            } else {
                _ = setPaused(true)
            }
        }

        positionScrubRestore = nil
        positionScrubLastTarget = nil
        positionScrubPendingTarget = nil
        positionScrubIsBusy = false
        hasPendingLiveSeek = wmpv_has_live_seek_work(player) != 0
        return ScrubLanding(target: land, actual: waited && actual >= 0 ? actual : nil)
    }

    func cancelPositionScrub() {
        guard positionScrubRestore != nil else { return }
        // Cancel should also honor the last thumb position, not demuxer lag.
        let land = positionScrubLastTarget ?? positionScrubPendingTarget ?? scrubTargetTime ?? currentTime()
        endPositionScrub(at: land, resumeIfNeeded: false)
    }

    private func startPositionScrubPump() {
        stopPositionScrubPump()
        // Also fire in eventTracking — the slider uses a modal mouse tracking loop.
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pumpPositionScrubQueue(forcePrecise: false)
            }
        }
        positionScrubPumpTimer = timer
        // .common covers default + eventTracking (slider modal mouse loop).
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopPositionScrubPump() {
        positionScrubPumpTimer?.invalidate()
        positionScrubPumpTimer = nil
    }

    private func pumpPositionScrubQueue(forcePrecise: Bool) {
        guard positionScrubRestore != nil else { return }
        guard !positionScrubIsBusy else { return }
        guard let target = positionScrubPendingTarget else {
            presentCurrentFrame()
            return
        }
        positionScrubPendingTarget = nil
        applyScrubSeek(to: target, precise: forcePrecise)

        // If the thumb moved during the seek, chase the latest sample immediately.
        if positionScrubPendingTarget != nil {
            pumpPositionScrubQueue(forcePrecise: false)
        }
    }

    private func applyScrubSeek(to target: Double, precise: Bool) {
        guard let player else { return }
        positionScrubIsBusy = true
        defer { positionScrubIsBusy = false }

        _ = setPaused(true)
        let before = currentTime() ?? -1
        let delta = target - (currentTime() ?? target)
        let t0 = ProcessInfo.processInfo.systemUptime

        if precise {
            // Mouse-up / click land: absolute+exact so we stop under the cursor.
            // AV1 4K can take several seconds once — acceptable only on release, not drag.
            _ = wmpv_seek_scrub_sync(player, target, 1, 12_000)
        } else if abs(delta) > 0.000_5, abs(delta) < 0.12 {
            // Fine motion during live decode fallback: step frames when possible.
            let steps = max(1, min(8, Int((abs(delta) * 60.0).rounded(.up))))
            let forward = delta > 0
            for _ in 0..<steps {
                _ = wmpv_frame_step(player, forward ? 1 : 0)
            }
        } else {
            // Coarse drag without cache: keyframes only (interactive on long GOPs).
            _ = wmpv_seek_scrub_sync(player, target, 0, 3000)
        }

        hasPendingLiveSeek = false
        let after = currentTime() ?? -1
        let dt = ProcessInfo.processInfo.systemUptime - t0
        logScrub(
            String(
                format: "seek %.3f→%.3f actual %.3f→%.3f dt=%.3fs precise=%@",
                before, target, before, after, dt, precise ? "yes" : "no"
            )
        )
        presentCurrentFrame()
    }

    private func logScrub(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = "[\(stamp)] \(line)\n"
        if let data = text.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: positionScrubLogURL.path) {
                if let handle = try? FileHandle(forWritingTo: positionScrubLogURL) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                }
            } else {
                try? data.write(to: positionScrubLogURL)
            }
        }
    }

    func presentCurrentFrame() {
        guard let renderView else { return }
        renderView.openGLContext?.makeCurrentContext()
        if let player {
            _ = wmpv_render_update(player)
            // Drain twice: first update after seek often only signals, second pulls pixels.
            _ = wmpv_render_update(player)
        }
        renderView.draw(renderView.bounds)
        renderView.openGLContext?.flushBuffer()
        CATransaction.flush()
        renderView.needsDisplay = true
        renderView.window?.displayIfNeeded()
        NSApp.updateWindows()
    }

    func beginJogScrub() {
        guard let player else { return }

        guard jogScrubRestoreState == nil else { return }

        settlePendingLanding()
        // Position scrub is the primary path; drop it if something still calls jog.
        if positionScrubRestore != nil {
            endPositionScrub(resumeIfNeeded: false)
        }

        jogScrubRestoreState = JogScrubRestoreState(speed: speed, isMuted: isMuted)
        jogScrubDirectionBackward = nil
        jogScrubLastSpeed = nil
        jogScrubIsPlaying = false
        abortLiveSeeksIfNeeded()
        clearProjectedDisplayTime()
        _ = wmpv_set_play_direction(player, 0)
        setMuted(true)
        _ = setPaused(true)
    }

    /// Legacy velocity jog (kept for compatibility). Prefer `scrubToPosition` for QTP-style scrubbing.
    func jogScrub(stepSeconds: Double, eventInterval: Double) {
        guard let player else { return }

        beginJogScrub()

        guard abs(stepSeconds) > 0.000_001 else {
            pauseJogScrub()
            return
        }

        let speed = TrackpadScrubTuning.jogSpeed(forStepSeconds: stepSeconds, eventInterval: eventInterval)
        let isBackward = stepSeconds < 0

        if jogScrubDirectionBackward != isBackward,
           wmpv_set_play_direction(player, isBackward ? 1 : 0) >= 0 {
            jogScrubDirectionBackward = isBackward
        }

        if jogScrubLastSpeed.map({ abs($0 - speed) >= TrackpadScrubTuning.jogSpeedUpdateThreshold }) ?? true,
           wmpv_set_speed(player, speed) >= 0 {
            self.speed = speed
            jogScrubLastSpeed = speed
        }

        if wmpv_set_pause(player, 0) >= 0 {
            pausedFallback = false
            jogScrubIsPlaying = true
        }

        renderView?.needsDisplay = true
    }

    func pauseJogScrub() {
        guard jogScrubRestoreState != nil else { return }
        guard jogScrubIsPlaying else { return }
        _ = setPaused(true)
        jogScrubIsPlaying = false
    }

    func endJogScrub() {
        guard let player, let restoreState = jogScrubRestoreState else { return }

        _ = setPaused(true)
        _ = wmpv_set_play_direction(player, 0)
        if wmpv_set_speed(player, restoreState.speed) >= 0 {
            speed = restoreState.speed
        }
        setMuted(restoreState.isMuted)
        jogScrubRestoreState = nil
        jogScrubDirectionBackward = nil
        jogScrubLastSpeed = nil
        jogScrubIsPlaying = false
        clearProjectedDisplayTime()
    }

    func setPlaybackTime(_ target: Double) {
        guard let player else { return }

        settlePendingLanding()
        abortLiveSeeksIfNeeded()
        let clampedTarget = max(target, 0)
        let actualBeforeSeek = currentTime()
        if wmpv_set_time(player, clampedTarget) >= 0 {
            setProjectedDisplayTime(clampedTarget, initialActualTime: actualBeforeSeek, canExpire: false)
            renderView?.needsDisplay = true
        }
    }

    func endScrubbing() {
        settlePendingLanding()
        if positionScrubRestore != nil {
            endPositionScrub(resumeIfNeeded: false)
        }
        settleLiveSeeksIfNeeded()
        endJogScrub()
    }

    func setSpeed(_ newSpeed: Double) {
        guard let player else { return }

        // A landing in progress would restore the old speed afterwards.
        settlePendingLanding()
        let clampedSpeed = min(max(newSpeed, 0.01), 100)
        // At 8x and 16x a heavy file (AV1 4K decodes at about 5.5x) leaves the picture far behind
        // the sound. Back at 1x, mpv raced the picture for 3–7 s to catch up (report item 27).
        // A light file keeps up, yet the picture still jumped 3–6 s ahead after 8x and 16x.
        // Slowing down from 4x or faster, or with picture and sound apart, now goes on from the
        // frame on screen: the sound comes back to the picture.
        var resyncTime: Double?
        if clampedSpeed < speed,
           positionScrubRestore == nil, jogScrubRestoreState == nil, !hasPendingLiveSeek,
           speed >= Self.speedResyncFrom
               || (doubleProperty("avsync").map { abs($0) > Self.speedResyncLag } ?? false) {
            resyncTime = currentTime()
        }
        if wmpv_set_speed(player, clampedSpeed) >= 0 {
            speed = clampedSpeed
            chosenSpeed = clampedSpeed
            if let resyncTime {
                logScrub(String(format: "speed resync to=%.3f", resyncTime))
                scrubExact(to: resyncTime)
            }
        }
    }

    func setVolume(_ newVolume: Double) {
        guard let player else { return }

        settlePendingLanding()
        let clampedVolume = min(max(newVolume, 0), 100)
        if wmpv_set_volume(player, clampedVolume) >= 0 {
            volume = clampedVolume
            if clampedVolume > Self.silentVolume {
                lastAudibleVolume = clampedVolume
            }
            if clampedVolume > 0, isMuted {
                setMuted(false)
            }
        }
    }

    /// The speaker button. "Sound off" is what the button shows (muted or volume near 0), so
    /// "sound on" must also lift a zero volume — every file opens at volume 0.
    func toggleMuted() {
        settlePendingLanding()
        if isMuted || volume <= Self.silentVolume {
            if volume <= Self.silentVolume {
                setVolume(lastAudibleVolume)
            }
            setMuted(false)
        } else {
            setMuted(true)
        }
    }

    /// At or below this volume the window shows the speaker as off.
    static let silentVolume: Double = 0.5

    func setMuted(_ muted: Bool) {
        guard let player else { return }

        if wmpv_set_mute(player, muted ? 1 : 0) >= 0 {
            isMuted = muted
        }
    }

    func magnify(by magnification: CGFloat) {
        let nextZoom = min(max(videoZoom + Double(magnification) * 5.0, -1.5), 6.0)
        if setVideoZoom(nextZoom) {
            videoZoom = nextZoom
            if nextZoom <= Self.zoomedThreshold {
                resetPan()
            }
        }
        scheduleZoomSettle()
    }

    /// A pinch reaches the engine without an "ended" phase, so it settles 0.35 s after its last step.
    /// A zoom that stayed within ±10 % snaps back to exactly fitted: no 2 % crop left behind (item 9).
    private func scheduleZoomSettle() {
        zoomSettleTimer?.invalidate()
        let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.zoomSettleTimer = nil
                guard self.videoZoom != 0, abs(self.videoZoom) < Self.zoomedThreshold else { return }
                if self.setVideoZoom(0) {
                    self.videoZoom = 0
                    self.resetPan()
                }
            }
        }
        zoomSettleTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func panVideo(deltaX: CGFloat, deltaY: CGFloat) {
        guard isVideoZoomed else { return }

        // mpv pans in fractions of the scaled picture. A fixed 0.0025 per point moved a 2x picture
        // 3 points per finger point and a 4x one 6 (item 9): divide by the picture size instead,
        // and stop where a picture edge would come inside the window edge.
        // A side where the picture is narrower than the window stays centred (limit 0).
        var stepX = Double(deltaX) * 0.0025
        var stepY = Double(deltaY) * 0.0025
        // Without mpv's rect: the fitted picture fills the window along at least one side.
        let spare = max(0, 1 - pow(2, -videoZoom)) / 2
        var limitX = spare
        var limitY = spare
        if let view = renderView, let frame = renderedVideoFrameRect(in: view.bounds),
           frame.width > 1, frame.height > 1, view.bounds.width > 1, view.bounds.height > 1 {
            stepX = Double(deltaX / frame.width)
            stepY = Double(deltaY / frame.height)
            limitX = max(0, 1 - Double(view.bounds.width / frame.width)) / 2
            limitY = max(0, 1 - Double(view.bounds.height / frame.height)) / 2
        }
        // Positive deltas move content right and down, and so does a positive mpv pan. With
        // `- stepY` a swipe down moved the picture up (report 15.12, item 11).
        let nextX = min(max(videoPanX + stepX, -limitX), limitX)
        let nextY = min(max(videoPanY + stepY, -limitY), limitY)
        if setVideoPan(x: nextX, y: nextY) {
            videoPanX = nextX
            videoPanY = nextY
        }
    }

    func rotateVideo(by degrees: Int) {
        let normalized = ((rotationDegrees + degrees) % 360 + 360) % 360
        if setVideoRotation(normalized) {
            rotationDegrees = normalized
        }
    }

    func stop() {
        destroy()
    }

    func destroy() {
        let abandonedLanding = pendingLanding
        landingTimer?.invalidate()
        landingTimer = nil
        pendingLanding = nil
        playbackStateTimer?.invalidate()
        playbackStateTimer = nil
        zoomSettleTimer?.invalidate()
        zoomSettleTimer = nil

        if let player {
            wmpv_destroy(player)
        }

        player = nil
        renderView?.engine = nil
        renderView = nil
        hasRenderContext = false
        isRunning = false
        pausedFallback = false
        targetPrimaries = nil
        updateDisplaySleepPrevention()
        defer {
            // Callers hide the scrub preview here; the engine is already reset.
            if let abandonedLanding {
                abandonedLanding.completion(ScrubLanding(target: abandonedLanding.target, actual: nil))
            }
        }
        speed = 1
        volume = Self.defaultStartupVolume
        isMuted = Self.defaultStartupMuted
        videoZoom = 0
        videoPanX = 0
        videoPanY = 0
        rotationDegrees = 0
        clearProjectedDisplayTime()
        hasPendingLiveSeek = false
        jogScrubRestoreState = nil
        jogScrubDirectionBackward = nil
        jogScrubLastSpeed = nil
        jogScrubIsPlaying = false
        stopPositionScrubPump()
        positionScrubRestore = nil
        positionScrubLastTarget = nil
        positionScrubPendingTarget = nil
        positionScrubIsBusy = false
    }

    private func settleLiveSeeksIfNeeded() {
        guard hasPendingLiveSeek, let player else { return }
        wmpv_settle_async_commands(player)
        hasPendingLiveSeek = false
    }

    private func abortLiveSeeksIfNeeded() {
        guard hasPendingLiveSeek, let player else { return }
        wmpv_abort_live_seek(player)
        hasPendingLiveSeek = false
    }

    private func resetPan() {
        if setVideoPan(x: 0, y: 0) {
            videoPanX = 0
            videoPanY = 0
        }
    }

    @discardableResult
    private func setVideoZoom(_ zoom: Double) -> Bool {
        guard let player else { return false }
        return wmpv_set_video_zoom(player, zoom) >= 0
    }

    @discardableResult
    private func setVideoPan(x: Double, y: Double) -> Bool {
        guard let player else { return false }
        return wmpv_set_video_pan(player, x, y) >= 0
    }

    @discardableResult
    private func setVideoRotation(_ degrees: Int) -> Bool {
        guard let player else { return false }
        return wmpv_set_video_rotate(player, Int64(degrees)) >= 0
    }

    private func applyStartupAudioDefaults() {
        setVolume(Self.defaultStartupVolume)
        setMuted(Self.defaultStartupMuted)
    }

    // MARK: - Screen colors, screen sleep, file state

    /// mpv draws into an OpenGL surface that macOS does not color-manage: on a P3 screen the
    /// BT.709 colors of a video were shown as P3 and looked oversaturated, unlike the scrub
    /// preview, which macOS converts. mpv converts the colors itself once it knows the screen.
    func matchColors(to screen: NSScreen?) {
        guard let player, let screen = screen ?? NSScreen.main else { return }
        let primaries = screen.canRepresent(.p3) ? "display-p3" : "auto"
        guard primaries != targetPrimaries else { return }
        if wmpv_set_property_text(player, "target-prim", primaries) >= 0 {
            targetPrimaries = primaries
        }
    }

    private func startPlaybackStateTimer() {
        playbackStateTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateDisplaySleepPrevention()
            }
        }
        playbackStateTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Ask macOS to keep the screen on while a video is playing (not paused, not on the last
    /// frame). Without it the screen went dark mid-film when display sleep was on.
    private func updateDisplaySleepPrevention() {
        let playing = player != nil && isRunning && !isPaused && !isAtEnd
        if playing, displaySleepActivity == nil {
            displaySleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated],
                reason: "WebM Player: video playing"
            )
        } else if !playing, let activity = displaySleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            displaySleepActivity = nil
        }
    }

    /// Whether the file opened. `loadfile` only queues it; mpv reports the result later.
    func loadState() -> LoadState {
        guard let player else { return .failed("player is not running") }
        let state = wmpv_load_state(player)
        if state > 0 { return .loaded }
        if state == 0 { return .loading }
        switch state {
        case -13: return .failed("could not open file: it is empty, damaged, or unreadable")
        case -16: return .failed("file contains neither video nor audio")
        case -17: return .failed("not a video file or format is not recognized")
        default: return .failed(String(cString: wmpv_error_string(state)))
        }
    }

    /// The file has a video track (not only sound).
    var hasVideoTrack: Bool {
        propertyText("current-tracks/video/id") != nil
    }

    /// mpv has decoded at least one frame.
    var hasVideoFrame: Bool {
        nativeVideoSize() != nil
    }

    /// YCbCr matrix mpv decodes this video with (`bt.709`, `bt.601`…), for the scrub cache colors.
    func videoColorMatrix() -> String? {
        propertyText("video-params/colormatrix")
    }

    /// `limited` or `full` — how the video stores brightness, for the scrub cache colors.
    func videoColorLevels() -> String? {
        propertyText("video-params/colorlevels")
    }

    /// Primaries (`bt.2020`…) and transfer (`hlg`, `pq`…) of the video: an HDR video needs the
    /// color mapping of mpv in the scrub cache too.
    func videoPrimaries() -> String? {
        propertyText("video-params/primaries")
    }

    func videoTransfer() -> String? {
        propertyText("video-params/gamma")
    }

    /// Slide-show videos have 0.5–4 frames a second.
    nonisolated static let lowestFrameRate = 0.5

    /// Frames per second of the video: mpv's measurement, else the container's value. Values
    /// above 240 are container noise (WebM often stores 1000) and are dropped.
    /// Below 5 one value alone can be noise too (mpv's measurement after a seek), so a slow
    /// video counts only when both values agree: a 2 fps video used to count as unknown and
    /// got 120 scrub pictures a second (report 15.12, item 9).
    func videoFrameRate() -> Double? {
        let values = ["estimated-vf-fps", "container-fps"].map { name -> Double? in
            guard let fps = doubleProperty(name), fps.isFinite, fps <= 240 else { return nil }
            return fps
        }
        if let fps = values.compactMap({ $0 }).first(where: { $0 >= 5 }) {
            return fps
        }
        guard let measured = values[0], let stored = values[1],
              measured >= Self.lowestFrameRate, stored >= Self.lowestFrameRate,
              abs(measured - stored) <= stored * 0.1 else {
            return nil
        }
        return stored
    }

    /// Width of the picture as the file asks to show it (phone videos stand upright): the scrub
    /// cache is cut from that picture. The stored frame of an upright phone video is lying down.
    func uprightVideoWidth() -> Int? {
        guard let size = nativeVideoSize() else { return nil }
        let rotation = ((integerProperty("video-dec-params/rotate") ?? 0) % 360 + 360) % 360
        return rotation == 90 || rotation == 270 ? size.height : size.width
    }

    /// Height of that picture: an upright video gets a smaller scrub picture (report 15.12, item 8).
    func uprightVideoHeight() -> Int? {
        guard let size = nativeVideoSize() else { return nil }
        let rotation = ((integerProperty("video-dec-params/rotate") ?? 0) % 360 + 360) % 360
        return rotation == 90 || rotation == 270 ? size.width : size.height
    }

    private func check(_ status: Int32, context: String) throws {
        guard status < 0 else { return }
        throw PlayerError("\(context): \(String(cString: wmpv_error_string(status)))")
    }
}

private func mpvRenderUpdateCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let view = Unmanaged<MpvRenderView>.fromOpaque(context).takeUnretainedValue()
    RunLoop.main.perform(inModes: [.common]) {
        view.draw(view.bounds)
        CATransaction.flush()
    }
}
