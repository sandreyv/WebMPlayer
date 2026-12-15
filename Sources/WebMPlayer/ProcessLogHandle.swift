import Darwin
import Foundation

enum ProcessLogHandle {
    static func open(at url: URL, failurePrefix: String) throws -> FileHandle {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let flags = O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC
        let descriptor = Darwin.open(url.path, flags, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard descriptor >= 0 else {
            let reason = String(cString: strerror(errno))
            throw PlayerError("\(failurePrefix): \(url.path) (\(reason))")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}
