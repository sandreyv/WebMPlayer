import Foundation

/// Finds the command-line tools the player runs (ffmpeg, ffprobe).
///
/// The packaged app carries its own copies in Contents/MacOS, with their libraries in
/// Contents/Frameworks (script/build_and_run.sh). A Homebrew update therefore cannot change or
/// break the installed player (report item 40). A development build that runs outside an app
/// bundle has no copies and uses Homebrew, as before.
enum BundledTools {
    /// Places to look, in order: inside the app, Homebrew on Apple silicon, Homebrew on Intel.
    static func candidates(for name: String) -> [URL] {
        var urls: [URL] = []
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: name) {
            urls.append(bundled)
        }
        urls.append(URL(fileURLWithPath: "/opt/homebrew/bin/\(name)"))
        urls.append(URL(fileURLWithPath: "/usr/local/bin/\(name)"))
        return urls
    }

    /// The first copy that can run, or nil when there is none.
    static func url(for name: String) -> URL? {
        candidates(for: name).first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// The first copy that can run. With none, the Homebrew place, so an error message can name it.
    static func preferredURL(for name: String) -> URL {
        url(for: name) ?? URL(fileURLWithPath: "/opt/homebrew/bin/\(name)")
    }
}
