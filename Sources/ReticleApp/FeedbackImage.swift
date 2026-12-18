import CoreGraphics
import Darwin
import Foundation
import ImageIO
import ReticleCore

/// A temporary, display-only thumbnail. Review never substitutes a frame,
/// composite or clip when a crop is missing.
struct FeedbackImage: Sendable {
    let thumbnail: CGImage
    let width: Int
    let height: Int

    enum State {
        case loading
        case ready(FeedbackImage)
        case unavailable
    }

    /// Making a request is metadata-only. Selecting a row never opens a file.
    final class Request: Sendable {
        private let store: AnnotationStore
        private let session: AnnotationSession
        private let name: String
        let pin: Annotation

        init?(store: AnnotationStore, session: AnnotationSession, pin: Annotation) {
            guard !session.id.isEmpty, !pin.id.isEmpty, pin.sessionId == session.id,
                  pin.pinNumber > 0, pin.status != .dismissed, let path = pin.cropImagePath else { return nil }
            // Both the app and single-frame imports use the redaction stamp
            // for this pin's frame. Compare the entire path byte for byte,
            // then use only one known basename with openat.
            let mask = session.imageRedactions(for: pin.frameId)
            let names = [mask.filename("crop_\(session.id)_\(pin.id).png"),
                         mask.filename("\(session.id)-pin-\(pin.pinNumber).png")]
            guard let name = names.first(where: { path.utf8.elementsEqual((store.exportsDir + "/" + $0).utf8) }),
                  !name.utf8.contains(0), !name.utf8.contains(UInt8(ascii: "/")),
                  !name.utf8.contains(UInt8(ascii: "\\")) else { return nil }
            self.name = name
            self.store = store
            self.session = session
            self.pin = pin
        }

        private func isCurrent() async -> Bool {
            guard let snapshot = try? await store.readSnapshotForReview(), !Task.isCancelled,
                  let saved = snapshot.sessions.first(where: { $0.id == session.id }),
                  snapshot.sessions.lazy.filter({ $0.id == self.session.id }).count == 1,
                  saved.annotations.lazy.filter({
                      $0.id == self.pin.id || $0.pinNumber == self.pin.pinNumber || $0.cropImagePath == self.pin.cropImagePath
                  }).count == 1,
                  saved.rawFreezeImagePath != pin.cropImagePath, saved.compositeImagePath != pin.cropImagePath,
                  saved.frames?.contains(where: {
                      $0.rawImagePath == pin.cropImagePath || $0.compositeImagePath == pin.cropImagePath
                  }) != true else { return false }
            // Run Review's privacy pass before removing dismissed neighbors.
            let current = FeedbackReview.availableSessions(in: .init(sessions: [saved])).first
            guard current == session, session.annotations.contains(pin) else { return false }
            // A damaged record can identify a secure field without supplying
            // any rectangle to stamp. Its frame cannot be previewed safely.
            let frame = saved.frames?.first { $0.id == pin.frameId }
            for other in saved.annotations where other.quotedText == ReticleConstants.redactedSecureFieldValue ||
                other.targets.contains(where: \.isSecureField) {
                let owner = saved.frames?.first { $0.id == other.frameId }
                if let frame, let owner, frame.id != owner.id { continue }
                let window = owner?.windowBounds ?? saved.surface.windowBounds
                if ImageRenderer.secureFieldBounds(in: [other], windowBounds: window).isEmpty { return false }
            }
            return true
        }

        func load() async -> FeedbackImage? {
            // NSString's standardizingPath spells the system temporary roots
            // /tmp and /var. Use their real locations so no component of a
            // custom store path can silently follow a symlink.
            let root = store.homeDir
            guard root.hasPrefix("/"), !root.utf8.contains(0), !Task.isCancelled else { return nil }
            let path = root.hasPrefix("/var/") || root.hasPrefix("/tmp/") ? "/private" + root : root
            let home = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard home >= 0 else { return nil }
            defer { Darwin.close(home) }
            var directory = stat()
            guard Darwin.fstat(home, &directory) == 0, directory.st_uid == getuid(),
                  let storeVersion = Version(at: home, name: "store.json"), await isCurrent(),
                  !Task.isCancelled, storeVersion == Version(at: home, name: "store.json") else { return nil }

            let exports = Darwin.openat(home, "exports", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard exports >= 0 else { return nil }
            defer { Darwin.close(exports) }
            // Reticle publishes a crop before committing its store record.
            guard Darwin.fstat(exports, &directory) == 0, directory.st_uid == getuid(),
                  let version = Version(at: exports, name: name), version.size <= 32 * 1024 * 1024,
                  version.modified <= storeVersion.modified, version.changed <= storeVersion.changed else { return nil }

            let fd = Darwin.openat(exports, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            guard version == Version(fd: fd), !Task.isCancelled,
                  let data = try? file.read(upToCount: version.size), data.count == version.size,
                  !Task.isCancelled, let image = FeedbackImage(png: data), !Task.isCancelled,
                  version == Version(at: exports, name: name),
                  storeVersion == Version(at: home, name: "store.json") else { return nil }
            return image
        }
    }

    /// Detect replacements and in-place changes while reading or decoding.
    private struct Version: Equatable {
        private let device: dev_t
        private let inode: ino_t
        let size: Int
        let modified: Duration
        let changed: Duration

        init?(at directory: Int32, name: String) {
            var info = stat()
            guard Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            self.init(info)
        }

        init?(fd: Int32) {
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0 else { return nil }
            self.init(info)
        }

        private init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_nlink == 1, info.st_size > 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = Int(info.st_size)
            modified = .seconds(info.st_mtimespec.tv_sec) + .nanoseconds(info.st_mtimespec.tv_nsec)
            changed = .seconds(info.st_ctimespec.tv_sec) + .nanoseconds(info.st_ctimespec.tv_nsec)
        }
    }

    private init?(png data: Data) {
        // Reticle saves single-image PNGs. Ignore embedded previews and
        // force the bounded decode here, off the main actor.
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png", CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...16_384).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...16_384).contains(height),
              width * height <= 32_000_000 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_600,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              max(thumbnail.width, thumbnail.height) <= 1_600,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        self.thumbnail = thumbnail
        self.width = width
        self.height = height
    }
}
