import AppKit

@MainActor
final class MpvRenderView: NSOpenGLView {
    weak var engine: MpvPlaybackEngine?
    var onScroll: ((NSEvent) -> Void)?
    var onMagnify: ((CGFloat) -> Void)?
    var onRotation: ((CGFloat, NSEvent.Phase) -> Void)?

    init() {
        super.init(frame: .zero, pixelFormat: Self.pixelFormat())!
        // Layer-backed NSOpenGLView often fails to show forced redraws after pause+seek.
        wantsLayer = false
        wantsBestResolutionOpenGLSurface = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        pixelFormat = Self.pixelFormat()
        wantsLayer = false
        wantsBestResolutionOpenGLSurface = true
    }

    func prepareForPlayback() throws {
        openGLContext?.makeCurrentContext()
        try engine?.createRenderContextIfNeeded(for: self)
    }

    override func prepareOpenGL() {
        super.prepareOpenGL()
        openGLContext?.makeCurrentContext()
        var swapInterval: GLint = 1
        openGLContext?.setValues(&swapInterval, for: .swapInterval)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let engine else {
            return
        }

        openGLContext?.makeCurrentContext()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let width = max(Int32(bounds.width * scale), 1)
        let height = max(Int32(bounds.height * scale), 1)
        engine.render(width: width, height: height)
        openGLContext?.flushBuffer()
        engine.reportSwap()
    }

    override func reshape() {
        super.reshape()
        needsDisplay = true
    }

    // Colours follow the screen: a P3 display gets P3 primaries, an sRGB one gets sRGB (report item 14).
    // Selector observers drop themselves when the view goes away, so no token bookkeeping is needed.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenProfileNotification, object: window)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowScreenDidChange(_:)),
            name: NSWindow.didChangeScreenNotification, object: window)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowScreenDidChange(_:)),
            name: NSWindow.didChangeScreenProfileNotification, object: window)
        engine?.matchColors(to: window.screen)
    }

    @objc private func windowScreenDidChange(_ notification: Notification) {
        engine?.matchColors(to: window?.screen)
    }

    override func scrollWheel(with event: NSEvent) {
        if let onScroll {
            onScroll(event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(event.magnification)
    }

    override func rotate(with event: NSEvent) {
        onRotation?(CGFloat(event.rotation), event.phase)
    }

    private static func pixelFormat() -> NSOpenGLPixelFormat {
        var attributes: [NSOpenGLPixelFormatAttribute] = [
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAOpenGLProfile),
            NSOpenGLPixelFormatAttribute(NSOpenGLProfileVersion3_2Core),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAColorSize), 24,
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAAlphaSize), 8,
            NSOpenGLPixelFormatAttribute(NSOpenGLPFADoubleBuffer),
            NSOpenGLPixelFormatAttribute(NSOpenGLPFAAccelerated),
            0
        ]

        return NSOpenGLPixelFormat(attributes: &attributes)!
    }
}
