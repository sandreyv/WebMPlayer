import Darwin
import Foundation

enum ProcessResourceLimits {
    static let targetOpenFileLimit: rlim_t = 8_192

    static func raiseOpenFileLimit() {
        var current = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &current) == 0 else { return }

        let target = min(max(current.rlim_cur, targetOpenFileLimit), current.rlim_max)
        guard target > current.rlim_cur else { return }

        var updated = current
        updated.rlim_cur = target
        _ = setrlimit(RLIMIT_NOFILE, &updated)
    }
}
