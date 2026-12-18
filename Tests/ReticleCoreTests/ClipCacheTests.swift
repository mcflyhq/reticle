import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import ReticleCore

final class ClipCacheTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("reticle-clips-\(UUID())")
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private var cache: ClipCache!

    override func setUpWithError() throws {
        try super.setUpWithError()
        cache = ClipCache(cacheDir: root.appendingPathComponent("clips").path, ttlSeconds: 60, environment: [:])
        try SecurityFS.ensureSecureDir(cache.cacheDir)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func png() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(ImageRenderer.encodePNG(try XCTUnwrap(context.makeImage())))
    }

    private func write(_ entries: [ClipEntry], nextID: Int) throws {
        let manifest = ClipManifest(nextId: nextID, entries: entries)
        try SecurityFS.atomicWrite(JSONEncoder().encode(manifest), to: cache.manifestPath)
    }

    private func read() throws -> ClipManifest {
        try JSONDecoder().decode(ClipManifest.self, from: Data(contentsOf: URL(fileURLWithPath: cache.manifestPath)))
    }

    func testSingleLookupRetiresExpiredClipsBeyondFirstThousandAndChecksOnlyRequestedLiveFile() throws {
        let bytes = try png()
        let first = try cache.registerPNGData(bytes, now: now.addingTimeInterval(-60))
        var entries = [first]
        for id in 2...1000 {
            var entry = first
            entry.id = id
            entry.path = cache.cacheDir + "/missing-\(id).png"
            entries.append(entry)
        }
        var expired = first
        expired.id = 1001
        expired.path = cache.cacheDir + "/expired.png"
        expired.createdAt -= 0.01
        try bytes.write(to: URL(fileURLWithPath: expired.path))
        entries.append(expired)
        var invalid = first
        invalid.id = 1002
        invalid.path = root.appendingPathComponent("outside.png").path
        try bytes.write(to: URL(fileURLWithPath: invalid.path))
        entries.append(invalid)
        try write(entries, nextID: 1003)

        XCTAssertEqual(try cache.resolve(id: first.id, now: now), first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        // The Python resolver reads this file independently, without checking the TTL.
        let index = try read()
        XCTAssertFalse(index.entries.contains { $0.id == expired.id })
        XCTAssertTrue(index.entries.contains { $0.id == 2 })
        XCTAssertNil(try cache.resolve(id: invalid.id, now: now))
        XCTAssertEqual(try cache.list(now: now), [first])
        XCTAssertEqual(try cache.registerPNGData(bytes, now: now).id, first.id)
        XCTAssertEqual(try cache.registerPNGData(bytes, now: now.addingTimeInterval(1)).id, 1003)
        XCTAssertTrue(FileManager.default.fileExists(atPath: invalid.path))
    }

    func testManifestPathsCannotEscapeOrRemoveMetadataDirectoriesAndLinks() throws {
        let bytes = try png()
        let template = try cache.registerPNGData(bytes, now: now)
        let dir = cache.cacheDir
        let sibling = dir + "-sibling"
        try SecurityFS.ensureSecureDir(sibling)
        let outside = sibling + "/outside.png"
        try bytes.write(to: URL(fileURLWithPath: outside))
        let folder = dir + "/folder.png"
        try SecurityFS.ensureSecureDir(folder)
        let child = folder + "/keep.txt"
        let seen = dir + "/seen.json"
        for path in [child, seen] { try Data("keep".utf8).write(to: URL(fileURLWithPath: path)) }
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: dir + "/link.png", withDestinationPath: outside)
        try fm.createSymbolicLink(atPath: dir + "/nested", withDestinationPath: sibling)
        let linked = sibling + "/linked.png"
        try bytes.write(to: URL(fileURLWithPath: linked))
        try fm.linkItem(atPath: linked, toPath: dir + "/hard.png")
        XCTAssertEqual(Darwin.mkfifo(dir + "/pipe.png", 0o600), 0)
        let paths = [
            dir, folder, seen, cache.manifestPath, cache.lockPath, outside, dir + "/../clips-sibling/outside.png",
            dir + "/" + outside, dir + "/nested/outside.png", dir + "/link.png", dir + "/hard.png",
            dir + "/pipe.png", template.path + "\0.png", dir + "/missing.png",
        ]
        let entries = paths.enumerated().map { offset, path in
            var entry = template
            entry.id = offset + 1
            entry.path = path
            return entry
        }
        let next = entries.count + 1
        try write(entries, nextID: next)
        XCTAssertTrue(try cache.list(now: now).isEmpty)
        try write(entries, nextID: next)
        XCTAssertEqual(try cache.registerPNGData(bytes, now: now).id, next)
        try write(entries, nextID: next)
        XCTAssertTrue(try cache.list(now: now.addingTimeInterval(61)).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: template.path))
        try write(entries, nextID: next)
        try cache.clear()
        XCTAssertFalse(fm.fileExists(atPath: template.path))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: outside)), bytes)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dir + "/link.png"), outside)
        for path in [seen, child, dir + "/hard.png", dir + "/pipe.png", cache.lockPath] {
            XCTAssertTrue(fm.fileExists(atPath: path), path)
        }
    }

    func testLegacyNestedClipResolvesThroughCanonicalAndShortSystemPaths() throws {
        var clip = try cache.registerPNGData(png(), now: now)
        let nested = cache.cacheDir + "/older clips"
        try SecurityFS.ensureSecureDir(nested)
        let path = nested + "/résumé.PNG"
        try FileManager.default.moveItem(atPath: clip.path, toPath: path)
        let canonical = try XCTUnwrap(SecurityFS.realpathString(path))
        clip.path = canonical
        try write([clip], nextID: 2)
        XCTAssertEqual(try cache.resolve(id: 1, now: now), clip)
        if canonical.hasPrefix("/private/var/") || canonical.hasPrefix("/private/tmp/") {
            clip.path = String(canonical.dropFirst("/private".count))
            try write([clip], nextID: 2)
            XCTAssertEqual(try cache.list(now: now), [clip])
        }
        try cache.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested))
    }

    func testRepeatedReadsObserveOtherWritersAndRecheckFiles() throws {
        let bytes = try png()
        let first = try cache.registerPNGData(bytes, now: now)
        let other = ClipCache(cacheDir: cache.cacheDir, ttlSeconds: 60, environment: [:])
        XCTAssertEqual(try other.resolve(id: first.id, now: now), first)
        let second = try other.registerPNGData(bytes, dedupe: false, now: now)
        XCTAssertEqual(try cache.resolve(id: second.id, now: now), second)
        try Data("truncated".utf8).write(to: URL(fileURLWithPath: first.path))
        XCTAssertEqual(try cache.registerPNGData(bytes, now: now), second)
        XCTAssertNil(try other.resolve(id: first.id, now: now))
        try FileManager.default.removeItem(atPath: second.path)
        XCTAssertNil(try cache.resolve(id: second.id, now: now))
        let third = try other.registerPNGData(bytes, now: now)
        XCTAssertEqual(third.id, 3)
        XCTAssertEqual(try cache.resolve(id: third.id, now: now), third)
        try other.clear()
        XCTAssertNil(try cache.resolve(id: third.id, now: now))
    }

    func testClearDoesNotRecycleTokensInAnExistingPrompt() throws {
        let bytes = try png()
        let first = try cache.registerPNGData(bytes, now: now)
        let reader = ClipCache(cacheDir: cache.cacheDir, ttlSeconds: 60, environment: [:])
        XCTAssertEqual(try reader.resolve(id: first.id, now: now), first)
        try cache.clear()
        try reader.clear()
        let next = try reader.registerPNGData(bytes, now: now)
        XCTAssertGreaterThan(next.id, first.id)
        XCTAssertNotEqual(next.path, first.path)
        XCTAssertNil(try cache.resolve(id: first.id, now: now))
    }

    func testDedupeRejectsSameLengthReplacementAndReusesRemainingValidCopy() throws {
        let bytes = try png()
        let first = try cache.registerPNGData(bytes, now: now)
        let second = try cache.registerPNGData(bytes, dedupe: false, now: now)
        var changed = bytes
        changed[changed.count / 2] ^= 1
        try changed.write(to: URL(fileURLWithPath: first.path), options: .atomic)
        let source = root.appendingPathComponent("saved.png")
        try bytes.write(to: source)
        XCTAssertEqual(try cache.registerFile(atPath: source.path, now: now), second)
        XCTAssertNil(try cache.resolve(id: first.id, now: now))
        XCTAssertEqual(try cache.list(now: now), [second])
    }

    func testDamagedIndexCannotAssignAnExistingTokenToANewImage() throws {
        let bytes = try png()
        let clip = try cache.registerPNGData(bytes, now: now)
        let url = URL(fileURLWithPath: cache.manifestPath)
        let invalid = [
            Data("{".utf8), Data(),
            try JSONEncoder().encode(ClipManifest(nextId: 1, entries: [clip])),
            try JSONEncoder().encode(ClipManifest(nextId: 2, entries: [clip, clip])),
        ]
        for data in invalid {
            try data.write(to: url)
            XCTAssertThrowsError(try cache.registerPNGData(bytes, dedupe: false, now: now))
            XCTAssertEqual(try Data(contentsOf: url), data)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: clip.path)), bytes)
        }
        try cache.clear()
        XCTAssertEqual(try read(), ClipManifest())
        XCTAssertFalse(FileManager.default.fileExists(atPath: clip.path))
    }

    func testSameLengthIndexRewriteAndLaterExpiryOfDuplicatePathCannotReturnStaleData() throws {
        var clip = try cache.registerPNGData(png(), now: now)
        try write([clip], nextID: 2)
        XCTAssertEqual(try cache.resolve(id: 1, now: now), clip)
        let url = URL(fileURLWithPath: cache.manifestPath)
        let before = try Data(contentsOf: url)
        let changed = String(decoding: before, as: UTF8.self).replacingOccurrences(of: "\"width\":12", with: "\"width\":13")
        XCTAssertEqual(before.count, changed.utf8.count)
        try Data(changed.utf8).write(to: url)
        clip.width = 13
        XCTAssertEqual(try cache.resolve(id: 1, now: now), clip)
        var retired = clip
        retired.id = 2
        retired.createdAt -= 61
        try write([clip, retired], nextID: 3)
        XCTAssertNil(try cache.resolve(id: 1, now: now))
    }

    func testRejectsSymlinkedOversizedAndExhaustedManifests() throws {
        let path = cache.manifestPath
        let outside = root.appendingPathComponent("outside.json")
        try Data("{}".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: outside.path)
        XCTAssertThrowsError(try cache.list(now: now))
        try FileManager.default.removeItem(atPath: path)
        try write([], nextID: .max)
        XCTAssertThrowsError(try cache.registerPNGData(png(), now: now))
        XCTAssertEqual(try read().nextId, .max)
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.truncate(atOffset: 64 * 1024 * 1024)
        try file.close()
        XCTAssertThrowsError(try cache.list(now: now))
    }
}
