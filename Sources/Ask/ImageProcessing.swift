import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Turns pasted or dropped images into something the API accepts, once, before the first send:
/// PNG/JPEG/WebP/static GIF pass through untouched unless they need rotating or exceed the size cap;
/// HEIC, TIFF, animated GIF and others are converted. The long side is capped at 3000 px.
enum ImageProcessing {
    static let maxLongSide = 3000

    struct Result {
        var data: Data
        var mime: String
        var width: Int
        var height: Int
    }

    /// What the services take as it is.
    private static let sendableKinds: [String: String] = [
        UTType.png.identifier: "image/png", UTType.jpeg.identifier: "image/jpeg",
        UTType.webP.identifier: "image/webp", UTType.gif.identifier: "image/gif",
    ]

    /// The kind of picture these bytes are ("image/png"…), if they are one that can be sent as it is: one of the
    /// four kinds the services take, with at least one image in it whose size in pixels can be read. Nil for
    /// anything else: text, an empty file, a file that begins as a picture and stops before its data.
    ///
    /// This is what the system makes of the bytes, and so what a thumbnail of them shows. A picture cut off inside
    /// its data still passes (the system draws as much as there is); whether a service takes that is its answer.
    static func sendableKind(_ data: Data) -> String? {
        guard !data.isEmpty, let src = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(src) as String?, let mime = sendableKinds[type],
              CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0
        else { return nil }
        return mime
    }

    static func process(_ data: Data) -> Result? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(src) as String?,
              CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0
        else { return nil }

        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let frames = CGImageSourceGetCount(src)
        let hasAlpha = (props[kCGImagePropertyHasAlpha] as? Bool) ?? false
        let longSide = max(w, h)

        let passthroughMime: String? = {
            switch type {
            case UTType.png.identifier: return "image/png"
            case UTType.jpeg.identifier: return "image/jpeg"
            case UTType.webP.identifier: return "image/webp"
            case UTType.gif.identifier: return frames == 1 ? "image/gif" : nil
            default: return nil
            }
        }()

        if let mime = passthroughMime, orientation == 1, longSide <= maxLongSide {
            return Result(data: data, mime: mime, width: w, height: h)
        }

        // Re-render: applies EXIF orientation and caps the size.
        let target = min(longSide, maxLongSide)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: target,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }

        // Screenshots and graphics stay lossless; photos become JPEG.
        let isPhoto = type == UTType.jpeg.identifier || type == UTType.heic.identifier || type == UTType.heif.identifier
            || (props[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifFNumber] != nil
        let usePNG = hasAlpha || (!isPhoto && cg.width * cg.height <= 8_000_000)
        let outType = usePNG ? UTType.png : UTType.jpeg
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, outType.identifier as CFString, 1, nil) else { return nil }
        let destOpts: [CFString: Any] = usePNG ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(dest, cg, destOpts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return Result(data: out as Data, mime: usePNG ? "image/png" : "image/jpeg", width: cg.width, height: cg.height)
    }

    /// Reads images from a pasteboard: image files first, then raw image data. Returns [] if there are none,
    /// or if the pasteboard also carries plain text (copying from Word, Excel or Finder adds a picture of the text or an icon).
    static func images(from pb: NSPasteboard) -> [Data] {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]) as? [URL], !urls.isEmpty {
            // A file that can't be read stays in the list, as one that failed (no bytes), rather than drop out of it.
            return urls.map { (try? Data(contentsOf: $0)) ?? Data() }
        }
        if pb.types?.contains(.string) == true { return [] }
        let preferred: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier),
            NSPasteboard.PasteboardType(UTType.gif.identifier),
            .tiff,
        ]
        // One image per copied item, in its best available format.
        return (pb.pasteboardItems ?? []).compactMap { item in
            preferred.lazy.filter { item.types.contains($0) }.compactMap { item.data(forType: $0) }.first
        }
    }

    static func pasteboardHasImages(_ pb: NSPasteboard) -> Bool {
        if pb.canReadObject(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]) { return true }
        let types = Set(pb.types ?? [])
        if types.contains(.string) { return false }
        return !types.isDisjoint(with: [.png, .tiff,
                                        NSPasteboard.PasteboardType(UTType.jpeg.identifier),
                                        NSPasteboard.PasteboardType(UTType.heic.identifier),
                                        NSPasteboard.PasteboardType(UTType.webP.identifier),
                                        NSPasteboard.PasteboardType(UTType.gif.identifier)])
    }
}
