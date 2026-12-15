import Foundation

public struct SourcePixelCrop: Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct MPVRenderedVideoGeometry: Equatable, Sendable {
    public let viewportWidth: Double
    public let viewportHeight: Double
    public let marginLeft: Double
    public let marginRight: Double
    public let marginTop: Double
    public let marginBottom: Double

    public init(
        viewportWidth: Double,
        viewportHeight: Double,
        marginLeft: Double,
        marginRight: Double,
        marginTop: Double,
        marginBottom: Double
    ) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.marginLeft = marginLeft
        self.marginRight = marginRight
        self.marginTop = marginTop
        self.marginBottom = marginBottom
    }
}

public enum VisibleVideoRegionError: LocalizedError, Equatable {
    case invalidSourceSize
    case invalidGeometry
    case videoOutsideViewport

    public var errorDescription: String? {
        switch self {
        case .invalidSourceSize:
            return "Invalid source frame dimensions"
        case .invalidGeometry:
            return "mpv did not return valid visible viewport geometry"
        case .videoOutsideViewport:
            return "Video is completely outside the window viewport"
        }
    }
}

public enum VisibleVideoRegionMapper {
    /// Maps mpv's rendered-video rectangle into source pixels. mpv reports
    /// margins in OSD coordinates; negative margins represent zoomed content
    /// extending beyond the viewport. The result uses top-left source origin,
    /// matching FFmpeg's crop coordinates.
    public static func sourceCrop(
        sourceWidth: Int,
        sourceHeight: Int,
        geometry: MPVRenderedVideoGeometry
    ) throws -> SourcePixelCrop {
        guard sourceWidth > 0, sourceHeight > 0 else {
            throw VisibleVideoRegionError.invalidSourceSize
        }

        let values = [
            geometry.viewportWidth,
            geometry.viewportHeight,
            geometry.marginLeft,
            geometry.marginRight,
            geometry.marginTop,
            geometry.marginBottom
        ]
        guard values.allSatisfy(\.isFinite),
              geometry.viewportWidth > 0,
              geometry.viewportHeight > 0 else {
            throw VisibleVideoRegionError.invalidGeometry
        }

        let renderedLeft = geometry.marginLeft
        let renderedTop = geometry.marginTop
        let renderedRight = geometry.viewportWidth - geometry.marginRight
        let renderedBottom = geometry.viewportHeight - geometry.marginBottom
        let renderedWidth = renderedRight - renderedLeft
        let renderedHeight = renderedBottom - renderedTop
        guard renderedWidth > 0, renderedHeight > 0 else {
            throw VisibleVideoRegionError.invalidGeometry
        }

        let visibleLeft = max(0, renderedLeft)
        let visibleTop = max(0, renderedTop)
        let visibleRight = min(geometry.viewportWidth, renderedRight)
        let visibleBottom = min(geometry.viewportHeight, renderedBottom)
        guard visibleRight > visibleLeft, visibleBottom > visibleTop else {
            throw VisibleVideoRegionError.videoOutsideViewport
        }

        let sourceLeft = (visibleLeft - renderedLeft) / renderedWidth * Double(sourceWidth)
        let sourceTop = (visibleTop - renderedTop) / renderedHeight * Double(sourceHeight)
        let sourceRight = (visibleRight - renderedLeft) / renderedWidth * Double(sourceWidth)
        let sourceBottom = (visibleBottom - renderedTop) / renderedHeight * Double(sourceHeight)

        let x0 = min(max(Int(floor(sourceLeft)), 0), sourceWidth - 1)
        let y0 = min(max(Int(floor(sourceTop)), 0), sourceHeight - 1)
        let x1 = min(max(Int(ceil(sourceRight)), x0 + 1), sourceWidth)
        let y1 = min(max(Int(ceil(sourceBottom)), y0 + 1), sourceHeight)

        return SourcePixelCrop(
            x: x0,
            y: y0,
            width: x1 - x0,
            height: y1 - y0
        )
    }
}

/// Size of the virtual 4K base the visible region is scaled to before the 4x pass of Exact Frame 4x.
public enum SelectedRegionBase {
    /// The longer side of the base. The base used to be 3840 wide whatever the shape: an upright
    /// region (a 9:16 video) then asked FFmpeg for 15360×27308, and FFmpeg takes a 15360-wide picture
    /// only up to 17203 high (report 15.12, item 1). Now 9:16 gives 2160×3840 and 8640×15360.
    public static let longSide = 3_840
    /// A base higher than this is not sent to FFmpeg: 4x of it stays under FFmpeg's 17203.
    public static let heightLimit = 4_300

    /// The runner gets the base width and derives the height with this same whole-number formula.
    public static func height(forWidth baseWidth: Int, crop: SourcePixelCrop) -> Int {
        let numerator = Int64(crop.height) * Int64(baseWidth)
        return max(1, Int((numerator + Int64(crop.width) / 2) / Int64(max(crop.width, 1))))
    }

    public static func size(for crop: SourcePixelCrop) -> (width: Int, height: Int) {
        var baseWidth = longSide
        if crop.height > crop.width {
            let numerator = Int64(crop.width) * Int64(longSide)
            baseWidth = max(1, Int((numerator + Int64(crop.height) / 2) / Int64(crop.height)))
        }
        // A region a few pixels wide can round the height far up: step the width down until it fits.
        while baseWidth > 1, height(forWidth: baseWidth, crop: crop) > heightLimit {
            baseWidth -= 1
        }
        return (baseWidth, height(forWidth: baseWidth, crop: crop))
    }
}
