import AppKit

/// Scrub preview that paints the cache frame into the **same rectangle mpv uses**
/// (osd-dimensions after video-zoom / video-pan), so scrub never “jumps” framing.
///
/// During cache scrub we hide the OpenGL surface. Re-deriving zoom/pan by hand
/// drifted from mpv (see screen recording 2026-07-28: jersey ↔ head flicker).
/// Prefer `mpvVideoFrameRect` from live `osd-dimensions`; fall back to keepaspect+zoom math.
@MainActor
final class ScrubPreviewCanvas: NSView {
    var image: NSImage? {
        didSet { needsDisplay = true }
    }

    /// Exact frame rect in this view’s coordinates (may extend outside bounds when zoomed).
    /// Sourced from mpv `osd-dimensions` — ground truth for zoom/pan.
    var mpvVideoFrameRect: NSRect? {
        didSet { needsDisplay = true }
    }

    /// Fallback when osd-dimensions are not ready yet.
    var videoAspectRatio: CGFloat? {
        didSet { needsDisplay = true }
    }

    var videoZoom: Double = 0 {
        didSet { needsDisplay = true }
    }

    var videoPanX: Double = 0 {
        didSet { needsDisplay = true }
    }

    var videoPanY: Double = 0 {
        didSet { needsDisplay = true }
    }

    /// The user's rotation (mpv `video-rotate`, clockwise). Cache frames are built upright for the file,
    /// but without this turn: the frame rect already has the turned shape, the picture must turn too
    /// (report item 24: an unturned picture squeezed into a turned frame).
    var rotationDegrees: Int = 0 {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
    }

    override var isOpaque: Bool { true }

    override var clipsToBounds: Bool {
        get { true }
        set { /* always clip like mpv viewport */ }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()

        guard let image else { return }

        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else { return }

        let drawRect: NSRect
        if let mpvVideoFrameRect, mpvVideoFrameRect.width > 0.5, mpvVideoFrameRect.height > 0.5 {
            drawRect = mpvVideoFrameRect
        } else {
            let aspect: CGFloat
            if let videoAspectRatio, videoAspectRatio > 0.01 {
                aspect = videoAspectRatio
            } else {
                aspect = imageSize.width / imageSize.height
            }
            drawRect = Self.presentationRect(
                aspectRatio: aspect,
                in: bounds,
                videoZoom: videoZoom,
                videoPanX: videoPanX,
                videoPanY: videoPanY
            )
        }

        NSGraphicsContext.current?.imageInterpolation = .high
        NSGraphicsContext.saveGraphicsState()
        bounds.clip()
        let turn = ((rotationDegrees % 360) + 360) % 360
        var target = drawRect
        if turn == 90 || turn == 180 || turn == 270 {
            // Draw around the frame centre, turned clockwise like mpv (AppKit angles run counter-clockwise).
            let transform = NSAffineTransform()
            transform.translateX(by: drawRect.midX, yBy: drawRect.midY)
            transform.rotate(byDegrees: -CGFloat(turn))
            transform.concat()
            let swapsSides = turn == 90 || turn == 270
            let width = swapsSides ? drawRect.height : drawRect.width
            let height = swapsSides ? drawRect.width : drawRect.height
            target = NSRect(x: -width / 2, y: -height / 2, width: width, height: height)
        }
        image.draw(
            in: target,
            from: NSRect(origin: .zero, size: imageSize),
            operation: .copy,
            fraction: 1.0,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Fallback: unzoomed keepaspect + mpv-style zoom (`2^zoom`) and pan fractions.
    static func presentationRect(
        aspectRatio: CGFloat,
        in bounds: NSRect,
        videoZoom: Double,
        videoPanX: Double,
        videoPanY: Double
    ) -> NSRect {
        let base = aspectFitRect(aspectRatio: aspectRatio, in: bounds)
        let scale = CGFloat(pow(2.0, videoZoom))
        guard scale.isFinite, scale > 0.01 else { return base }

        let scaledWidth = base.width * scale
        let scaledHeight = base.height * scale
        let panX = CGFloat(videoPanX) * scaledWidth
        // mpv: positive pan-y moves the picture down (osd-dimensions, report 15.12, item 11).
        // AppKit y grows up, so +panY lowers the origin.
        let panY = CGFloat(videoPanY) * scaledHeight

        let originX = base.midX - scaledWidth * 0.5 + panX
        let originY = base.midY - scaledHeight * 0.5 - panY

        return NSRect(x: originX, y: originY, width: scaledWidth, height: scaledHeight)
    }

    static func aspectFitRect(aspectRatio: CGFloat, in bounds: NSRect) -> NSRect {
        guard bounds.width > 0, bounds.height > 0, aspectRatio > 0 else {
            return bounds
        }

        let viewAspect = bounds.width / bounds.height
        if viewAspect > aspectRatio {
            let height = bounds.height
            let width = height * aspectRatio
            let x = bounds.minX + (bounds.width - width) * 0.5
            return NSRect(x: x, y: bounds.minY, width: width, height: height)
        } else {
            let width = bounds.width
            let height = width / aspectRatio
            let y = bounds.minY + (bounds.height - height) * 0.5
            return NSRect(x: bounds.minX, y: y, width: width, height: height)
        }
    }
}
