import Foundation
import ImageIO
import WebMPlayerCore

struct TemporalFrameRestorer: Sendable {
    static let `default` = TemporalFrameRestorer(
        runnerURL: bundledRunnerURL(),
        // The app's own ffmpeg and ffprobe first, Homebrew only outside the app (report item 40).
        ffmpegURL: BundledTools.preferredURL(for: "ffmpeg"),
        ffprobeURL: BundledTools.preferredURL(for: "ffprobe")
    )

    /// The formulas ship inside the app (Contents/Resources/FrameRestoration), so the button
    /// does not depend on any folder outside the app.
    static let bundledRunnerFolder = "FrameRestoration"
    static let runnerName = "webmplayer-source-locked-restorer"

    private static func bundledRunnerURL() -> URL {
        (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
            .appendingPathComponent(bundledRunnerFolder, isDirectory: true)
            .appendingPathComponent(runnerName, isDirectory: false)
    }

    static let sourceURL = "https://docs.opencv.org/4.x/d4/dee/tutorial_optical_flow.html"
    static let name = "Adaptive Multi-Frame Source-Locked 4x"
    static let licenseTitle = "OpenCV optical flow + FFmpeg / libswscale"
    static let outputScale = 4
    static let defaultCandidatePool = 121

    /// The longer side of the base is 3840 (`SelectedRegionBase`): a landscape region gets a
    /// 3840-wide base as before, an upright one a 3840-high base.
    static func selectedRegionBaseSize(for crop: SourcePixelCrop) -> (width: Int, height: Int) {
        SelectedRegionBase.size(for: crop)
    }

    static func selectedRegionOutputSize(for crop: SourcePixelCrop) -> (width: Int, height: Int) {
        let base = selectedRegionBaseSize(for: crop)
        return (base.width * outputScale, base.height * outputScale)
    }

    /// mpv `video-params/colormatrix` in the words of FFmpeg's scale filter. nil leaves FFmpeg's
    /// own choice: RGB, XYZ and the like have no YCbCr matrix to name.
    static func ffmpegColorMatrix(mpvName: String?) -> String? {
        switch mpvName?.lowercased() {
        case "bt.709": return "bt709"
        case "bt.601": return "bt601"
        case "bt.2020-ncl", "bt.2020-cl": return "bt2020"
        case "smpte-240m": return "smpte240m"
        default: return nil
        }
    }

    let runnerURL: URL
    let ffmpegURL: URL
    let ffprobeURL: URL

    struct OutputInfo: Sendable {
        let width: Int
        let height: Int
        let bitDepth: Int
        let pixelFormat: String
        let frameCount: Int
        let decodedCandidateCount: Int
        let selectedCandidateCount: Int
        let acceptedCandidateCount: Int
        let medianAcceptedPerPixel: Double
        let fusedPixelFraction: Double
        let centerSSIM: Double
        let temporalApplied: Bool
    }

    private struct RunnerMetrics: Sendable {
        var decodedCandidates = 0
        var selectedCandidates = 0
        var acceptedCandidates = 0
        var medianAcceptedPerPixel = 0.0
        var fusedPixelFraction = 0.0
        var centerSSIM = 1.0
        var temporalApplied = false
    }

    private final class MetricsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = RunnerMetrics()

        func update(_ metrics: RunnerMetrics) {
            lock.lock()
            value = metrics
            lock.unlock()
        }

        func snapshot() -> RunnerMetrics {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    var requiredPaths: [String] {
        [runnerURL.path, ffmpegURL.path, ffprobeURL.path]
    }

    var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: runnerURL.path) &&
            FileManager.default.isExecutableFile(atPath: ffmpegURL.path) &&
            FileManager.default.isExecutableFile(atPath: ffprobeURL.path)
    }

    @discardableResult
    func restore(
        frame: URL,
        output: URL,
        neighborVideo: URL? = nil,
        neighborTime: Double? = nil,
        candidatePool: Int = Self.defaultCandidatePool,
        storedFrame: Bool = false,
        colorMatrix: String? = nil,
        colorRange: String? = nil,
        rotationDegrees: Int = 0,
        crop: SourcePixelCrop? = nil,
        onStage: (@Sendable (String) -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        cancellation: EnhancementCancellation? = nil
    ) throws -> OutputInfo {
        // storedFrame: `frame` is mpv's screenshot of the stored frame (not turned, pixels made
        // square). The runner then decodes the neighbours the same way and turns both once.
        // colorMatrix / colorRange: mpv `video-params/colormatrix` and `colorlevels` of the video,
        // so the neighbours get the colours of the central frame (report 15.12, items 2, 3, 5).
        guard FileManager.default.fileExists(atPath: frame.path) else {
            throw PlayerError("Source frame not found: \(frame.path)")
        }
        if let neighborVideo,
           !FileManager.default.fileExists(atPath: neighborVideo.path) {
            throw PlayerError("Neighbor video file not found: \(neighborVideo.path)")
        }
        guard (9...241).contains(candidatePool) else {
            throw PlayerError("Neighbor candidate pool must be between 9 and 241")
        }
        var sourceArguments = ["--input-frame", frame.path]
        if let neighborVideo {
            sourceArguments += [
                "--input-video", neighborVideo.path,
                "--time", String(
                    format: "%.9f",
                    locale: Locale(identifier: "en_US_POSIX"),
                    max(0, neighborTime ?? 0)
                )
            ]
        }
        sourceArguments += ["--candidate-pool", String(candidatePool)]
        if storedFrame {
            sourceArguments.append("--stored-frame")
        }
        if let matrix = Self.ffmpegColorMatrix(mpvName: colorMatrix) {
            sourceArguments += [
                "--neighbour-color-matrix", matrix,
                "--neighbour-color-range", colorRange?.lowercased() == "full" ? "full" : "limited"
            ]
        }
        return try restore(
            source: frame,
            sourceArguments: sourceArguments,
            output: output,
            rotationDegrees: rotationDegrees,
            crop: crop,
            onStage: onStage,
            onProgress: onProgress,
            cancellation: cancellation
        )
    }

    @discardableResult
    func restore(
        video: URL,
        time: Double,
        output: URL,
        candidatePool: Int = Self.defaultCandidatePool,
        rotationDegrees: Int = 0,
        crop: SourcePixelCrop? = nil,
        onStage: (@Sendable (String) -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        cancellation: EnhancementCancellation? = nil
    ) throws -> OutputInfo {
        guard FileManager.default.fileExists(atPath: video.path) else {
            throw PlayerError("Video file not found: \(video.path)")
        }
        guard (9...241).contains(candidatePool) else {
            throw PlayerError("Neighbor candidate pool must be between 9 and 241")
        }
        return try restore(
            source: video,
            sourceArguments: [
                "--input-video", video.path,
                "--time", String(
                    format: "%.9f",
                    locale: Locale(identifier: "en_US_POSIX"),
                    max(0, time)
                ),
                "--candidate-pool", String(candidatePool)
            ],
            output: output,
            rotationDegrees: rotationDegrees,
            crop: crop,
            onStage: onStage,
            onProgress: onProgress,
            cancellation: cancellation
        )
    }

    private func restore(
        source: URL,
        sourceArguments: [String],
        output: URL,
        rotationDegrees: Int,
        crop: SourcePixelCrop?,
        onStage: (@Sendable (String) -> Void)?,
        onProgress: (@Sendable (Double) -> Void)?,
        cancellation: EnhancementCancellation?
    ) throws -> OutputInfo {
        let normalizedRotation = ((rotationDegrees % 360) + 360) % 360
        guard normalizedRotation.isMultiple(of: 90) else {
            throw PlayerError("Frame rotation must be a multiple of 90°")
        }
        guard isInstalled else {
            let missing = requiredPaths.filter { FileManager.default.fileExists(atPath: $0) == false }
            throw PlayerError("Source-locked runtime is not installed: \(missing.joined(separator: ", "))")
        }

        let sourceInfo = try probe(source)
        var displayWidth = sourceInfo.width
        var displayHeight = sourceInfo.height
        if sourceInfo.rotationDegrees == 90 || sourceInfo.rotationDegrees == 270 {
            swap(&displayWidth, &displayHeight)
        }
        if normalizedRotation == 90 || normalizedRotation == 270 {
            swap(&displayWidth, &displayHeight)
        }
        if let crop {
            guard crop.x >= 0,
                  crop.y >= 0,
                  crop.width > 0,
                  crop.height > 0,
                  crop.x <= displayWidth - crop.width,
                  crop.y <= displayHeight - crop.height else {
                throw PlayerError(
                    "Crop \(crop.x),\(crop.y) \(crop.width)x\(crop.height) exceeds " +
                        "rotated frame bounds \(displayWidth)x\(displayHeight)"
                )
            }
        }
        try FileManager.default.createDirectory(
            at: output.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let temporaryParent = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "webmplayer-temporal-cache-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: temporaryParent,
            withIntermediateDirectories: false
        )
        defer {
            // Last-resort cleanup if a future early return is added before the explicit cleanup below.
            try? FileManager.default.removeItem(at: temporaryParent)
        }

        let process = Process()
        process.executableURL = runnerURL
        process.currentDirectoryURL = runnerURL.deletingLastPathComponent()
        var processArguments = sourceArguments + [
            "--output", output.path,
            "--ffmpeg", ffmpegURL.path,
            "--ffprobe", ffprobeURL.path,
            "--rotation", String(normalizedRotation)
        ]
        if let crop {
            processArguments += [
                "--crop-x", String(crop.x),
                "--crop-y", String(crop.y),
                "--crop-width", String(crop.width),
                "--crop-height", String(crop.height),
                "--target-base-width", String(Self.selectedRegionBaseSize(for: crop).width)
            ]
        }
        process.arguments = processArguments
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        // The runner's .py files live inside the signed app bundle: Python must not write
        // __pycache__ next to them, or the bundle stops matching its signature.
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        // Python's TemporaryDirectory is nested here. The Swift process owns this
        // outer directory so app cancellation can still remove decoded neighbors
        // even when the child runner has to be force-terminated.
        environment["TMPDIR"] = temporaryParent.path
        process.environment = environment
        let metricsBox = MetricsBox()

        do {
            try FrameRestorationProcessRunner.default.runTemporalRestorationProcess(
                process,
                cancellation: cancellation,
                onOutput: { text in
                    if let progress = Self.progress(in: text) {
                        onProgress?(progress)
                    }
                    if let status = Self.status(in: text) {
                        onStage?(status)
                    }
                    if let metrics = Self.metrics(in: text) {
                        metricsBox.update(metrics)
                    }
                }
            )
        } catch {
            let restorationError = error
            do {
                try FileManager.default.removeItem(at: temporaryParent)
            } catch let cleanupError {
                throw PlayerError(
                    "\(restorationError.localizedDescription) Failed to remove temporary " +
                        "neighbor frames: \(cleanupError.localizedDescription)"
                )
            }
            throw restorationError
        }
        // The PNG is ready here. On any error the window deletes the output, so failing over a
        // leftover temp folder deleted a good picture (report item 34). The folder lies in the
        // system temp directory, which macOS cleans by itself.
        do {
            try FileManager.default.removeItem(at: temporaryParent)
        } catch {
            NSLog("WebM Player: temporary neighbour frames were not removed: %@", error.localizedDescription)
        }

        guard FileManager.default.fileExists(atPath: output.path),
              let imageSource = CGImageSourceCreateWithURL(output as CFURL, nil),
              CGImageSourceGetCount(imageSource) == 1,
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            throw PlayerError("Source-locked runtime did not produce a readable PNG: \(output.path)")
        }
        let restored = try probe(output)
        let expectedSize = crop.map(Self.selectedRegionOutputSize(for:)) ?? (
            width: displayWidth * Self.outputScale,
            height: displayHeight * Self.outputScale
        )
        let expectedWidth = expectedSize.width
        let expectedHeight = expectedSize.height
        guard image.width == expectedWidth, image.height == expectedHeight,
              restored.width == expectedWidth, restored.height == expectedHeight else {
            throw PlayerError(
                "Unexpected source-locked PNG dimensions: \(restored.width)x\(restored.height), expected \(expectedWidth)x\(expectedHeight)"
            )
        }
        guard restored.pixelFormat == "rgb48be" || restored.pixelFormat == "rgb48le" else {
            throw PlayerError("Source-locked PNG is not 16-bit RGB: \(restored.pixelFormat)")
        }
        let metrics = metricsBox.snapshot()
        return OutputInfo(
            width: restored.width,
            height: restored.height,
            bitDepth: 16,
            pixelFormat: restored.pixelFormat,
            frameCount: metrics.temporalApplied ? metrics.acceptedCandidates + 1 : 1,
            decodedCandidateCount: metrics.decodedCandidates,
            selectedCandidateCount: metrics.selectedCandidates,
            acceptedCandidateCount: metrics.acceptedCandidates,
            medianAcceptedPerPixel: metrics.medianAcceptedPerPixel,
            fusedPixelFraction: metrics.fusedPixelFraction,
            centerSSIM: metrics.centerSSIM,
            temporalApplied: metrics.temporalApplied
        )
    }

    private struct ProbeInfo {
        let width: Int
        let height: Int
        let pixelFormat: String
        let rotationDegrees: Int
    }

    private func probe(_ input: URL) throws -> ProbeInfo {
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = ffprobeURL
        process.arguments = [
            "-v", "error",
            "-select_streams", "v:0",
            "-show_entries", "stream=width,height,pix_fmt:stream_tags=rotate:stream_side_data=rotation",
            "-of", "json",
            input.path
        ]
        process.standardOutput = output
        process.standardError = error
        try process.run()
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForWriting.close()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        let errorData = try error.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(data: errorData, encoding: .utf8) ?? "unknown error"
            throw PlayerError("ffprobe failed to read \(input.lastPathComponent): \(message)")
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stream = (root["streams"] as? [[String: Any]])?.first,
              let width = stream["width"] as? Int,
              let height = stream["height"] as? Int,
              width > 0, height > 0 else {
            throw PlayerError("ffprobe did not return image dimensions: \(input.path)")
        }
        return ProbeInfo(
            width: width,
            height: height,
            pixelFormat: stream["pix_fmt"] as? String ?? "unknown",
            rotationDegrees: Self.rotationDegrees(in: stream)
        )
    }

    private static func rotationDegrees(in stream: [String: Any]) -> Int {
        var rawRotation: Any?
        if let sideData = stream["side_data_list"] as? [[String: Any]] {
            rawRotation = sideData.first(where: { $0["rotation"] != nil })?["rotation"]
        }
        if rawRotation == nil, let tags = stream["tags"] as? [String: Any] {
            rawRotation = tags["rotate"]
        }
        let numeric: Int
        if let number = rawRotation as? NSNumber {
            numeric = Int(number.doubleValue.rounded())
        } else if let text = rawRotation as? String, let value = Double(text) {
            numeric = Int(value.rounded())
        } else {
            numeric = 0
        }
        let normalized = ((numeric % 360) + 360) % 360
        return [0, 90, 180, 270].contains(normalized) ? normalized : 0
    }

    private static func progress(in text: String) -> Double? {
        let values = text
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> Double? in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let match = trimmed.wholeMatch(of: /([0-9]+(?:\.[0-9]+)?)%/),
                      let value = Double(match.1) else {
                    return nil
                }
                return value
            }
        guard let value = values.last else { return nil }
        return min(max(value / 100.0, 0), 1)
    }

    private static func status(in text: String) -> String? {
        text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .last(where: { $0.hasPrefix("STATUS: ") })
            .map { String($0.dropFirst("STATUS: ".count)) }
    }

    private static func metrics(in text: String) -> RunnerMetrics? {
        guard let line = text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .last(where: { $0.hasPrefix("METRICS: ") }) else {
            return nil
        }
        let payload = String(line.dropFirst("METRICS: ".count))
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return RunnerMetrics(
            decodedCandidates: object["decodedCandidates"] as? Int ?? 0,
            selectedCandidates: object["selectedCandidates"] as? Int ?? 0,
            acceptedCandidates: object["acceptedCandidates"] as? Int ?? 0,
            medianAcceptedPerPixel: object["medianAcceptedPerPixel"] as? Double ?? 0,
            fusedPixelFraction: object["fusedPixelFraction"] as? Double ?? 0,
            centerSSIM: object["centerSSIM"] as? Double ?? 1,
            temporalApplied: object["temporalApplied"] as? Bool ?? false
        )
    }
}
