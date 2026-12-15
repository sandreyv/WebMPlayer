import AppKit
import Darwin
import Foundation
import OpenGL.GL3
import WebMPlayerCore
import WebMPlayerMpvShim

private func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fail(message)
    }
}

private func checkStatus(_ status: Int32, _ context: String) {
    guard status >= 0 else {
        fail("\(context): \(String(cString: wmpv_error_string(status)))")
    }
}

private func waitUntil(
    timeout: TimeInterval = 5,
    interval: useconds_t = 20_000,
    _ predicate: () -> Bool
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate() {
            return true
        }
        usleep(interval)
    }
    return predicate()
}

private func currentTime(_ player: OpaquePointer) -> Double {
    var value = 0.0
    checkStatus(wmpv_get_time(player, &value), "mpv did not expose current time")
    return value
}

private func propertyText(_ player: OpaquePointer, _ name: String) -> String {
    var buffer = [CChar](repeating: 0, count: 128)
    let status = name.withCString { propertyName in
        wmpv_get_property_text(player, propertyName, &buffer, Int32(buffer.count))
    }
    checkStatus(status, "mpv did not expose property \(name)")
    let end = buffer.firstIndex(of: 0) ?? buffer.count
    let bytes = buffer[..<end].map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

private func propertyDouble(_ player: OpaquePointer, _ name: String) -> Double {
    let text = propertyText(player, name)
    guard let value = Double(text), value.isFinite else {
        fail("mpv property \(name) was \(text), expected a finite number")
    }
    return value
}

private func checkProperty(_ player: OpaquePointer, _ name: String, equals expected: String) {
    let actual = propertyText(player, name)
    check(actual == expected, "mpv property \(name) was \(actual), expected \(expected)")
}

private func checkProperty(_ player: OpaquePointer, _ name: String, closeTo expected: Double, tolerance: Double = 0.000_001) {
    let actual = propertyText(player, name)
    guard let value = Double(actual) else {
        fail("mpv property \(name) was \(actual), expected numeric \(expected)")
    }
    check(abs(value - expected) <= tolerance, "mpv property \(name) was \(actual), expected \(expected)")
}

private func duration(_ player: OpaquePointer) -> Double {
    var value = 0.0
    checkStatus(wmpv_get_duration(player, &value), "mpv did not expose duration")
    return value
}

private func waitForTime(_ player: OpaquePointer, target: Double, tolerance: Double) -> Double {
    _ = waitUntil {
        abs(currentTime(player) - target) <= tolerance
    }
    return currentTime(player)
}

private func waitForLiveSeekToSettle(_ player: OpaquePointer, timeout: TimeInterval = 8) -> Bool {
    waitUntil(timeout: timeout, interval: 10_000) {
        wmpv_pump_live_seek(player) >= 0 && wmpv_has_live_seek_work(player) == 0
    }
}

private func renderUpdateCallback(_ context: UnsafeMutableRawPointer?) {
    _ = context
}

private func completePNGData(at url: URL) -> Data? {
    let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])
    let end = Data([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
    guard let data = try? Data(contentsOf: url),
          data.count >= 33,
          data.prefix(signature.count) == signature,
          data.suffix(end.count) == end else {
        return nil
    }
    return data
}

private func pngUInt32(_ data: Data, at offset: Int) -> Int {
    data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
}

private func pngChunkTypes(_ data: Data) -> Set<String> {
    var result = Set<String>()
    var offset = 8
    while offset + 12 <= data.count {
        let length = pngUInt32(data, at: offset)
        guard length >= 0, offset + 12 + length <= data.count else { break }
        let typeData = data[(offset + 4)..<(offset + 8)]
        result.insert(String(decoding: typeData, as: UTF8.self))
        offset += 12 + length
    }
    return result
}

private func pngChunkData(_ data: Data, type targetType: String) -> Data? {
    var offset = 8
    while offset + 12 <= data.count {
        let length = pngUInt32(data, at: offset)
        guard length >= 0, offset + 12 + length <= data.count else { return nil }
        let typeData = data[(offset + 4)..<(offset + 8)]
        if String(decoding: typeData, as: UTF8.self) == targetType {
            return data[(offset + 8)..<(offset + 8 + length)]
        }
        offset += 12 + length
    }
    return nil
}

let fixturePath = ProcessInfo.processInfo.environment["WEBM_PLAYER_CHECK_FIXTURE"]
    ?? ".verification/long-sample.webm"
let fixtureURL = URL(fileURLWithPath: fixturePath, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    .standardizedFileURL

check(FileManager.default.fileExists(atPath: fixtureURL.path), "fixture is missing: \(fixtureURL.path)")
guard let player = wmpv_create() else {
    fail("mpv did not create playback engine")
}
defer {
    wmpv_destroy(player)
}

checkStatus(wmpv_initialize(player), "mpv did not initialize")
// Live (drag) seeks stay on keyframes: an exact seek per drag sample took 0.2–1 s on AV1 4K.
// During a drag the exact frames come from the scrub cache; mpv lands exactly on release.
check(
    String(cString: wmpv_live_seek_flags()) == "absolute+keyframes",
    "live trackpad seek must stay on keyframes; the exact frame comes with the landing seek"
)
// Report 15.12, item 10: 2 GiB ahead and 1.5 GiB behind took 2.8–4.3 GB of memory on a 4K file.
checkProperty(player, "cache-secs", closeTo: 60)
checkProperty(player, "demuxer-cache-wait", equals: "no")
checkProperty(player, "demuxer-thread", equals: "yes")
checkProperty(player, "demuxer-max-back-bytes", closeTo: 268_435_456, tolerance: 1)
checkProperty(player, "demuxer-max-bytes", closeTo: 536_870_912, tolerance: 1)
checkProperty(player, "demuxer-readahead-secs", closeTo: 60)
checkProperty(player, "hwdec", equals: "videotoolbox-copy,auto-copy-safe")
checkProperty(player, "hwdec-software-fallback", equals: "yes")
checkProperty(player, "gpu-hwdec-interop", equals: "auto")
checkProperty(player, "vd-lavc-film-grain", equals: "auto")
checkProperty(player, "hwdec-extra-frames", closeTo: 64)
checkProperty(player, "vd-lavc-dr", equals: "yes")
checkProperty(player, "hr-seek-demuxer-offset", closeTo: 0.05)
checkProperty(player, "framedrop", equals: "vo")
checkProperty(player, "audio-channels", equals: "stereo")
checkProperty(player, "hr-seek-framedrop", equals: "no")
checkProperty(player, "video-sync", equals: "audio")
checkProperty(player, "interpolation", equals: "no")
checkProperty(player, "brightness", closeTo: 0)
checkProperty(player, "contrast", closeTo: 0)
checkProperty(player, "gamma", closeTo: 0)
checkProperty(player, "saturation", closeTo: 0)
checkProperty(player, "gamma-factor", closeTo: 1)
checkProperty(player, "icc-profile-auto", equals: "no")
checkProperty(player, "sdr-adjust-gamma", equals: "no")
checkProperty(player, "target-colorspace-hint", equals: "no")
checkProperty(player, "screenshot-format", equals: "png")
checkProperty(player, "screenshot-high-bit-depth", equals: "yes")
checkProperty(player, "screenshot-tag-colorspace", equals: "yes")
checkProperty(player, "screenshot-png-compression", closeTo: 0)
checkProperty(player, "screenshot-png-filter", closeTo: 0)
checkProperty(player, "screenshot-sw", equals: "yes")
checkStatus(wmpv_load_file(player, fixtureURL.path), "mpv did not load WebM fixture")
checkStatus(wmpv_set_pause(player, 1), "mpv did not pause fixture")
checkStatus(wmpv_set_play_direction(player, 1), "mpv did not enable backward jog playback")
checkProperty(player, "play-direction", equals: "backward")
checkStatus(wmpv_set_play_direction(player, 0), "mpv did not restore forward playback direction")
checkProperty(player, "play-direction", equals: "forward")

check(
    waitUntil {
        var loadedDuration = 0.0
        return wmpv_get_duration(player, &loadedDuration) >= 0 && loadedDuration > 1
    },
    "mpv did not load duration for WebM fixture"
)

let loadedDuration = duration(player)
let first = min(max(loadedDuration * 0.18, 0.8), loadedDuration - 0.8)
let second = min(max(loadedDuration * 0.36, 1.0), loadedDuration - 0.7)
let stale = min(max(loadedDuration * 0.12, 0.6), loadedDuration - 0.6)
let final = min(max(loadedDuration * 0.63, 1.2), loadedDuration - 0.5)

checkStatus(wmpv_seek_absolute(player, 0), "mpv did not seek to start")
_ = waitForTime(player, target: 0, tolerance: 0.35)

checkStatus(wmpv_seek_absolute_live(player, first), "mpv did not accept first live seek")
check(wmpv_has_live_seek_work(player) != 0, "live seek work should be visible after first live seek")
checkStatus(wmpv_cancel_live_seek_nowait(player), "mpv did not cancel live seek preview without blocking")
check(wmpv_has_live_seek_work(player) == 0, "nonblocking live seek cancel should clear visible live seek work")
checkStatus(wmpv_seek_absolute_live(player, first), "mpv did not accept first live seek after nonblocking cancel")
check(wmpv_has_live_seek_work(player) != 0, "live seek work should be visible after first live seek after cancel")
wmpv_abort_live_seek(player)
check(wmpv_has_live_seek_work(player) == 0, "aborting a live seek should clear visible live seek work")
checkStatus(wmpv_seek_absolute(player, 0), "mpv did not recover after aborting live seek")
_ = waitForTime(player, target: 0, tolerance: 0.35)

let finishTarget = min(max(loadedDuration * 0.48, 1.0), loadedDuration - 0.6)
checkStatus(wmpv_seek_absolute_live(player, first), "mpv did not accept live seek before finish helper")
checkStatus(wmpv_finish_live_seek(player, finishTarget), "mpv did not finish live seek at exact target")
check(wmpv_has_live_seek_work(player) == 0, "finish live seek should clear live seek work")
let landedAfterFinishHelper = waitForTime(player, target: finishTarget, tolerance: 0.16)
check(
    abs(landedAfterFinishHelper - finishTarget) <= 0.16,
    "finish live seek missed target: landed \(landedAfterFinishHelper), expected \(finishTarget)"
)
checkStatus(wmpv_seek_absolute(player, 0), "mpv did not reset after finish helper")
_ = waitForTime(player, target: 0, tolerance: 0.35)

checkStatus(wmpv_seek_absolute_live(player, first), "mpv did not accept first live seek after abort recovery")
checkStatus(wmpv_seek_absolute_live(player, second), "mpv did not accept second live seek")
checkStatus(wmpv_seek_absolute_live(player, stale), "mpv did not accept stale live seek")
checkStatus(wmpv_seek_absolute_live(player, final), "mpv did not accept final live seek")

check(wmpv_has_live_seek_work(player) != 0, "superseded live seeks should leave only the latest visible live work")
for _ in 0..<6 {
    checkStatus(wmpv_pump_live_seek(player), "mpv did not pump superseded live seek chain")
    usleep(10_000)
}
check(waitForLiveSeekToSettle(player), "superseded live seek chain did not settle")
let liveLandedAfterSupersede = currentTime(player)
check(
    abs(liveLandedAfterSupersede - final) <= 0.16,
    "superseded live seek should exact-land latest target before final landing: landed \(liveLandedAfterSupersede), expected \(final)"
)
checkStatus(wmpv_seek_absolute(player, final), "mpv did not exact-land after superseded live seek chain")
check(wmpv_has_live_seek_work(player) == 0, "exact landing after superseded live seek chain should clear live seek work")
let landedAfterSupersede = waitForTime(player, target: final, tolerance: 0.45)
check(
    abs(landedAfterSupersede - final) <= 0.45,
    "superseded live seek chain exact landing missed target: landed \(landedAfterSupersede), expected \(final)"
)

checkStatus(wmpv_seek_absolute(player, 0), "mpv did not reset after superseded live seek chain")
_ = waitForTime(player, target: 0, tolerance: 0.35)

var latestContinuousTarget = 0.0
for index in 0..<48 {
    let fraction = 0.12 + Double(index % 24) * 0.025
    let target = min(max(loadedDuration * fraction, 0.6), loadedDuration - 0.6)
    latestContinuousTarget = target
    checkStatus(wmpv_seek_absolute_live(player, target), "mpv did not accept long continuous live seek \(index)")
}
for _ in 0..<8 {
    checkStatus(wmpv_pump_live_seek(player), "mpv did not pump long continuous live seek chain")
    usleep(8_000)
}
check(waitForLiveSeekToSettle(player), "long continuous live seek chain did not settle")
let liveLandedAfterLongContinuousScrub = currentTime(player)
check(
    abs(liveLandedAfterLongContinuousScrub - latestContinuousTarget) <= 0.16,
    "long continuous live seek should exact-land latest target before final landing: landed \(liveLandedAfterLongContinuousScrub), expected \(latestContinuousTarget)"
)
checkStatus(wmpv_seek_absolute(player, final), "mpv did not exact-land after long continuous live seek chain")
check(wmpv_has_live_seek_work(player) == 0, "long continuous exact landing should clear live seek work")
let landedAfterLongContinuousScrub = waitForTime(player, target: final, tolerance: 0.45)
check(
    abs(landedAfterLongContinuousScrub - final) <= 0.45,
    "long continuous live seek chain exact landing missed target: landed \(landedAfterLongContinuousScrub), expected \(final)"
)

checkStatus(wmpv_seek_absolute(player, 0), "mpv did not reset after long continuous live seek chain")
_ = waitForTime(player, target: 0, tolerance: 0.35)
checkStatus(wmpv_seek_absolute_live(player, first), "mpv did not accept first live seek before immediate landing check")
checkStatus(wmpv_seek_absolute_live(player, second), "mpv did not accept second live seek before immediate landing check")
checkStatus(wmpv_seek_absolute_live(player, stale), "mpv did not accept stale live seek before immediate landing check")
checkStatus(wmpv_seek_absolute_live(player, final), "mpv did not accept final live seek before immediate landing check")

let immediateFinal = min(max(loadedDuration * 0.54, 1.1), loadedDuration - 0.5)
checkStatus(wmpv_seek_absolute(player, immediateFinal), "mpv did not exact-land immediately after queued live seeks")
check(wmpv_has_live_seek_work(player) == 0, "immediate exact landing should cancel queued live seek work")
let immediateLanded = waitForTime(player, target: immediateFinal, tolerance: 0.45)
check(
    abs(immediateLanded - immediateFinal) <= 0.45,
    "immediate exact landing seek missed target: landed \(immediateLanded), expected \(immediateFinal)"
)
for _ in 0..<12 {
    checkStatus(wmpv_pump_live_seek(player), "mpv did not pump after immediate exact landing")
    usleep(20_000)
}
let afterImmediatePump = currentTime(player)
check(
    abs(afterImmediatePump - immediateFinal) <= 0.55,
    "stale queued live seek changed time after immediate exact landing: time \(afterImmediatePump), expected \(immediateFinal)"
)

checkStatus(wmpv_seek_absolute(player, 0), "mpv did not reset after immediate exact landing")
_ = waitForTime(player, target: 0, tolerance: 0.35)
checkStatus(wmpv_seek_absolute_live(player, first), "mpv did not accept first live seek after immediate landing check")
checkStatus(wmpv_seek_absolute_live(player, second), "mpv did not accept second live seek after immediate landing check")
checkStatus(wmpv_seek_absolute_live(player, stale), "mpv did not accept stale live seek after immediate landing check")
checkStatus(wmpv_seek_absolute_live(player, final), "mpv did not accept final live seek after immediate landing check")

for _ in 0..<8 {
    checkStatus(wmpv_pump_live_seek(player), "mpv did not pump pending live seek")
    usleep(15_000)
}

checkStatus(wmpv_seek_absolute(player, final), "mpv did not perform exact landing seek")
check(wmpv_has_live_seek_work(player) == 0, "exact landing should clear live seek work")
let landed = waitForTime(player, target: final, tolerance: 0.45)
check(abs(landed - final) <= 0.45, "exact landing seek missed target: landed \(landed), expected \(final)")

for _ in 0..<12 {
    checkStatus(wmpv_pump_live_seek(player), "mpv did not pump after exact landing")
    usleep(20_000)
}

let afterPump = currentTime(player)
check(
    abs(afterPump - final) <= 0.55,
    "stale live seek changed time after exact landing: time \(afterPump), expected \(final)"
)

let backward = min(max(loadedDuration * 0.22, 0.9), loadedDuration - 0.9)
let forward = min(max(loadedDuration * 0.72, 1.4), loadedDuration - 0.4)
let backwardFinal = min(max(loadedDuration * 0.31, 1.1), loadedDuration - 0.8)

checkStatus(wmpv_seek_absolute_live(player, backward), "mpv did not accept backward rapid live seek")
checkStatus(wmpv_seek_absolute_live(player, forward), "mpv did not accept forward rapid live seek")
checkStatus(wmpv_seek_absolute_live(player, backwardFinal), "mpv did not accept final backward rapid live seek")
for _ in 0..<10 {
    checkStatus(wmpv_pump_live_seek(player), "mpv did not pump rapid back-forward-back seek")
    usleep(12_000)
}
check(waitForLiveSeekToSettle(player), "rapid back-forward-back live seek did not settle")
let liveLandedAfterRapidDirectionChange = currentTime(player)
check(
    abs(liveLandedAfterRapidDirectionChange - backwardFinal) <= 0.16,
    "rapid direction-change live seek should exact-land latest target before final landing: landed \(liveLandedAfterRapidDirectionChange), expected \(backwardFinal)"
)
checkStatus(wmpv_seek_absolute(player, backwardFinal), "mpv did not exact-land rapid back-forward-back seek")
check(wmpv_has_live_seek_work(player) == 0, "rapid back-forward-back exact landing should clear live seek work")
let landedAfterRapidDirectionChange = waitForTime(player, target: backwardFinal, tolerance: 0.45)
check(
    abs(landedAfterRapidDirectionChange - backwardFinal) <= 0.45,
    "rapid direction-change exact landing missed target: landed \(landedAfterRapidDirectionChange), expected \(backwardFinal)"
)

let application = NSApplication.shared
application.setActivationPolicy(.prohibited)
var pixelFormatAttributes: [NSOpenGLPixelFormatAttribute] = [
    NSOpenGLPixelFormatAttribute(NSOpenGLPFAOpenGLProfile),
    NSOpenGLPixelFormatAttribute(NSOpenGLProfileVersion3_2Core),
    NSOpenGLPixelFormatAttribute(NSOpenGLPFAColorSize), 24,
    NSOpenGLPixelFormatAttribute(NSOpenGLPFAAlphaSize), 8,
    NSOpenGLPixelFormatAttribute(NSOpenGLPFADoubleBuffer),
    NSOpenGLPixelFormatAttribute(NSOpenGLPFAAccelerated),
    0
]
guard let pixelFormat = NSOpenGLPixelFormat(attributes: &pixelFormatAttributes),
      let openGLContext = NSOpenGLContext(format: pixelFormat, share: nil) else {
    fail("OpenGL verification context could not be created")
}
openGLContext.makeCurrentContext()

var framebuffer: GLuint = 0
var colorTexture: GLuint = 0
glGenFramebuffers(1, &framebuffer)
glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
glGenTextures(1, &colorTexture)
glBindTexture(GLenum(GL_TEXTURE_2D), colorTexture)
glTexImage2D(
    GLenum(GL_TEXTURE_2D),
    0,
    GLint(GL_RGBA8),
    640,
    360,
    0,
    GLenum(GL_RGBA),
    GLenum(GL_UNSIGNED_BYTE),
    nil
)
glFramebufferTexture2D(
    GLenum(GL_FRAMEBUFFER),
    GLenum(GL_COLOR_ATTACHMENT0),
    GLenum(GL_TEXTURE_2D),
    colorTexture,
    0
)
check(
    glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE),
    "OpenGL verification framebuffer was incomplete"
)
defer {
    glDeleteTextures(1, &colorTexture)
    glDeleteFramebuffers(1, &framebuffer)
}

guard let capturePlayer = wmpv_create() else {
    fail("mpv did not create the dedicated frame-capture player")
}
defer { wmpv_destroy(capturePlayer) }
checkStatus(wmpv_initialize(capturePlayer), "frame-capture mpv did not initialize")
checkStatus(wmpv_set_volume(capturePlayer, 0), "frame-capture mpv did not mute volume")
checkStatus(wmpv_set_mute(capturePlayer, 1), "frame-capture mpv did not mute audio")
checkStatus(
    wmpv_create_render_context(capturePlayer, renderUpdateCallback, nil),
    "mpv did not create the same libmpv render context used by WebM Player"
)
checkStatus(wmpv_load_file(capturePlayer, fixtureURL.path), "frame-capture mpv did not load the fixture")
check(
    waitUntil(timeout: 8) {
        var value = 0.0
        return wmpv_get_duration(capturePlayer, &value) >= 0 && value > 1
    },
    "frame-capture mpv did not decode fixture metadata"
)
check(
    waitUntil(timeout: 8, interval: 20_000) {
        openGLContext.makeCurrentContext()
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
        wmpv_render_to_fbo(capturePlayer, framebuffer, 640, 360)
        wmpv_report_swap(capturePlayer)
        var value = 0.0
        return wmpv_get_time(capturePlayer, &value) >= 0 && value > 0.05
    },
    "frame-capture mpv did not present its first decoded frame"
)
checkStatus(wmpv_set_pause(capturePlayer, 1), "frame-capture mpv did not pause the fixture")

let nativeWidth = Int(propertyText(capturePlayer, "video-params/w")) ?? 0
let nativeHeight = Int(propertyText(capturePlayer, "video-params/h")) ?? 0
check(nativeWidth > 0 && nativeHeight > 0, "mpv did not expose native source dimensions")

func currentRenderedGeometry() -> MPVRenderedVideoGeometry {
    MPVRenderedVideoGeometry(
        viewportWidth: propertyDouble(capturePlayer, "osd-dimensions/w"),
        viewportHeight: propertyDouble(capturePlayer, "osd-dimensions/h"),
        marginLeft: propertyDouble(capturePlayer, "osd-dimensions/ml"),
        marginRight: propertyDouble(capturePlayer, "osd-dimensions/mr"),
        marginTop: propertyDouble(capturePlayer, "osd-dimensions/mt"),
        marginBottom: propertyDouble(capturePlayer, "osd-dimensions/mb")
    )
}

let fittedCrop = try VisibleVideoRegionMapper.sourceCrop(
    sourceWidth: nativeWidth,
    sourceHeight: nativeHeight,
    geometry: currentRenderedGeometry()
)
check(
    fittedCrop == SourcePixelCrop(x: 0, y: 0, width: nativeWidth, height: nativeHeight),
    "mpv aspect-fit geometry must map to the complete native source frame"
)

checkStatus(wmpv_set_video_zoom(capturePlayer, 1), "mpv did not accept 2x geometry test zoom")
checkStatus(wmpv_set_video_pan(capturePlayer, 0.18, -0.12), "mpv did not accept geometry test pan")
for _ in 0..<12 {
    openGLContext.makeCurrentContext()
    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
    wmpv_render_to_fbo(capturePlayer, framebuffer, 640, 360)
    wmpv_report_swap(capturePlayer)
    RunLoop.current.run(until: Date().addingTimeInterval(0.01))
}
let zoomedCrop = try VisibleVideoRegionMapper.sourceCrop(
    sourceWidth: nativeWidth,
    sourceHeight: nativeHeight,
    geometry: currentRenderedGeometry()
)
check(
    zoomedCrop.width < nativeWidth && zoomedCrop.height < nativeHeight &&
        zoomedCrop.x >= 0 && zoomedCrop.y >= 0 &&
        zoomedCrop.x + zoomedCrop.width <= nativeWidth &&
        zoomedCrop.y + zoomedCrop.height <= nativeHeight,
    "zoomed and panned mpv geometry must produce a strict in-bounds source crop"
)
checkStatus(wmpv_set_video_zoom(capturePlayer, 0), "mpv did not reset geometry test zoom")
checkStatus(wmpv_set_video_pan(capturePlayer, 0, 0), "mpv did not reset geometry test pan")
checkStatus(wmpv_set_video_rotate(capturePlayer, 90), "mpv did not accept geometry test rotation")
for _ in 0..<12 {
    openGLContext.makeCurrentContext()
    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
    wmpv_render_to_fbo(capturePlayer, framebuffer, 640, 360)
    wmpv_report_swap(capturePlayer)
    RunLoop.current.run(until: Date().addingTimeInterval(0.01))
}
checkProperty(capturePlayer, "video-rotate", closeTo: 90)
checkProperty(capturePlayer, "video-params/rotate", closeTo: 90)
let rotatedFittedCrop = try VisibleVideoRegionMapper.sourceCrop(
    sourceWidth: nativeHeight,
    sourceHeight: nativeWidth,
    geometry: currentRenderedGeometry()
)
check(
    rotatedFittedCrop == SourcePixelCrop(x: 0, y: 0, width: nativeHeight, height: nativeWidth),
    "mpv rotation geometry must map against the explicitly rotated source dimensions"
)

let captureTarget = min(max(loadedDuration * 0.42, 1.0), loadedDuration - 0.5)
checkStatus(wmpv_seek_absolute(capturePlayer, captureTarget), "mpv did not seek before native frame capture")
_ = waitForTime(capturePlayer, target: captureTarget, tolerance: 0.45)
for _ in 0..<30 {
    openGLContext.makeCurrentContext()
    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
    wmpv_render_to_fbo(capturePlayer, framebuffer, 640, 360)
    wmpv_report_swap(capturePlayer)
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
}

let captureURL = fixtureURL.deletingLastPathComponent().appendingPathComponent("native-capture-check.png")
try? FileManager.default.removeItem(at: captureURL)
defer { try? FileManager.default.removeItem(at: captureURL) }
openGLContext.makeCurrentContext()
glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
checkStatus(wmpv_screenshot_to_file(capturePlayer, captureURL.path), "libmpv did not accept native PNG capture")
check(
    waitUntil(timeout: 15, interval: 50_000) {
        completePNGData(at: captureURL) != nil
    },
    "libmpv did not finish the native PNG capture"
)
guard let captureData = completePNGData(at: captureURL) else {
    fail("native capture PNG was incomplete after libmpv reported success")
}
let captureWidth = pngUInt32(captureData, at: 16)
let captureHeight = pngUInt32(captureData, at: 20)
let captureBitDepth = Int(captureData[24])
check(
    captureWidth == nativeWidth && captureHeight == nativeHeight,
    "native capture was \(captureWidth)x\(captureHeight), source was \(nativeWidth)x\(nativeHeight)"
)
check(captureBitDepth >= 8, "native PNG capture had invalid bit depth \(captureBitDepth)")
let colorChunks = pngChunkTypes(captureData)
check(
    !colorChunks.isDisjoint(with: ["cICP", "iCCP", "sRGB", "gAMA", "cHRM"]),
    "native PNG capture did not contain a colorspace/profile tag"
)
let sourcePrimaries = propertyText(capturePlayer, "video-params/primaries")
let sourceTransfer = propertyText(capturePlayer, "video-params/gamma")
let cicpValues = pngChunkData(captureData, type: "cICP").map { Array($0) } ?? []
print(
    "Native capture verified: \(captureWidth)x\(captureHeight), \(captureBitDepth)-bit PNG, source \(sourcePrimaries)/\(sourceTransfer), cICP \(cicpValues), color tags \(colorChunks.sorted())"
)

print("WebMPlayerMpvChecks passed")
