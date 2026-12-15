import Darwin
import Foundation

final class EnhancementCancellation: @unchecked Sendable {
    static let stoppedMessage = "Stopped by user."

    private let lock = NSLock()
    private var cancelled = false
    private var processes: [Int32: Process] = [:]

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func check() throws {
        if isCancelled {
            throw PlayerError(Self.stoppedMessage)
        }
    }

    func cancel() {
        let runningProcesses: [Process]
        lock.lock()
        cancelled = true
        runningProcesses = Array(processes.values)
        lock.unlock()

        for process in runningProcesses {
            terminate(process)
        }
    }

    func register(_ process: Process) {
        lock.lock()
        let shouldTerminate = cancelled
        if !shouldTerminate {
            processes[process.processIdentifier] = process
        }
        lock.unlock()

        if shouldTerminate {
            terminate(process)
        }
    }

    func unregister(_ process: Process) {
        lock.lock()
        processes[process.processIdentifier] = nil
        lock.unlock()
    }

    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        // cancel() comes from the window on the main thread: sleeping here froze the window
        // for 0.35 s per running process (report item 33). The hard stop waits off the main thread.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }
}
