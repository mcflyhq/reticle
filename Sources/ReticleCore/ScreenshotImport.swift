import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// An offline image in display orientation. Notes use whole pixels from the
/// top left of this image. Opening it never touches the annotation store.
public struct ScreenshotImport: Sendable {
    public let image: CGImage
    public let filename: String

    private static let maxBytes = 50 * 1024 * 1024
    private static let maxPixels = 64_000_000

    public init(url: URL) throws {
        guard url.isFileURL, !url.path.contains("\0") else {
            throw ImportError("Use a local PNG or JPEG file.")
        }
        try self.init(filename: url.lastPathComponent) {
            // Check the very descriptor we read. Opening a pipe must not block.
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                let err = errno
                throw ImportError("Cannot open '\(url.path)': \(String(cString: strerror(err)))")
            }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= Self.maxBytes else {
                throw ImportError.invalidSize
            }
            guard let data = try? file.read(upToCount: Int(info.st_size)), data.count == info.st_size else {
                throw ImportError.unreadable(url.lastPathComponent)
            }
            return data
        }
    }

    /// A copied image may have only a TIFF representation. Files opened by
    /// path remain restricted to PNG and JPEG.
    public init(data: Data, filename: String) throws {
        try self.init(filename: (filename as NSString).lastPathComponent, allowTIFF: true) { data }
    }

    private init(filename: String, allowTIFF: Bool = false, read: () throws -> Data) throws {
        let expectedType: String
        // ImageIO can report .statusComplete after decoding only part of a
        // truncated screenshot. Check the PNG IEND chunk or JPEG EOI too.
        let trailer: [UInt8]
        switch (filename as NSString).pathExtension.lowercased() {
        case "png":
            expectedType = "public.png"
            trailer = [0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82]
        case "jpg", "jpeg":
            expectedType = "public.jpeg"
            trailer = [0xff, 0xd9]
        case "tif" where allowTIFF, "tiff" where allowTIFF:
            expectedType = "public.tiff"
            trailer = []
        default: throw ImportError("Unsupported image file '\(filename)'. Use a PNG or JPEG.")
        }
        let data = try read()
        guard !data.isEmpty, data.count <= Self.maxBytes else {
            throw ImportError("Use a nonempty copied image up to 50 MiB.")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              type == expectedType,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
            if expectedType == "public.tiff" { throw ImportError("Cannot read the copied TIFF image.") }
            throw ImportError.unreadable(filename)
        }
        guard width <= Self.maxPixels / height else {
            throw ImportError("Image is \(width)×\(height). Use a screenshot up to 64 megapixels.")
        }
        // Force the full image through the EXIF transform once, never the
        // embedded preview. Only the resulting pixels and basename are kept.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ]
        guard data.suffix(trailer.count).elementsEqual(trailer),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              (image.width == width && image.height == height) || (image.width == height && image.height == width) else {
            throw ImportError("Cannot decode '\(filename)'. Check that the image is complete.")
        }
        self.image = image
        self.filename = filename
    }

    private init(image: CGImage, filename: String) {
        self.image = image
        self.filename = filename
    }

    /// Replace whole pixels in the already oriented image, measured from the top left.
    /// Saving the result derives every asset, including the raw PNG, from this bitmap.
    public func redacting(_ masks: [RectF]) throws -> ScreenshotImport {
        guard !masks.isEmpty else { return self }
        let width = image.width
        let height = image.height
        for mask in masks {
            guard [mask.x, mask.y, mask.width, mask.height].allSatisfy({ $0.isFinite && $0.rounded() == $0 }),
                  mask.x >= 0, mask.y >= 0, !mask.isEmpty,
                  mask.x + mask.width <= Double(width), mask.y + mask.height <= Double(height) else {
                throw ImportError("Each redaction must cover whole pixels within the screenshot.")
            }
        }

        // Recreate named RGB spaces (including Display P3) without carrying an
        // embedded profile or the source data provider into the new image.
        let named = image.colorSpace?.name.flatMap { CGColorSpace(name: $0) }
        let space = named?.model == .rgb ? named : CGColorSpace(name: CGColorSpace.sRGB)
        let depth = max(8, image.bitsPerComponent)
        var format = CGImageAlphaInfo.premultipliedLast.rawValue
        if depth > 8 {
            format |= image.bitmapInfo.intersection([.byteOrderMask, .floatComponents]).rawValue
        }
        let failure = ImportError("Could not apply the screenshot redactions.")
        guard let space, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: depth,
            bytesPerRow: width * 4 * (depth / 8), space: space, bitmapInfo: format
        ) else { throw failure }
        context.setBlendMode(.copy)
        context.setShouldAntialias(false)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        for mask in masks {
            context.fill(CGRect(
                x: mask.x, y: Double(height) - mask.y - mask.height, width: mask.width, height: mask.height
            ))
        }
        guard let result = context.makeImage() else { throw failure }
        return ScreenshotImport(image: result, filename: filename)
    }

    public func save(
        notes: [(bounds: RectF, comment: String)], to store: AnnotationStore
    ) throws -> AnnotationSession {
        guard !notes.isEmpty else { throw ImportError("Add a note before saving.") }
        let viewport = RectF(x: 0, y: 0, width: Double(image.width), height: Double(image.height))
        let surface = TargetSurfaceContext(
            surfaceKind: .regionOnly, appName: "Image", windowTitle: filename,
            windowBounds: viewport, displayScale: 1
        )
        var session = AnnotationSession(title: filename, surface: surface, imageOriginPoints: .zero)
        for (bounds, comment) in notes {
            guard !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ImportError("Each pin needs a note.")
            }
            guard [bounds.x, bounds.y, bounds.width, bounds.height].allSatisfy({ $0.isFinite && $0.rounded() == $0 }),
                  bounds.x >= 0, bounds.y >= 0, !bounds.isEmpty,
                  bounds.x + bounds.width <= viewport.width, bounds.y + bounds.height <= viewport.height else {
                throw ImportError("Select whole pixels within the screenshot.")
            }
            session.annotations.append(Annotation(
                pinNumber: session.annotations.count + 1, sessionId: session.id,
                kind: .region, comment: comment, bounds: bounds
            ))
        }

        // Encode one image at a time outside the store lock.
        let images = store.prepareExportImages(for: session.id)
        func stage(_ png: Data?, suffix: String) throws -> String {
            guard let png else { throw ClipCacheError.encodingFailed }
            return try images.stage(png, filename: "\(session.id)-\(suffix).png")
        }

        session.rawFreezeImagePath = try stage(ImageRenderer.encodePNG(image), suffix: "raw")
        for index in session.annotations.indices {
            let pin = session.annotations[index]
            session.annotations[index].cropImagePath = try autoreleasepool {
                let crop = ImageRenderer.renderCrop(freezeImage: image, annotation: pin, padding: 56)
                return try stage(crop, suffix: "pin-\(pin.pinNumber)")
            }
        }
        session.compositeImagePath = try stage(
            ImageRenderer.renderComposite(freezeImage: image, session: session), suffix: "composite"
        )
        return try store.createSession(session, images: images)
    }

    private struct ImportError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }

        static let invalidSize = Self("Use a nonempty, regular PNG or JPEG file up to 50 MiB.")
        static func unreadable(_ name: String) -> Self {
            Self("Cannot read '\(name)' as a PNG or JPEG. Check the file and extension.")
        }
    }
}
