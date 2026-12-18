import Darwin
import Foundation
import os

public enum SecurityFSError: Error, LocalizedError, Sendable, Equatable {
    case symlinkRejected(String)
    case notADirectory(String)
    case ownershipMismatch(String)
    case unconfinedPath(String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .symlinkRejected(let path):
            return "Refusing symlink at secure path: \(path)"
        case .notADirectory(let path):
            return "Expected a regular directory at: \(path)"
        case .ownershipMismatch(let path):
            return "Directory \(path) is owned by another user."
        case .unconfinedPath(let path):
            return "Path escapes allowed secure root: \(path)"
        case .ioFailed(let message):
            return message
        }
    }
}

public enum SecurityFS {
    private static let processLock = NSLock()
    private static let systemSymlinkParents: Set<String> = ["/tmp", "/var", "/etc"]

    private typealias BSDFlockFn = @convention(c) (Int32, Int32) -> Int32
    private static let bsdFlock: BSDFlockFn? = {
        // RTLD_DEFAULT on Darwin is (void *)-2; avoids Swift name shadowing by `struct flock`.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = Darwin.dlsym(rtldDefault, "flock") else {
            return nil
        }
        return unsafeBitCast(sym, to: BSDFlockFn.self)
    }()

    public static func resolveHomeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let raw = environment["HOME"] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return URL(fileURLWithPath: trimmed).standardized.path
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    public static func resolveReticleHome(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let raw = environment["RETICLE_HOME"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return standardizeExpandedPath(raw, environment: environment)
        }
        return URL(fileURLWithPath: resolveHomeDirectory(environment: environment))
            .appendingPathComponent("Library/Application Support/Reticle Dev")
            .path
    }

    public static func resolveExportsDir(
        home: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let base = home ?? resolveReticleHome(environment: environment)
        return (base as NSString).appendingPathComponent("exports")
    }

    public static func resolveClipDir(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let raw = environment["RETICLE_CLIP_DIR"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return standardizeExpandedPath(raw, environment: environment)
        }
        return ReticleConstants.defaultClipDir
    }

    /// Ensures `dir` exists as a real, user-owned directory with `0700` permissions.
    /// Uses `Darwin.lstat` on `dir` itself so symlinks at the target path are rejected
    /// while macOS system symlinks (`/tmp -> private/tmp`, `/var -> private/var`) continue to work.
    public static func ensureSecureDir(_ dir: String) throws {
        let cleanDir = standardizeExpandedPath(dir)
        guard !cleanDir.isEmpty else {
            throw SecurityFSError.ioFailed("Empty directory path")
        }

        var st = stat()
        if Darwin.lstat(cleanDir, &st) == 0 {
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw SecurityFSError.symlinkRejected(cleanDir)
            }
            guard fileType == S_IFDIR else {
                throw SecurityFSError.notADirectory(cleanDir)
            }
            guard st.st_uid == Darwin.getuid() else {
                throw SecurityFSError.ownershipMismatch(cleanDir)
            }
            // chmod also fires a directory attribute event when the mode is
            // unchanged. Reads must not wake other store observers.
            if st.st_mode & 0o7777 != 0o700 && Darwin.chmod(cleanDir, 0o700) != 0 {
                let err = errno
                throw SecurityFSError.ioFailed("chmod 0700 failed for \(cleanDir): \(String(cString: strerror(err)))")
            }
            return
        }

        let err = errno
        guard err == ENOENT else {
            throw SecurityFSError.ioFailed("Cannot inspect directory \(cleanDir): \(String(cString: strerror(err)))")
        }

        // Recursively secure missing non-system parent directories so intermediate created dirs also get 0700.
        let parent = (cleanDir as NSString).deletingLastPathComponent
        if !parent.isEmpty && parent != "/" && parent != cleanDir {
            var parentStat = stat()
            if Darwin.lstat(parent, &parentStat) != 0 && errno == ENOENT {
                try ensureSecureDir(parent)
            } else if Darwin.lstat(parent, &parentStat) == 0 {
                let parentType = parentStat.st_mode & S_IFMT
                if parentType == S_IFLNK && !systemSymlinkParents.contains(parent) {
                    // Reject user-created symlinks on immediate parent when creating inside them,
                    // while allowing system symlinks (/tmp, /var, /etc) and macOS user dir symlinks.
                    if let resolvedParent = realpathString(parent),
                       let parentCanonicalDir = realpathString((parent as NSString).deletingLastPathComponent),
                       resolvedParent != parent && !parentCanonicalDir.isEmpty {
                        // Allow only if parent is one of known system links; otherwise reject symlink parent.
                        throw SecurityFSError.symlinkRejected(parent)
                    }
                }
            }
        }

        if Darwin.mkdir(cleanDir, 0o700) != 0 {
            let mkdirErr = errno
            if mkdirErr != EEXIST {
                throw SecurityFSError.ioFailed("Failed to create directory \(cleanDir): \(String(cString: strerror(mkdirErr)))")
            }
        }

        // Re-verify after creation to guard against TOCTOU symlink swaps.
        var verifyStat = stat()
        guard Darwin.lstat(cleanDir, &verifyStat) == 0 else {
            let verifyErr = errno
            throw SecurityFSError.ioFailed("Created directory disappeared \(cleanDir): \(String(cString: strerror(verifyErr)))")
        }
        let verifiedType = verifyStat.st_mode & S_IFMT
        if verifiedType == S_IFLNK {
            throw SecurityFSError.symlinkRejected(cleanDir)
        }
        guard verifiedType == S_IFDIR else {
            throw SecurityFSError.notADirectory(cleanDir)
        }
        guard verifyStat.st_uid == Darwin.getuid() else {
            throw SecurityFSError.ownershipMismatch(cleanDir)
        }
        if verifyStat.st_mode & 0o7777 != 0o700 && Darwin.chmod(cleanDir, 0o700) != 0 {
            let err = errno
            throw SecurityFSError.ioFailed("chmod 0700 failed for \(cleanDir): \(String(cString: strerror(err)))")
        }
    }

    /// Resolves `realpath` of `path` (or deepest existing ancestor + relative remainder) and checks
    /// confinement within canonicalized `roots`. Rejects symlinks pointing outside allowed roots.
    public static func isConfined(path: String, toRoots roots: [String]) -> Bool {
        guard !path.isEmpty, !path.contains("\0"), !roots.isEmpty else {
            return false
        }
        let cleanPath = standardizeExpandedPath(path)

        // Reject if the target path itself is a symlink (including dangling symlinks).
        var st = stat()
        if Darwin.lstat(cleanPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            return false
        }

        guard let resolvedPath = canonicalizeResolvingExistingPrefix(cleanPath) else {
            return false
        }

        for rawRoot in roots {
            guard !rawRoot.isEmpty,
                  let resolvedRoot = canonicalizeResolvingExistingPrefix(standardizeExpandedPath(rawRoot)) else {
                continue
            }
            if resolvedRoot == "/" {
                return resolvedPath.hasPrefix("/")
            }
            if resolvedPath == resolvedRoot || resolvedPath.hasPrefix(resolvedRoot + "/") {
                return true
            }
        }
        return false
    }

    /// Verifies `path` is not a symlink via `lstat`. Returns `true` if missing (ENOENT) or regular file/dir.
    public static func ensureNotSymlink(_ path: String) throws {
        var st = stat()
        if Darwin.lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw SecurityFSError.symlinkRejected(path)
            }
        } else if errno != ENOENT {
            let err = errno
            throw SecurityFSError.ioFailed("Failed to inspect \(path): \(String(cString: strerror(err)))")
        }
    }

    public static func permissions(of path: String) throws -> mode_t {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            let err = errno
            throw SecurityFSError.ioFailed("stat failed for \(path): \(String(cString: strerror(err)))")
        }
        return st.st_mode & 0o777
    }

    /// Acquires an exclusive advisory `flock(LOCK_EX)` on `lockPath` (and in-process mutex) around `body`.
    public static func withLock<T>(lockPath: String, _ body: () throws -> T) throws -> T {
        try withLock(lockPath: lockPath, wait: .blocking, body)
    }

    enum LockError: Error { case busy }
    enum LockWait { case blocking, nonblocking, cancellable }
    private static let cancellationInterval: TimeInterval = 0.008

    static func withLock<T>(lockPath: String, wait: LockWait, _ body: () throws -> T) throws -> T {
        let cleanLock = standardizeExpandedPath(lockPath)
        let parent = (cleanLock as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            try ensureSecureDir(parent)
        }

        try ensureNotSymlink(cleanLock)

        let fd = Darwin.open(cleanLock, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw SecurityFSError.symlinkRejected(cleanLock)
            }
            throw SecurityFSError.ioFailed("Failed to open lock file \(cleanLock): \(String(cString: strerror(err)))")
        }
        defer { Darwin.close(fd) }
        var lockStat = stat()
        guard Darwin.fstat(fd, &lockStat) == 0, lockStat.st_mode & S_IFMT == S_IFREG,
              lockStat.st_mode & 0o7777 == 0o600 || Darwin.fchmod(fd, 0o600) == 0 else {
            throw SecurityFSError.ioFailed("Failed to secure lock file \(cleanLock)")
        }

        let operation = wait == .blocking ? LOCK_EX : LOCK_EX | LOCK_NB
        var unlockWithFlock = true
        while callFlock(fd, operation: operation) != 0 {
            let err = errno
            if err == EINTR {
                if wait == .cancellable { try Task.checkCancellation() }
                continue
            }
            guard wait != .blocking, err == EWOULDBLOCK || err == EAGAIN || (bsdFlock == nil && err == EACCES) else {
                throw SecurityFSError.ioFailed("flock failed for \(cleanLock): \(String(cString: strerror(err)))")
            }
            guard wait == .cancellable else { throw LockError.busy }
            if try waitForDescriptorLock(fd) {
                // Closing our private descriptor releases its OFD lock.
                unlockWithFlock = false
                break
            }
            // Filesystems without timed locks still support the original flock.
            Darwin.usleep(useconds_t(cancellationInterval * 1e6))
            try Task.checkCancellation()
        }
        defer {
            if unlockWithFlock { _ = callFlock(fd, operation: LOCK_UN) }
        }

        switch wait {
        case .blocking:
            processLock.lock()
        case .nonblocking:
            guard processLock.try() else { throw LockError.busy }
        case .cancellable:
            if !processLock.try() {
                repeat {
                    try Task.checkCancellation()
                } while !processLock.lock(before: Date(timeIntervalSinceNow: cancellationInterval))
            }
        }
        defer { processLock.unlock() }

        return try body()
    }

    // Rejoining the kernel queue on every cancellation check starves a
    // writer behind older clients using blocking flock. Only a contended
    // request uses this serial queue. It holds at most one extra descriptor.
    private static let lockWaiter = DispatchQueue(label: "dev.reticle.lock-waiter", qos: .userInitiated)

    private static func waitForDescriptorLock(_ fd: Int32) throws -> Bool {
        while true {
            try Task.checkCancellation()
            let status = OSAllocatedUnfairLock(initialState: Int32(0))
            let ready = DispatchSemaphore(value: 0)
            lockWaiter.async {
                defer { ready.signal() }
                // Duplicate only when this job starts. Cancellation uses the
                // same guard before closing fd, so a later job can never use
                // a descriptor number the caller has already returned.
                let duplicate = status.withLock { error -> Int32 in
                    guard error != ECANCELED else { return -1 }
                    let copy = Darwin.fcntl(fd, F_DUPFD_CLOEXEC, 0)
                    if copy < 0 { error = errno }
                    return copy
                }
                guard duplicate >= 0 else { return }
                defer { Darwin.close(duplicate) }
                // Both descriptors share the open file description. A
                // successful lock survives closing the duplicate until the
                // caller closes its own descriptor. If cancelled, this wait
                // can finish independently and never runs the mutation.
                var request = flocktimeout()
                request.fl.l_type = Int16(F_WRLCK)
                request.fl.l_whence = Int16(SEEK_SET)
                request.timeout.tv_nsec = 250_000_000 // Bound an abandoned wait.
                if Darwin.fcntl(duplicate, F_OFD_SETLKWTIMEOUT, &request) != 0 {
                    let err = errno
                    status.withLock { $0 = err }
                }
            }
            while ready.wait(timeout: .now() + cancellationInterval) == .timedOut {
                if Task.isCancelled {
                    status.withLock { $0 = ECANCELED }
                    throw CancellationError()
                }
            }
            try Task.checkCancellation()
            let err = status.withLock { $0 }
            switch err {
            case 0: return true
            case EINTR, ETIMEDOUT: continue
            case EINVAL, ENOTSUP, EOPNOTSUPP, ENOSYS, ENOTTY, EMFILE, ENFILE: return false
            default:
                throw SecurityFSError.ioFailed("File lock failed: \(String(cString: strerror(err)))")
            }
        }
    }

    private static func callFlock(_ fd: Int32, operation: Int32) -> Int32 {
        if let bsdFlock {
            return bsdFlock(fd, operation)
        }
        var lockStruct = flock()
        lockStruct.l_type = (operation == LOCK_UN) ? Int16(F_UNLCK) : Int16(F_WRLCK)
        lockStruct.l_whence = Int16(SEEK_SET)
        return Darwin.fcntl(fd, operation & LOCK_NB != 0 ? F_SETLK : F_SETLKW, &lockStruct)
    }

    /// Atomically writes `data` to `targetPath` via a sibling `0600` temp file + `rename` + `chmod`.
    public static func atomicWrite(_ data: Data, to targetPath: String, mode: mode_t = 0o600) throws {
        let cleanTarget = standardizeExpandedPath(targetPath)
        let parent = (cleanTarget as NSString).deletingLastPathComponent
        let tmpPath = (parent as NSString).appendingPathComponent(".\(UUID().uuidString).tmp")

        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard fd >= 0 else {
            let err = errno
            throw SecurityFSError.ioFailed("Failed to create temp file \(tmpPath): \(String(cString: strerror(err)))")
        }

        var writeSucceeded = false
        defer {
            Darwin.close(fd)
            if !writeSucceeded {
                _ = Darwin.unlink(tmpPath)
            }
        }

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    throw SecurityFSError.ioFailed("Failed writing \(tmpPath): \(String(cString: strerror(err)))")
                }
                offset += written
            }
        }

        _ = Darwin.fchmod(fd, mode)
        _ = Darwin.fsync(fd)

        if Darwin.rename(tmpPath, cleanTarget) != 0 {
            let err = errno
            throw SecurityFSError.ioFailed("Failed to rename \(tmpPath) to \(cleanTarget): \(String(cString: strerror(err)))")
        }
        writeSucceeded = true
        _ = Darwin.chmod(cleanTarget, mode)
    }

    public static func realpathString(_ path: String) -> String? {
        guard let cStr = Darwin.realpath(path, nil) else {
            return nil
        }
        defer { Darwin.free(cStr) }
        return String(cString: cStr)
    }

    public static func canonicalizeResolvingExistingPrefix(_ path: String) -> String? {
        if let direct = realpathString(path) {
            return direct
        }
        var remainder: [String] = []
        var cursor = (path as NSString).standardizingPath
        while !cursor.isEmpty && cursor != "/" {
            let name = (cursor as NSString).lastPathComponent
            let parent = (cursor as NSString).deletingLastPathComponent
            remainder.append(name)
            if let resolvedParent = realpathString(parent) {
                var combined = resolvedParent
                for part in remainder.reversed() {
                    if part == "." || part.isEmpty { continue }
                    if part == ".." {
                        combined = (combined as NSString).deletingLastPathComponent
                    } else {
                        combined = (combined as NSString).appendingPathComponent(part)
                    }
                }
                return (combined as NSString).standardizingPath
            }
            if parent == cursor { break }
            cursor = parent
        }
        return nil
    }

    public static func standardizeExpandedPath(
        _ path: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded: String
        if trimmed == "~" {
            expanded = resolveHomeDirectory(environment: environment)
        } else if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            expanded = (resolveHomeDirectory(environment: environment) as NSString).appendingPathComponent(suffix)
        } else {
            expanded = (trimmed as NSString).expandingTildeInPath
        }
        return (expanded as NSString).standardizingPath
    }
}
