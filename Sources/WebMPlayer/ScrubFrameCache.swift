import AppKit
import Foundation
import ImageIO

/// Dense scrub preview cache for QuickTime-like timeline dragging.
///
/// JPEGs live only under `NSTemporaryDirectory()/WebMPlayer-scrub-p<pid>-<uuid>/`.
/// Frames are loaded **on demand** from disk (small LRU in RAM) so we can keep
/// near-display / near-native resolution without multi-GB decoded bitmaps.
/// Everything is deleted on `purge()` (close, stop, open another file, tearDown).
@MainActor
final class ScrubFrameCache {
    nonisolated static let sessionFolderPrefix = "WebMPlayer-scrub-"
    /// Folder of a session being deleted in the background.
    nonisolated static let trashSuffix = "-trash"
    /// Folders from older versions (no owner pid in the name) are removed only when this old.
    nonisolated static let legacyOrphanAge: TimeInterval = 60 * 60
    /// Soft cap on sample count so temp stays bounded on long films.
    /// 60k ≈ 8.3 min at 120 fps (covers the ~4:43 volleyball clip at full 120).
    static let maxFrameBudget = 60_000
    /// Target scrub sample rate (short/medium clips hit this; long ones are budget-capped).
    static let targetFPS = 120.0
    /// Decoded frames hot in RAM while dragging: at most this many…
    static let decodedLRULimit = 360
    /// …and at most this many bytes of decoded bitmaps (a 2560-wide frame is ~15 MB decoded;
    /// 360 of them pushed a 4K session past 1 GB).
    static let decodedLRUByteBudget = 256 * 1024 * 1024
    /// Never keep fewer than this many decoded frames, whatever the frame size.
    static let decodedLRUMinimum = 16
    /// Max distance (in samples) to search for a neighbor if exact index missing.
    static let nearestSearchRadius = 240
    /// Pixels of the whole strip: about 1.9 GB of JPEG at the 0.055–0.06 byte a pixel measured on
    /// Andrey's videos. Without a limit an 11-minute upright 4K video asked for about 7.3 GB and a
    /// 134-minute 4K one for about 3.3 GB (report 15.12, item 8).
    static let totalPixelBudget = 32_000_000_000.0
    /// Below this picture area (960×540) the strip takes fewer pictures a second instead.
    static let minimumFrameArea = 960.0 * 540.0
    /// The build stops when the JPEGs take more than this: grainy video compresses worse than
    /// the measured videos. The part already built keeps working.
    static let maximumDiskBytes: Int64 = 3 * 1024 * 1024 * 1024

    private let fileManager = FileManager.default

    private var sessionDirectory: URL?
    private var videoURL: URL?
    private var frameCount = 0
    private var durationSeconds: Double = 0
    /// Effective extract rate used for index ↔ time mapping.
    private(set) var fps: Double = 1
    /// Pixel width of extracted strip (for status / debugging).
    private(set) var stripWidth: Int = 0
    /// Which sample indices already exist on disk (progressive build).
    private var diskReady: [Bool] = []
    /// First index not yet known ready — sequential scan cursor while building.
    private var diskScanCursor = 0
    private var readyCount = 0
    /// Bytes of the JPEGs found so far (`maximumDiskBytes`).
    private var diskBytes: Int64 = 0
    /// Media time the strip reaches when the build stopped at `maximumDiskBytes`, else nil.
    private(set) var stoppedAtDiskLimitTime: Double?
    /// Color space the strip pictures are read with: the screen's for HDR video (`HDRMapping`).
    /// Nil reads them as a JPEG without a profile: sRGB.
    private var pictureColorSpace: CGColorSpace?
    /// Decoded LRU — not the full strip.
    private var decoded: [Int: NSImage] = [:]
    private var decodedOrder: [Int] = []
    /// LRU length for this session: `decodedLRULimit`, lowered by the byte budget once the
    /// first frame's pixel size is known.
    private var decodedLimit = ScrubFrameCache.decodedLRULimit
    private var buildProcess: Process?
    private var pollTimer: Timer?
    private var buildGeneration: UInt64 = 0
    private var isBuilding = false
    private var lastLoadedCount = 0

    private(set) var isReady = false

    /// 0...1 while extracting; 1 when ready.
    var onProgress: ((Double) -> Void)?
    var onReady: (() -> Void)?

    deinit {
        buildProcess?.terminate()
        if let sessionDirectory {
            Self.removeInBackground(sessionDirectory)
        }
    }

    /// True once at least one preview frame is on disk / loadable.
    var hasFrames: Bool {
        readyCount > 0 || !decoded.isEmpty
    }

    var loadedFrameCount: Int {
        readyCount
    }

    /// Adaptive fps: up to 120 on short clips, budget-capped on long ones, and never above the
    /// video's own frame rate — 120 samples/s of a 30 fps clip stored every frame four times.
    /// A slide-show video of 2 frames a second counts too: it used to get 120 (report 15.12, item 9).
    static func scrubFPS(forDuration duration: Double, sourceFPS: Double? = nil) -> Double {
        guard duration.isFinite, duration > 0.5 else { return 1 }
        var cap = targetFPS
        if let sourceFPS, sourceFPS.isFinite, sourceFPS >= MpvPlaybackEngine.lowestFrameRate {
            cap = min(cap, sourceFPS)
        }
        let budgetLimited = Double(maxFrameBudget) / duration
        return min(cap, max(0.5, budgetLimited))
    }

    struct StripPlan: Equatable {
        let fps: Double
        let width: Int
        /// Picture height the strip will have (`scale=width:-2`), for the budget.
        let height: Int
        let frameCount: Int
    }

    /// Rate and picture size of the strip.
    /// - An upright video gets the pictures of its landscape twin turned on end: a 2160×3840 video
    ///   used to get 1920×3414 pictures where a 3840×2160 one gets 1920×1080 (report 15.12, item 8).
    /// - The whole strip stays within `totalPixelBudget`: the pictures get smaller first, down to
    ///   `minimumFrameArea`, then the strip takes fewer pictures a second.
    /// - Parameters:
    ///   - sourceWidth, sourceHeight: the picture as the file asks to show it (phone videos upright).
    static func plan(
        duration: Double,
        sourceWidth: Int?,
        sourceHeight: Int?,
        viewportPixelWidth: Int?,
        sourceFPS: Double?
    ) -> StripPlan {
        var fps = scrubFPS(forDuration: duration, sourceFPS: sourceFPS)
        let sourceWide = max(sourceWidth ?? 1920, 1)
        let sourceHigh = max(sourceHeight ?? (sourceWide * 9 / 16), 1)
        let aspect = Double(sourceHigh) / Double(sourceWide)

        var width: Int
        if sourceHigh > sourceWide {
            let twinWidth = stripPixelWidth(
                duration: duration,
                sourceWidth: sourceHigh,
                viewportPixelWidth: viewportPixelWidth
            )
            width = Int((Double(twinWidth) / aspect).rounded())
        } else {
            width = stripPixelWidth(
                duration: duration,
                sourceWidth: sourceWide,
                viewportPixelWidth: viewportPixelWidth
            )
        }

        func frames(at rate: Double) -> Int {
            max(1, Int((duration * rate).rounded(.down)) + 1)
        }
        let plannedArea = Double(width) * Double(width) * aspect
        let allowedArea = totalPixelBudget / Double(frames(at: fps))
        if plannedArea > allowedArea {
            let area = max(allowedArea, min(plannedArea, minimumFrameArea))
            width = Int((area / aspect).squareRoot().rounded(.down))
            if area > allowedArea, duration > 0 {
                fps = max(0.5, min(fps, totalPixelBudget / area / duration))
            }
        }
        width = max(2, width - width % 2)
        let height = max(2, Int((Double(width) * aspect / 2).rounded()) * 2)
        return StripPlan(fps: fps, width: width, height: height, frameCount: frames(at: fps))
    }

    /// Choose strip width: prefer on-screen pixel width (and headroom for pinch-zoom),
    /// never above native, never multi-GB for long films.
    static func stripPixelWidth(
        duration: Double,
        sourceWidth: Int?,
        viewportPixelWidth: Int?
    ) -> Int {
        let native = max(sourceWidth ?? 1920, 320)
        let view = max(viewportPixelWidth ?? 1280, 640)
        // 2× viewport covers common trackpad zoom without looking soft; still ≤ native.
        let desired = min(native, max(view, min(view * 2, native)))

        // At 120 fps the strip is denser — slightly tighter width caps keep temp/build sane
        // while still beating the old soft 1280 proxy (especially with viewport×2 headroom).
        let durationCap: Int
        if duration > 45 * 60 {
            durationCap = 1280
        } else if duration > 15 * 60 {
            durationCap = 1600
        } else if duration > 5 * 60 {
            durationCap = 1920
        } else if duration > 3 * 60 {
            durationCap = min(native, 1920)
        } else {
            // Short clips at 120 fps: up to 2560 / native.
            durationCap = min(native, 2560)
        }

        // Floor 1600 on short/medium so scrub stays sharp vs full GL playback.
        let floorWidth = duration > 15 * 60 ? 960 : 1600
        return min(native, max(floorWidth, min(desired, durationCap)))
    }

    /// Delete this session and any leftover scrub folders from crashed runs.
    func purge() {
        buildGeneration &+= 1
        isBuilding = false
        isReady = false
        frameCount = 0
        durationSeconds = 0
        fps = 1
        stripWidth = 0
        videoURL = nil
        diskReady = []
        diskScanCursor = 0
        readyCount = 0
        diskBytes = 0
        stoppedAtDiskLimitTime = nil
        pictureColorSpace = nil
        decoded.removeAll(keepingCapacity: false)
        decodedOrder.removeAll(keepingCapacity: false)
        decodedLimit = Self.decodedLRULimit
        lastLoadedCount = 0

        pollTimer?.invalidate()
        pollTimer = nil

        if let process = buildProcess, process.isRunning {
            process.terminate()
        }
        buildProcess = nil

        if let sessionDirectory {
            self.sessionDirectory = nil
            Self.removeInBackground(sessionDirectory)
        }

        Self.purgeOrphanSessions()
    }

    /// The player is quitting. The background delete of `purge()` died with the player: a closed
    /// player left 862 files of 901 in the temp folder (report 15.12, item 7). `/bin/rm` deletes
    /// this player's folders instead: it is a process of its own and finishes after the player.
    func purgeBeforeQuit() {
        let builder = buildProcess
        purge()
        // ffmpeg stops within moments of the signal; until then it could still add a picture.
        let deadline = Date().addingTimeInterval(1)
        while let builder, builder.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        Self.removeOwnFoldersOutlivingPlayer()
    }

    nonisolated static func removeOwnFoldersOutlivingPlayer() {
        let fm = FileManager.default
        let ownPrefix = sessionFolderPrefix + "p\(getpid())-"
        guard let items = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let paths = items.filter { $0.lastPathComponent.hasPrefix(ownPrefix) }.map(\.path)
        guard !paths.isEmpty else { return }
        let remover = Process()
        remover.executableURL = URL(fileURLWithPath: "/bin/rm")
        remover.arguments = ["-rf", "--"] + paths
        remover.standardOutput = FileHandle.nullDevice
        remover.standardError = FileHandle.nullDevice
        try? remover.run()
    }

    /// Rename the folder out of the way at once, then delete it off the main thread:
    /// deleting tens of thousands of JPEGs here froze the window for seconds.
    nonisolated static func removeInBackground(_ directory: URL) {
        let fm = FileManager.default
        var target = directory
        if !directory.lastPathComponent.hasSuffix(trashSuffix) {
            let trash = directory.deletingLastPathComponent()
                .appendingPathComponent(directory.lastPathComponent + trashSuffix, isDirectory: true)
            if (try? fm.moveItem(at: directory, to: trash)) != nil {
                target = trash
            }
        }
        let doomed = target
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: doomed)
        }
    }

    /// Owner pid encoded in a session folder name (`WebMPlayer-scrub-p<pid>-<uuid>`).
    nonisolated static func ownerPID(ofSessionFolder name: String) -> pid_t? {
        guard name.hasPrefix(sessionFolderPrefix + "p") else { return nil }
        let rest = name.dropFirst(sessionFolderPrefix.count + 1)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return pid_t(rest[..<dash])
    }

    /// Whether a scrub folder is left over from a player that no longer runs.
    /// Folders of running players (this one included) stay: a second player used to wipe
    /// the cache of the first.
    nonisolated static func isOrphanSessionFolder(
        named name: String,
        modified: Date?,
        ownPID: pid_t,
        now: Date = Date()
    ) -> Bool {
        guard name.hasPrefix(sessionFolderPrefix) else { return false }
        if name.hasSuffix(trashSuffix) {
            return true
        }
        if let pid = ownerPID(ofSessionFolder: name) {
            if pid == ownPID {
                return false
            }
            // kill(pid, 0) fails with ESRCH only when no such process exists.
            return kill(pid, 0) != 0 && errno == ESRCH
        }
        // Older versions named folders without a pid: remove them once they are stale.
        guard let modified else { return false }
        return now.timeIntervalSince(modified) > legacyOrphanAge
    }

    /// Remove leftover `WebMPlayer-scrub-*` folders from crashed or closed players, off the main thread.
    nonisolated static func purgeOrphanSessions() {
        let ownPID = getpid()
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: fm.temporaryDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }
            for url in items {
                let name = url.lastPathComponent
                guard name.hasPrefix(sessionFolderPrefix) else { continue }
                let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if isOrphanSessionFolder(named: name, modified: modified, ownPID: ownPID) {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    /// Shell around ffmpeg (`"$@"`): stops it when the player (`$PPID`) is gone or when the
    /// player terminates the shell. Exit status is ffmpeg's own; 143 when stopped.
    nonisolated static let ffmpegWatchdogScript = """
    "$@" &
    child=$!
    trap 'kill -TERM "$child" 2>/dev/null; wait "$child"; exit 143' TERM INT HUP
    while kill -0 "$PPID" 2>/dev/null && kill -0 "$child" 2>/dev/null; do
      sleep 0.5
    done
    if ! kill -0 "$PPID" 2>/dev/null; then kill -TERM "$child" 2>/dev/null; fi
    wait "$child"
    """

    /// swscale options that give the JPEG strip the colors of the mpv picture.
    /// ffmpeg used to guess the input matrix on its own (BT.601 for untagged HD, which mpv shows
    /// as BT.709) and kept limited range in the JPEG: the strip looked off-tint next to the video.
    /// JPEG readers on macOS take YCbCr as BT.601 full range, so that is the output.
    /// - Parameters:
    ///   - matrix: mpv `video-params/colormatrix` (`bt.709`, `bt.601`, `bt.2020-ncl`…).
    ///   - range: mpv `video-params/colorlevels` (`limited` or `full`).
    ///   - hdr: how mpv maps an HLG or PQ video for the screen; nil for other video.
    nonisolated static func scaleColorOptions(
        matrix: String?,
        range: String?,
        sourceWidth: Int?,
        hdr: HDRMapping? = nil
    ) -> String {
        let inMatrix: String
        switch matrix?.lowercased() {
        case "bt.709":
            inMatrix = "bt709"
        case "bt.601":
            inMatrix = "bt601"
        case "bt.2020-ncl", "bt.2020-cl":
            inMatrix = "bt2020"
        case "smpte-240m":
            inMatrix = "smpte240m"
        case nil, "", "auto":
            // Not known yet: the same guess mpv makes for untagged video.
            inMatrix = (sourceWidth ?? 0) >= 1280 ? "bt709" : "bt601"
        default:
            // RGB, XYZ, YCgCo, ICtCp: nothing swscale can match, leave ffmpeg's own handling.
            return ""
        }
        let inRange = range?.lowercased() == "full" ? "full" : "limited"
        var options = ":in_color_matrix=\(inMatrix):in_range=\(inRange):out_color_matrix=bt601:out_range=full"
        if let hdr {
            options += ":in_primaries=\(hdr.inputPrimaries):in_transfer=\(hdr.inputTransfer)"
                + ":out_primaries=\(hdr.outputPrimaries):out_transfer=gamma22"
        }
        return options
    }

    /// mpv maps an HLG or PQ video for the screen itself (gamma 2.2, the screen's primaries) and
    /// draws into a surface macOS leaves as is. The strip gets the same mapping from ffmpeg and
    /// the screen's own color space, so macOS shows it unchanged: the HLG scrub picture used to
    /// be paler than the video by 18–66 of 255 (report 15.12, item 12).
    struct HDRMapping {
        /// ffmpeg names: `bt2020`, `arib-std-b67` (HLG) or `smpte2084` (PQ).
        let inputPrimaries: String
        let inputTransfer: String
        /// `smpte432` (Display P3) when mpv draws for a P3 screen, else `bt709`.
        let outputPrimaries: String
        /// The screen's color space: the strip pictures are read with it.
        let colorSpace: CGColorSpace

        /// - Parameters:
        ///   - primaries, transfer: mpv `video-params/primaries` and `video-params/gamma`.
        ///   - targetPrimaries: mpv `target-prim` (`display-p3` on a P3 screen).
        ///   - screenColorSpace: color space of the screen the window is on.
        init?(primaries: String?, transfer: String?, targetPrimaries: String?, screenColorSpace: CGColorSpace?) {
            let transfers = ["hlg": "arib-std-b67", "pq": "smpte2084"]
            let allPrimaries = [
                "bt.2020": "bt2020", "bt.709": "bt709", "display-p3": "smpte432", "dci-p3": "smpte431",
                "bt.601-525": "smpte170m", "bt.601-625": "bt470bg"
            ]
            guard let inputTransfer = transfer.flatMap({ transfers[$0.lowercased()] }),
                  let inputPrimaries = primaries.flatMap({ allPrimaries[$0.lowercased()] }) else {
                return nil
            }
            self.inputPrimaries = inputPrimaries
            self.inputTransfer = inputTransfer
            outputPrimaries = targetPrimaries == "display-p3" ? "smpte432" : "bt709"
            colorSpace = screenColorSpace
                ?? CGColorSpace(name: outputPrimaries == "smpte432" ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
        }
    }

    /// Start (or restart) building a high-quality dense JPEG strip.
    /// - Parameters:
    ///   - sourceWidth, sourceHeight: displayed size of the video (after rotation), in pixels.
    ///   - sourceFPS: the video's frame rate; the strip never samples faster than this.
    ///   - colorMatrix: YCbCr matrix the player decodes this video with (mpv `video-params/colormatrix`).
    ///   - colorRange: `limited` or `full` (mpv `video-params/colorlevels`).
    ///   - hdr: how mpv maps an HLG or PQ video for the screen; nil for other video.
    func startBuilding(
        videoURL: URL,
        duration: Double,
        sourceWidth: Int? = nil,
        sourceHeight: Int? = nil,
        viewportPixelWidth: Int? = nil,
        sourceFPS: Double? = nil,
        colorMatrix: String? = nil,
        colorRange: String? = nil,
        hdr: HDRMapping? = nil
    ) {
        purge()

        guard duration.isFinite, duration > 0.5 else { return }
        guard resolvedFFmpegURL() != nil else { return }

        self.videoURL = videoURL
        self.durationSeconds = duration
        let plan = Self.plan(
            duration: duration,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            viewportPixelWidth: viewportPixelWidth,
            sourceFPS: sourceFPS
        )
        self.fps = plan.fps
        self.stripWidth = plan.width
        frameCount = plan.frameCount
        pictureColorSpace = hdr?.colorSpace
        diskReady = Array(repeating: false, count: frameCount)
        diskScanCursor = 0
        readyCount = 0

        let session = fileManager.temporaryDirectory
            .appendingPathComponent(
                Self.sessionFolderPrefix + "p\(getpid())-" + UUID().uuidString,
                isDirectory: true
            )
        do {
            try fileManager.createDirectory(at: session, withIntermediateDirectories: true)
        } catch {
            return
        }
        sessionDirectory = session

        let generation = buildGeneration
        isBuilding = true
        isReady = false
        onProgress?(0)

        let width = stripWidth
        let pattern = session.appendingPathComponent("f_%06d.jpg").path
        let ffmpeg = resolvedFFmpegURL()!
        let fpsString = String(format: "%.4f", fps)

        let colorOptions = Self.scaleColorOptions(
            matrix: colorMatrix,
            range: colorRange,
            sourceWidth: sourceWidth,
            hdr: hdr
        )

        // High-quality strip: lanczos scale, low JPEG quant (q:v 2 ≈ visually near-lossless
        // at display sizes). VT decode keeps 4K AV1 builds interactive.
        let ffmpegArguments = [
            "-hide_banner",
            "-loglevel", "error",
            "-nostdin",
            "-y",
            "-hwaccel", "videotoolbox",
            "-i", videoURL.path,
            "-an",
            "-vf", "fps=\(fpsString),scale=\(width):-2:flags=lanczos\(colorOptions),setsar=1",
            "-q:v", "2",
            // Each JPEG appears under its final name only when complete: the poll used to
            // pick up half-written files.
            "-atomic_writing", "1",
            pattern
        ]

        let process = Process()
        // ffmpeg runs under a tiny shell watchdog that stops it when the player is gone:
        // after a crash ffmpeg used to keep filling the temp folder for minutes.
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.ffmpegWatchdogScript, "webmplayer-scrub", ffmpeg.path] + ffmpegArguments
        // Below the player: the strip build must not steal CPU from playback.
        process.qualityOfService = .utility
        process.standardOutput = FileHandle.nullDevice
        let errLog = session.appendingPathComponent("ffmpeg.err.log")
        fileManager.createFile(atPath: errLog.path, contents: nil)
        process.standardError = try? FileHandle(forWritingTo: errLog)
        buildProcess = process

        let poll = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.handleBuildPoll(expectedGeneration: generation)
            }
        }
        pollTimer = poll
        RunLoop.main.add(poll, forMode: .common)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                Task { @MainActor in
                    guard let self, self.buildGeneration == generation else { return }
                    self.finishBuild(generation: generation, success: false)
                }
                return
            }

            let status = process.terminationStatus
            Task { @MainActor in
                guard let self, self.buildGeneration == generation else { return }
                self.scanDiskForNewFrames()
                let finished = status == 0 || self.stoppedAtDiskLimitTime != nil
                self.finishBuild(generation: generation, success: finished && self.hasFrames)
            }
        }
    }

    /// Preview image for media time. Loads from disk on demand (nearest ready sample).
    func image(at time: Double) -> NSImage? {
        guard !diskReady.isEmpty, fps > 0 else { return nil }
        if isBuilding || !isReady {
            scanDiskForNewFrames()
        }
        guard readyCount > 0 else { return nil }

        let index = min(max(Int((time * fps + 0.000_1).rounded(.down)), 0), diskReady.count - 1)
        if let image = loadFrame(index: index) {
            return image
        }
        // Bounded neighbor search — full-strip O(n) walk destroyed scrub smoothness at 120 fps.
        let maxDistance = min(Self.nearestSearchRadius, diskReady.count - 1)
        for distance in 1...maxDistance {
            let lo = index - distance
            if lo >= 0, let image = loadFrame(index: lo) {
                return image
            }
            let hi = index + distance
            if hi < diskReady.count, let image = loadFrame(index: hi) {
                return image
            }
        }
        return nil
    }

    // MARK: - Private

    private func finishBuild(generation: UInt64, success: Bool) {
        guard buildGeneration == generation else { return }
        isBuilding = false
        pollTimer?.invalidate()
        pollTimer = nil
        scanDiskForNewFrames()
        isReady = success && hasFrames
        if isReady {
            onProgress?(1)
            onReady?()
        }
    }

    private func handleBuildPoll(expectedGeneration: UInt64) {
        guard buildGeneration == expectedGeneration else {
            pollTimer?.invalidate()
            pollTimer = nil
            return
        }
        scanDiskForNewFrames()
        if frameCount > 0 {
            onProgress?(min(0.99, Double(loadedFrameCount) / Double(frameCount)))
        }
        if isBuilding, stoppedAtDiskLimitTime == nil, diskBytes > Self.maximumDiskBytes {
            // Grainy video compresses badly: the strip stops here and the part built stays in use.
            stoppedAtDiskLimitTime = Double(diskScanCursor) / fps
            if let process = buildProcess, process.isRunning {
                process.terminate()
            }
        }
        if !isBuilding {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }

    /// Mark newly written f_XXXXXX.jpg. Sequential while building (ffmpeg writes in order).
    private func scanDiskForNewFrames() {
        guard let sessionDirectory, !diskReady.isEmpty else { return }

        // Advance contiguous prefix from diskScanCursor (O(new files), not O(all frames)).
        var index = diskScanCursor
        while index < diskReady.count {
            if diskReady[index] {
                index += 1
                continue
            }
            let url = sessionDirectory.appendingPathComponent(String(format: "f_%06d.jpg", index + 1))
            guard fileManager.fileExists(atPath: url.path) else { break }
            if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 32 {
                diskReady[index] = true
                readyCount += 1
                diskBytes += size.int64Value
                index += 1
            } else {
                // File created but still empty — wait for next poll.
                break
            }
        }
        diskScanCursor = index

        // After ffmpeg exits, fill any remaining gaps (rare non-contiguous finishes).
        if !isBuilding {
            for i in diskScanCursor..<diskReady.count where !diskReady[i] {
                let url = sessionDirectory.appendingPathComponent(String(format: "f_%06d.jpg", i + 1))
                guard fileManager.fileExists(atPath: url.path),
                      let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                      let size = attrs[.size] as? NSNumber,
                      size.intValue > 32 else {
                    continue
                }
                diskReady[i] = true
                readyCount += 1
                diskBytes += size.int64Value
            }
            diskScanCursor = diskReady.count
        }

        let loaded = readyCount
        if loaded != lastLoadedCount {
            lastLoadedCount = loaded
            if loaded >= max(1, frameCount - 1) {
                isReady = true
            }
        }
    }

    private func loadFrame(index: Int) -> NSImage? {
        guard index >= 0, index < diskReady.count else { return nil }
        if let hot = decoded[index] {
            touchLRU(index)
            return hot
        }
        guard diskReady[index] || fileExists(index: index) else { return nil }
        guard let sessionDirectory else { return nil }
        let url = sessionDirectory.appendingPathComponent(String(format: "f_%06d.jpg", index + 1))
        let picture: NSImage?
        if let pictureColorSpace {
            picture = Self.picture(at: url, readWith: pictureColorSpace)
        } else {
            picture = NSImage(contentsOf: url)
        }
        guard let image = picture else { return nil }
        diskReady[index] = true
        putLRU(index: index, image: image)
        return image
    }

    /// A strip JPEG read with `colorSpace` instead of the sRGB of a JPEG without a profile.
    private static func picture(at url: URL, readWith colorSpace: CGColorSpace) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let tagged = decoded.copy(colorSpace: colorSpace) else {
            return nil
        }
        return NSImage(cgImage: tagged, size: NSSize(width: tagged.width, height: tagged.height))
    }

    private func fileExists(index: Int) -> Bool {
        guard let sessionDirectory else { return false }
        let url = sessionDirectory.appendingPathComponent(String(format: "f_%06d.jpg", index + 1))
        return fileManager.fileExists(atPath: url.path)
    }

    private func putLRU(index: Int, image: NSImage) {
        if decoded.isEmpty,
           let rep = image.representations.first,
           rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            // First frame of the session: size the LRU by bytes of decoded bitmap (4 per pixel).
            let bytesPerFrame = rep.pixelsWide * rep.pixelsHigh * 4
            decodedLimit = min(
                Self.decodedLRULimit,
                max(Self.decodedLRUMinimum, Self.decodedLRUByteBudget / bytesPerFrame)
            )
        }
        decoded[index] = image
        touchLRU(index)
        while decodedOrder.count > decodedLimit {
            let evict = decodedOrder.removeFirst()
            decoded.removeValue(forKey: evict)
        }
    }

    private func touchLRU(_ index: Int) {
        if let pos = decodedOrder.firstIndex(of: index) {
            decodedOrder.remove(at: pos)
        }
        decodedOrder.append(index)
    }

    private func resolvedFFmpegURL() -> URL? {
        // The app's own ffmpeg first, Homebrew only outside the app (report item 40).
        BundledTools.url(for: "ffmpeg")
    }
}
