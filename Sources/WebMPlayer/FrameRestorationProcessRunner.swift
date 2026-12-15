import Darwin
import Foundation

/// Runs the Exact Frame 4x runner as a child process.
///
/// The runner applies formulas only: OpenCV optical flow merges neighbouring frames, FFmpeg scales
/// the frame 4x with Lanczos and a soft luma sharpen. No neural models are involved. This type
/// writes the runner's output to log files, passes it on line by line, and stops the runner on
/// cancellation, after a time or stall limit, or when it takes too much memory.
struct FrameRestorationProcessRunner: Sendable {
    static let `default` = FrameRestorationProcessRunner()

    private static let localBackendLogFolderName = "LocalBackendLogs"

    func runTemporalRestorationProcess(
        _ process: Process,
        cancellation: EnhancementCancellation? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) throws {
        try run(
            process,
            maximumRuntime: 18 * 60 * 60,
            stallTimeout: 30 * 60,
            timeoutMessage: "Source-locked 4x took too long to process the frame",
            memoryLimit: .frameRestoration,
            cancellation: cancellation,
            onOutput: onOutput
        )
    }

    private func run(
        _ process: Process,
        maximumRuntime: TimeInterval,
        stallTimeout: TimeInterval? = nil,
        timeoutMessage: String,
        memoryLimit: ProcessMemoryLimit? = nil,
        cancellation: EnhancementCancellation? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) throws {
        try cancellation?.check()
        let output = ProcessOutputCollector()
        let logFiles = try makeLocalBackendLogFiles()
        var stdoutHandle: FileHandle? = try ProcessLogHandle.open(
            at: logFiles.stdout,
            failurePrefix: "Failed to open local backend log file"
        )
        var stderrHandle: FileHandle? = try ProcessLogHandle.open(
            at: logFiles.stderr,
            failurePrefix: "Failed to open local backend log file"
        )
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
        defer {
            try? stdoutHandle?.close()
            try? stderrHandle?.close()
        }

        try process.run()
        try? stdoutHandle?.close()
        try? stderrHandle?.close()
        stdoutHandle = nil
        stderrHandle = nil
        cancellation?.register(process)
        var stdoutOffset: UInt64 = 0
        var stderrOffset: UInt64 = 0
        defer {
            cancellation?.unregister(process)
        }

        let finished = DispatchSemaphore(value: 0)
        let startedAt = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            process.waitUntilExit()
            finished.signal()
        }

        while finished.wait(timeout: .now() + 0.5) == .timedOut {
            drainLocalBackendLogs(
                logFiles,
                stdoutOffset: &stdoutOffset,
                stderrOffset: &stderrOffset,
                output: output,
                onOutput: onOutput
            )

            if cancellation?.isCancelled == true {
                terminate(process)
                removeLocalBackendLogs(logFiles)
                throw PlayerError(EnhancementCancellation.stoppedMessage)
            }

            let runtime = Date().timeIntervalSince(startedAt)
            if runtime > maximumRuntime {
                terminate(process)
                throw PlayerError("\(timeoutMessage). \(output.progressSummary) \(logFiles.diagnosticDescription)")
            }

            if let stallTimeout, output.secondsSinceLastActivity > stallTimeout {
                terminate(process)
                throw PlayerError("Frame processing stopped responding. \(output.progressSummary) \(logFiles.diagnosticDescription)")
            }

            if let memoryLimit,
               let residentMemoryMB = residentMemoryMB(for: process.processIdentifier),
               residentMemoryMB > memoryLimit.maximumResidentMemoryMB {
                terminate(process)
                throw PlayerError(
                    "Stopped: backend used \(residentMemoryMB) MB RAM, limit \(memoryLimit.maximumResidentMemoryMB) MB. " +
                    logFiles.diagnosticDescription
                )
            }
        }

        drainLocalBackendLogs(
            logFiles,
            stdoutOffset: &stdoutOffset,
            stderrOffset: &stderrOffset,
            output: output,
            onOutput: onOutput
        )

        try cancellation?.check()
        guard process.terminationStatus == 0 else {
            throw PlayerError(
                "Process exited with code \(process.terminationStatus): \(output.diagnosticText)\n" +
                logFiles.diagnosticDescription
            )
        }

        removeLocalBackendLogs(logFiles)
    }

    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        Thread.sleep(forTimeInterval: 0.5)
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func residentMemoryMB(for pid: Int32) -> Int? {
        let process = Process()
        let pipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "rss=", "-p", String(pid)]
        process.standardOutput = pipe
        process.standardError = errorPipe

        do {
            try process.run()
            try? pipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForWriting.close()
            process.waitUntilExit()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForReading.close()
            try? errorPipe.fileHandleForWriting.close()
            return nil
        }

        defer {
            try? pipe.fileHandleForReading.close()
            try? errorPipe.fileHandleForReading.close()
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = safeReadToEndOfFile(pipe.fileHandleForReading)
        let text = String(data: data, encoding: .utf8) ?? ""
        guard let rssKB = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return max(1, rssKB / 1024)
    }

    private func localBackendLogDirectory() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base
            .appendingPathComponent("WebM Player", isDirectory: true)
            .appendingPathComponent(Self.localBackendLogFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeLocalBackendLogFiles() throws -> ProcessLogFiles {
        let directory = try localBackendLogDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return ProcessLogFiles(
            directory: directory,
            stdout: directory.appendingPathComponent("stdout.log"),
            stderr: directory.appendingPathComponent("stderr.log")
        )
    }

    private func drainLocalBackendLogs(
        _ logFiles: ProcessLogFiles,
        stdoutOffset: inout UInt64,
        stderrOffset: inout UInt64,
        output: ProcessOutputCollector,
        onOutput: (@Sendable (String) -> Void)?
    ) {
        let chunks = [
            readAppendedData(from: logFiles.stdout, offset: &stdoutOffset),
            readAppendedData(from: logFiles.stderr, offset: &stderrOffset)
        ]

        for data in chunks where !data.isEmpty {
            output.append(data)
            if let text = String(data: data, encoding: .utf8) {
                onOutput?(text)
            }
        }
    }

    private func readAppendedData(from url: URL, offset: inout UInt64) -> Data {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }

            let fileSize = try handle.seekToEnd()
            guard fileSize > offset else { return Data() }
            let bytesToRead = Int(min(fileSize - offset, 1_048_576))
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: bytesToRead) ?? Data()
            offset += UInt64(data.count)
            return data
        } catch {
            return Data()
        }
    }

    private func removeLocalBackendLogs(_ logFiles: ProcessLogFiles) {
        try? FileManager.default.removeItem(at: logFiles.directory)
    }

    private func safeReadToEndOfFile(_ handle: FileHandle) -> Data {
        (try? handle.readToEnd()) ?? Data()
    }
}

private struct ProcessLogFiles {
    let directory: URL
    let stdout: URL
    let stderr: URL

    var diagnosticDescription: String {
        "Local backend logs: \(stdout.path) and \(stderr.path)"
    }
}

private final class ProcessOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let maximumBytes = 16 * 1024
    private var lastActivity = Date()
    private var lastProgress: Double?

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }

    var secondsSinceLastActivity: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return Date().timeIntervalSince(lastActivity)
    }

    var progressSummary: String {
        lock.lock()
        defer { lock.unlock() }
        if let lastProgress {
            return "Last progress: \(String(format: "%.1f", lastProgress * 100))%."
        }

        let diagnostic = diagnosticTextLocked()
        return diagnostic.isEmpty ? "No diagnostic output." : "Last output: \(diagnostic)"
    }

    var diagnosticText: String {
        lock.lock()
        defer { lock.unlock() }
        return diagnosticTextLocked()
    }

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        if data.count > maximumBytes {
            data.removeFirst(data.count - maximumBytes)
        }
        lastActivity = Date()
        if let text = String(data: chunk, encoding: .utf8),
           let progress = percentProgress(in: text) {
            lastProgress = progress
        }
        lock.unlock()
    }

    /// The runner names the cause in its `ERROR:` lines: they go first, then the stage it reached.
    /// The last 8 lines alone ended with FFmpeg's "Conversion failed!" and hid the cause
    /// (report 15.12, item 6).
    private func diagnosticTextLocked() -> String {
        let raw = String(data: data, encoding: .utf8) ?? ""
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { line in
                line.range(of: #"^[0-9]+(?:\.[0-9]+)?%$"#, options: .regularExpression) == nil
            }

        let causes = lines
            .filter { $0.hasPrefix("ERROR: ") }
            .map { String($0.dropFirst("ERROR: ".count)) }
        guard !causes.isEmpty else {
            return lines.suffix(8).joined(separator: "\n")
        }
        var picked = Array(causes.prefix(6))
        if let stage = lines.last(where: { $0.hasPrefix("STATUS: ") }) {
            picked.append("Stage: \(stage.dropFirst("STATUS: ".count))")
        }
        return picked.joined(separator: "\n")
    }
}

private struct ProcessMemoryLimit {
    /// The runner may use the physical memory minus 1 GB, but not less than 8 GB and not more than 24 GB.
    static var frameRestoration: ProcessMemoryLimit {
        let totalMemoryMB = max(4_096, Int(ProcessInfo.processInfo.physicalMemory / 1_048_576))
        return ProcessMemoryLimit(maximumResidentMemoryMB: max(8_000, min(24_000, totalMemoryMB - 1_024)))
    }

    let maximumResidentMemoryMB: Int
}

private func percentProgress(in text: String) -> Double? {
    let matches = text.matches(of: /([0-9]+(?:\.[0-9]+)?)%/)
    guard let match = matches.last, let value = Double(match.1) else { return nil }
    return min(max(value / 100.0, 0), 1)
}
