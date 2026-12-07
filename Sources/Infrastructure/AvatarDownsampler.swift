import CoreGraphics
import Foundation
import ImageIO

/// Decodes avatar/org-icon bytes straight to a small bitmap, so the resident image cache holds what
/// the UI draws rather than what GitHub serves.
///
/// Why: GitHub returns ~460 px originals and the app draws them at 16–26 pt (44 pt in Settings).
/// Decoding the original via `NSImage(data:)` and drawing it pins a full ~0.8 MB bitmap per cached
/// avatar — a long-running 1.3.0 build held ~64 MB of decoded avatars for ~100 cached images.
/// ImageIO's thumbnail path decodes directly at the target size, never materialising the original.
public enum AvatarDownsampler {
    /// A bitmap whose long edge is at most `maxPixelSize`, aspect kept and never upscaled, decoded
    /// eagerly (so the caller's first draw on the main thread doesn't pay for it). Nil when `data`
    /// isn't a decodable image (e.g. an HTML error page served with a 200).
    public static func image(from data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
