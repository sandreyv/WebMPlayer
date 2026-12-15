import Foundation

public enum SupportedVideoFile {
    /// Containers commonly encountered in browsers, cameras, phones, editors,
    /// downloads, broadcast captures, and older Windows media libraries.
    ///
    /// Codec support is intentionally not duplicated here: libmpv/FFmpeg probes
    /// the streams inside the container and selects hardware decoding when macOS
    /// supports it, then falls back to software decoding.
    public static let supportedExtensions: Set<String> = [
        "3g2", "3gp",
        "asf", "avi", "divx",
        "f4v", "flv",
        "m2t", "m2ts", "m4v", "mkv", "mov", "mp4", "mpe", "mpeg", "mpg", "mts", "mxf",
        "ogm", "ogv",
        "rm", "rmvb",
        "ts",
        "vob",
        "webm", "wmv"
    ]

    public static var sortedSupportedExtensions: [String] {
        supportedExtensions.sorted()
    }

    public static func canOpen(_ url: URL) -> Bool {
        url.isFileURL && supportedExtensions.contains(url.pathExtension.lowercased())
    }

    public static func displayName(for url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        return name.isEmpty ? url.lastPathComponent : name
    }

    public static func rejectionMessage(for url: URL) -> String {
        let suffix = url.pathExtension.isEmpty ? "without an extension" : ".\(url.pathExtension)"
        return "File \(suffix) is not a supported video format. "
            + "Supported containers include MP4, MKV, MOV, WebM, AVI, MPEG, MPEG-TS, M4V, FLV, OGV, WMV, and more."
    }
}
