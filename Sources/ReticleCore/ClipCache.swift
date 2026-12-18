import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import os

public enum ClipCacheError: Error, LocalizedError, Sendable, Equatable {
    case noImageOnPasteboard
    case invalidFile(String)
    case encodingFailed
    case entryNotFound(Int)

    public var exitCode: Int32 {
        switch self {
        case .noImageOnPasteboard:
            return 2
        default:
            return 1
        }
    }

    public var errorDescription: String? {
        switch self {
        case .noImageOnPasteboard:
            return "Pasteboard contains no image."
        case .invalidFile(let path):
            return "Invalid or unsupported image file: \(path)"
        case .encodingFailed:
            return "Failed to encode PNG image."
        case .entryNotFound(let id):
            return "Clip entry not found: #\(id)"
        }
    }
}

public final class ClipCache: Sendable {
    public let cacheDir: String
    public let manifestPath: String
    public let lockPath: String
    public let ttlSeconds: TimeInterval

    private static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "tif", "tiff", "bmp", "heic",
    ]
    private static let maxInputFileBytes = 50 * 1024 * 1024
    private static let maxManifestBytes = 16 * 1024 * 1024
    // A handoff can resolve many clips in succession. Cache a single small
    // decode, keyed by the exact bytes read under flock, never by mtime.
    private typealias Snapshot = (data: Data, manifest: ClipManifest)
    private let snapshot = OSAllocatedUnfairLock<Snapshot?>(initialState: nil)

    public init(
        cacheDir: String? = nil,
        ttlSeconds: TimeInterval? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let resolvedDir = SecurityFS.standardizeExpandedPath(
            cacheDir ?? SecurityFS.resolveClipDir(environment: environment),
            environment: environment
        )
        self.cacheDir = resolvedDir
        self.manifestPath = (resolvedDir as NSString).appendingPathComponent("index.json")
        self.lockPath = (resolvedDir as NSString).appendingPathComponent(".lock")
        if let ttlSeconds, ttlSeconds.isFinite, ttlSeconds > 0 {
            self.ttlSeconds = ttlSeconds
        } else if let raw = environment["RETICLE_TTL_HOURS"],
                  let hours = Double(raw),
                  hours.isFinite,
                  hours > 0 {
            self.ttlSeconds = hours * 3600.0
        } else {
            self.ttlSeconds = ReticleConstants.defaultClipTTLHours * 3600.0
        }
    }

    public static func resolveMaxDim(
        explicit: Int? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        if let explicit, explicit > 0 {
            return explicit
        }
        if let raw = environment["RETICLE_CLIP_MAX_DIM"],
           let parsed = Int(raw),
           parsed > 0 {
            return parsed
        }
        return nil
    }

    public static func formattedOutput(for entry: ClipEntry, mode: ClipOutputMode) -> String {
        switch mode {
        case .token:
            return "[reticle#\(entry.id) \(entry.width)x\(entry.height)]"
        case .path:
            return "@\(entry.path)"
        }
    }

    // MARK: - Pasteboard & Image Conversion

    public static func resolvePasteboard(
        name explicitName: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> NSPasteboard {
        if let explicitName, !explicitName.isEmpty {
            return NSPasteboard(name: NSPasteboard.Name(explicitName))
        }
        if let envName = environment["RETICLE_CLIP_PASTEBOARD"], !envName.isEmpty {
            return NSPasteboard(name: NSPasteboard.Name(envName))
        }
        return .general
    }

    public static func decodeCGImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    public static func decodeCGImage(fromFileURL url: URL) -> CGImage? {
        guard url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { return nil }
        guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              vals.isRegularFile == true,
              (vals.fileSize ?? 0) > 0,
              (vals.fileSize ?? 0) <= maxInputFileBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decodeCGImage(from: data)
    }

    public static func extractPasteboardImage(from pasteboard: NSPasteboard) -> CGImage? {
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png,
            .tiff,
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("org.webmproject.webp"),
            NSPasteboard.PasteboardType("com.compuserve.gif"),
            NSPasteboard.PasteboardType("public.heic"),
        ]
        for pType in imageTypes {
            if let data = pasteboard.data(forType: pType), !data.isEmpty, let img = decodeCGImage(from: data) {
                return img
            }
        }

        if let str = pasteboard.string(forType: .fileURL),
           let url = URL(string: str),
           let img = decodeCGImage(fromFileURL: url) {
            return img
        }

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls {
                if let img = decodeCGImage(fromFileURL: url) {
                    return img
                }
            }
        }
        return nil
    }

    public static func scaleIfNeeded(_ image: CGImage, maxDim: Int?) -> CGImage {
        guard let maxDim, maxDim > 0 else { return image }
        let w = image.width
        let h = image.height
        let longest = max(w, h)
        guard longest > maxDim, w > 0, h > 0 else { return image }

        let ratio = Double(maxDim) / Double(longest)
        let targetW = max(1, Int((Double(w) * ratio).rounded()))
        let targetH = max(1, Int((Double(h) * ratio).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }

    // MARK: - Cache Operations

    @discardableResult
    public func registerFile(
        atPath filePath: String,
        maxDim: Int? = nil,
        dedupe: Bool = true,
        now: Date = Date()
    ) throws -> ClipEntry {
        let cleanPath = SecurityFS.standardizeExpandedPath(filePath)
        try SecurityFS.ensureNotSymlink(cleanPath)

        var st = stat()
        guard Darwin.lstat(cleanPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0, st.st_size <= Self.maxInputFileBytes else {
            throw ClipCacheError.invalidFile(filePath)
        }

        let url = URL(fileURLWithPath: cleanPath)
        let ext = url.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else {
            throw ClipCacheError.invalidFile(filePath)
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= Self.maxInputFileBytes else {
            throw ClipCacheError.invalidFile(filePath)
        }

        if ext == "png", maxDim == nil, let dims = ImageRenderer.pngDimensions(data: data) {
            return try storePNGData(data, width: dims.width, height: dims.height, dedupe: dedupe, now: now)
        }

        guard let image = Self.decodeCGImage(from: data) else {
            throw ClipCacheError.invalidFile(filePath)
        }
        return try save(cgImage: image, maxDim: maxDim, dedupe: dedupe, now: now)
    }

    @discardableResult
    public func registerPNGData(
        _ pngData: Data,
        dedupe: Bool = true,
        now: Date = Date()
    ) throws -> ClipEntry {
        guard !pngData.isEmpty, pngData.count <= Self.maxInputFileBytes else {
            throw ClipCacheError.encodingFailed
        }
        if let dims = ImageRenderer.pngDimensions(data: pngData) {
            return try storePNGData(pngData, width: dims.width, height: dims.height, dedupe: dedupe, now: now)
        }
        return try save(imageData: pngData, maxDim: nil, dedupe: dedupe, now: now)
    }

    @discardableResult
    public func save(
        cgImage: CGImage,
        maxDim: Int? = nil,
        dedupe: Bool = true,
        now: Date = Date()
    ) throws -> ClipEntry {
        guard cgImage.width > 0, cgImage.height > 0 else {
            throw ClipCacheError.encodingFailed
        }
        let finalImage = Self.scaleIfNeeded(cgImage, maxDim: maxDim)
        guard finalImage.width > 0,
              finalImage.height > 0,
              let pngData = ImageRenderer.encodePNG(finalImage) else {
            throw ClipCacheError.encodingFailed
        }
        return try storePNGData(
            pngData,
            width: finalImage.width,
            height: finalImage.height,
            dedupe: dedupe,
            now: now
        )
    }

    @discardableResult
    public func save(
        imageData: Data,
        maxDim: Int? = nil,
        dedupe: Bool = true,
        now: Date = Date()
    ) throws -> ClipEntry {
        guard let image = Self.decodeCGImage(from: imageData) else {
            throw ClipCacheError.encodingFailed
        }
        return try save(cgImage: image, maxDim: maxDim, dedupe: dedupe, now: now)
    }

    @discardableResult
    public func saveFromPasteboard(
        pasteboardName: String? = nil,
        maxDim: Int? = nil,
        dedupe: Bool = true,
        copyFormattedOutputMode: ClipOutputMode? = nil,
        now: Date = Date()
    ) throws -> ClipEntry {
        let pasteboard = Self.resolvePasteboard(name: pasteboardName)
        guard let rawImage = Self.extractPasteboardImage(from: pasteboard),
              rawImage.width > 0,
              rawImage.height > 0 else {
            throw ClipCacheError.noImageOnPasteboard
        }
        let entry = try save(cgImage: rawImage, maxDim: maxDim, dedupe: dedupe, now: now)
        if let mode = copyFormattedOutputMode {
            let formatted = Self.formattedOutput(for: entry, mode: mode)
            pasteboard.clearContents()
            pasteboard.setString(formatted, forType: .string)
        }
        return entry
    }

    public func list(now: Date = Date()) throws -> [ClipEntry] {
        try withCacheLock { files in
            var manifest = try loadManifestLocked(files)
            if pruneLocked(&manifest, files: files, now: now.timeIntervalSince1970, checking: { _ in true }) {
                try saveManifestLocked(manifest)
            }
            return manifest.entries
        }
    }

    public func resolve(id: Int, now: Date = Date()) throws -> ClipEntry? {
        try withCacheLock { files in
            var manifest = try loadManifestLocked(files)
            if pruneLocked(&manifest, files: files, now: now.timeIntervalSince1970, checking: { $0.id == id }) {
                try saveManifestLocked(manifest)
            }
            return manifest.entries.first { $0.id == id }
        }
    }

    public func clear() throws {
        try withCacheLock { files in
            let manifest = try loadManifestLocked(files, clearing: true)
            for entry in manifest.entries {
                files.remove(entry.path)
            }
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: cacheDir) {
                for name in contents where name.lowercased().hasSuffix(".png") {
                    files.remove((cacheDir as NSString).appendingPathComponent(name))
                }
            }
            // Prompts can outlive the files they reference. Never reuse a
            // cleared number for another capture in this index.
            try saveManifestLocked(ClipManifest(nextId: manifest.nextId, entries: []))
        }
    }

    // MARK: - Internal Helpers

    private func storePNGData(
        _ pngData: Data,
        width: Int,
        height: Int,
        dedupe: Bool,
        now: Date
    ) throws -> ClipEntry {
        let digest = sha256Hex(pngData)
        let nowEpoch = now.timeIntervalSince1970

        return try withCacheLock { files in
            var manifest = try loadManifestLocked(files)
            let pruned = pruneLocked(&manifest, files: files, now: nowEpoch, matching: pngData) {
                dedupe && $0.sha256 == digest
            }

            if dedupe, let existing = manifest.entries.first(where: {
                $0.sha256 == digest && $0.width == width && $0.height == height
            }) {
                if pruned {
                    try saveManifestLocked(manifest)
                }
                return existing
            }

            let entryId = manifest.nextId
            guard entryId < Int.max else {
                throw SecurityFSError.ioFailed("Clip ID limit reached.")
            }
            manifest.nextId += 1
            let stamp = formatTimestampForFilename(now)
            let filename = "\(stamp)-\(entryId).png"
            let destPath = (cacheDir as NSString).appendingPathComponent(filename)
            try SecurityFS.atomicWrite(pngData, to: destPath, mode: 0o600)

            let entry = ClipEntry(
                id: entryId,
                path: destPath,
                width: width,
                height: height,
                sha256: digest,
                createdAt: nowEpoch,
                byteCount: pngData.count
            )
            manifest.entries.append(entry)
            do {
                try saveManifestLocked(manifest)
            } catch {
                files.remove(destPath)
                throw error
            }
            return entry
        }
    }

    private func withCacheLock<T>(_ body: (ClipDirectory) throws -> T) throws -> T {
        guard !cacheDir.isEmpty, !cacheDir.utf8.contains(0) else {
            throw SecurityFSError.unconfinedPath(cacheDir)
        }
        // withLock secures the parent directory before taking the exclusive flock.
        return try SecurityFS.withLock(lockPath: lockPath) {
            let fd = Darwin.open(cacheDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw SecurityFSError.notADirectory(cacheDir) }
            defer { Darwin.close(fd) }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, info.st_uid == Darwin.getuid(),
                  info.st_mode & 0o7777 == 0o700, let canonical = SecurityFS.realpathString(cacheDir) else {
                throw SecurityFSError.unconfinedPath(cacheDir)
            }
            return try body(ClipDirectory(fd: fd, root: cacheDir, canonical: canonical))
        }
    }

    private func loadManifestLocked(_ files: ClipDirectory, clearing: Bool = false) throws -> ClipManifest {
        let fd = Darwin.openat(files.fd, "index.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT {
                snapshot.withLock { $0 = nil }
                return ClipManifest()
            }
            if errno == ELOOP { throw SecurityFSError.symlinkRejected(manifestPath) }
            throw SecurityFSError.ioFailed("Cannot open clip manifest.")
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw SecurityFSError.ioFailed("Invalid clip manifest file.")
        }
        guard info.st_size > 0, info.st_size <= Self.maxManifestBytes else {
            if clearing { return ClipManifest() }
            throw SecurityFSError.ioFailed("Empty or oversized clip manifest.")
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try file.read(upToCount: Int(info.st_size)) ?? Data()
        guard data.count == info.st_size else {
            throw SecurityFSError.ioFailed("Incomplete clip manifest.")
        }
        if let cached = snapshot.withLock({ $0 }), cached.data == data { return cached.manifest }
        // Starting again at #1 on a damaged index can silently point an old
        // token at another capture. Only an explicit clear can discard a damaged index.
        var ids = Set<Int>()
        guard let decoded = try? JSONDecoder().decode(ClipManifest.self, from: data), decoded.nextId >= 1,
              decoded.entries.allSatisfy({ $0.id > 0 && $0.id < decoded.nextId && ids.insert($0.id).inserted }) else {
            if clearing { return ClipManifest() }
            throw SecurityFSError.ioFailed("Invalid clip manifest. Run 'reticle clip clear' to reset it.")
        }
        remember(data, manifest: decoded)
        return decoded
    }

    private func remember(_ data: Data, manifest: ClipManifest) {
        snapshot.withLock { $0 = data.count <= 1024 * 1024 ? (data, manifest) : nil }
    }

    private func saveManifestLocked(_ manifest: ClipManifest) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(manifest)
        guard data.count <= Self.maxManifestBytes else {
            throw SecurityFSError.ioFailed("Clip manifest size limit reached.")
        }
        try SecurityFS.atomicWrite(data, to: manifestPath, mode: 0o600)
        remember(data, manifest: manifest)
    }

    // The Python resolver reads index.json directly. Retire expired clips on
    // every operation, even beyond the first 1,000. Only list needs to stat
    // every live file. Other operations check candidates before returning one.
    private func pruneLocked(
        _ manifest: inout ClipManifest, files: ClipDirectory, now: Double, matching expected: Data? = nil,
        checking: (ClipEntry) -> Bool
    ) -> Bool {
        let count = manifest.entries.count
        manifest.entries.removeAll { entry in
            if now - entry.createdAt > ttlSeconds {
                files.remove(entry.path)
                return true
            }
            return entry.width <= 0 || entry.height <= 0 || entry.byteCount <= 0
        }
        // An invalid manifest can refer to one path with multiple IDs. Check
        // live candidates only after all removals have finished.
        manifest.entries.removeAll { checking($0) && !files.contains($0, matching: expected) }
        return manifest.entries.count != count
    }

    /// File checks and removals are relative to the open cache directory.
    /// Compare bytes so Unicode grapheme boundaries can't hide a separator.
    private struct ClipDirectory {
        let fd: Int32
        private let prefixes: [String]

        init(fd: Int32, root: String, canonical: String) {
            self.fd = fd
            var prefixes = [root + "/", canonical + "/"]
            // Older manifests may spell /private/tmp as /tmp, or vice versa.
            if canonical.hasPrefix("/private/tmp/") || canonical.hasPrefix("/private/var/") {
                prefixes.append(String(canonical.dropFirst("/private".count)) + "/")
            }
            self.prefixes = prefixes
        }

        func contains(_ entry: ClipEntry, matching expected: Data?) -> Bool {
            withRegularFile(entry.path) { parent, name, info in
                guard info.st_size == entry.byteCount else { return false }
                guard let expected else { return true }
                // An index digest is only a candidate. Check the bytes under
                // the same cache lock before reusing a temporary image.
                guard entry.byteCount == expected.count else { return false }
                let file = Darwin.openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard file >= 0 else { return false }
                defer { Darwin.close(file) }
                var opened = stat()
                guard Darwin.fstat(file, &opened) == 0,
                      opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                      opened.st_nlink == 1, opened.st_size == expected.count else { return false }
                let reader = FileHandle(fileDescriptor: file, closeOnDealloc: false)
                var offset = expected.startIndex
                while offset < expected.endIndex {
                    let length = min(256 * 1024, expected.endIndex - offset)
                    guard let chunk = try? reader.read(upToCount: length), !chunk.isEmpty,
                          chunk == expected[offset..<(offset + chunk.count)] else { return false }
                    offset += chunk.count
                }
                return true
            }
        }

        func remove(_ path: String) {
            _ = withRegularFile(path) { parent, name, _ in Darwin.unlinkat(parent, name, 0) == 0 }
        }

        private func withRegularFile(_ path: String, _ action: (Int32, String, stat) -> Bool) -> Bool {
            let bytes = path.utf8
            guard bytes.count < PATH_MAX, !bytes.contains(0),
                  let prefix = prefixes.first(where: { bytes.starts(with: $0.utf8) }) else { return false }
            var relative = bytes.dropFirst(prefix.utf8.count)
            var directory = fd
            defer { if directory != fd { Darwin.close(directory) } }
            if let slash = relative.lastIndex(of: UInt8(ascii: "/")) {
                // Preserve nested legacy paths, without ever traversing a link.
                let parent = relative[..<slash]
                guard parent.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy({
                    !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
                }) else { return false }
                let subdir = Darwin.openat(
                    fd, String(decoding: parent, as: UTF8.self), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
                )
                guard subdir >= 0 else { return false }
                directory = subdir
                relative = relative[relative.index(after: slash)...]
            }
            let name = String(decoding: relative, as: UTF8.self)
            guard name.hasSuffix(".png") ||
                    ClipCache.supportedExtensions.contains((name as NSString).pathExtension.lowercased()) else { return false }
            var info = stat()
            guard Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return false }
            return action(directory, name, info)
        }
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func formatTimestampForFilename(_ now: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt.string(from: now)
    }
}
