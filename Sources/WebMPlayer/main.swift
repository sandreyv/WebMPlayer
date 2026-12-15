import AppKit
import Darwin

if CommandLine.arguments.dropFirst().first == "--ui-smoke-test" {
    _ = NSApplication.shared
    let payload = PlayerWindowController().uiSmokeTestPayload()
    let data = try! JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit(payload["passed"] == "true" ? 0 : 1)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)

let delegate = WebMPlayerAppDelegate()
app.delegate = delegate
app.run()
