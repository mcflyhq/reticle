import AppKit
import CoreGraphics
import Darwin
import Foundation
import ReticleCore
import ReticleInspect

private let reticleVersion = "0.1.10"

// MARK: - CLI Runner

enum ReticleCLIRunner {
    static func run(arguments: [String]) async -> Int32 {
        guard let subcommand = arguments.first else {
            printHelp()
            return 1
        }
        var rest = Array(arguments.dropFirst())

        let help = rest.contains("-h") || rest.contains("--help") || (subcommand == "clip" && rest == ["help"])
        if help {
            // Drop other arguments before dispatch so mixed commands such as
            // 'clip clear --help' can only ever display usage.
            rest = ["--help"]
        }

        switch subcommand {
        case "help" where !rest.isEmpty:
            guard rest.count == 1, rest[0] != "help" else {
                return failCLI("Usage: reticle help COMMAND")
            }
            return await run(arguments: [rest[0], "--help"])
        case "-h", "--help", "help":
            printHelp()
            return 0
        case "-v", "--version", "version":
            print("reticle \(reticleVersion)")
            return 0
        case "annotate":
            return await runAnnotate(args: rest)
        case "capture":
            return await runCapture(args: rest)
        case "export":
            return runExport(args: rest)
        case "sessions":
            return runSessions(args: rest)
        case "status":
            return await runStatusOrDoctor(args: rest, isDoctor: false)
        case "doctor":
            return await runStatusOrDoctor(args: rest, isDoctor: true)
        case "clip":
            return runClip(args: rest)
        case "setup-mcp":
            return runSetupMCP(args: rest)
        default:
            writeStderr("reticle: unknown command '\(subcommand)'. Run 'reticle --help' for usage.\n")
            return 1
        }
    }

    // MARK: - Help

    static func printHelp() {
        print("""
        Reticle \(reticleVersion)   Pin a note on a Mac app or screenshot.

        Get started
          reticle annotate          Click a target, type a note, press Return.
          reticle export --copy     Copy the latest notes and image if available.

        Already have a screenshot?
          reticle annotate --image checkout.png --at 146,76 --comment "Align the price"
          reticle export            Print the latest session as Markdown.

        Preview the Codex connection without changing your configuration
          reticle setup-mcp --client codex --dry-run

        Commands
          annotate     Open the overlay or save a pin from the terminal.
          capture      Inspect a point on screen and save a snapshot.
          sessions     List session IDs and pin counts.
          export       Print or copy a session with image references.
          clip         Save, copy and resolve temporary image references.
          setup-mcp    Connect a coding agent to local sessions.
          status       Show session counts, permissions and configuration.
          doctor       Diagnose setup and suggest the next step.

        Use reticle COMMAND --help for examples, or reticle --version for the build.
        """)
    }

    private static func printAnnotateHelp() {
        print("""
        Save a note on a target. Use --json for the session or overlay launch result.

        Overlay
          reticle annotate [--app NAME] [--freeze | --no-freeze] [--verbosity LEVEL]
          Click a target, type a note and press Return. Escape closes the overlay.
          Starts frozen when possible. Use --no-freeze for a live screen.

        Screenshot
          reticle annotate --image FILE --comment TEXT [--at X,Y]
          reticle annotate --image checkout.png --at 146,76 --comment "Align the price"
          Use a PNG or JPEG up to 50 MiB and 64 megapixels. Coordinates start at
          pixel 0,0 in the top left. Omit --at to mark the whole image.
          Saves a local copy without accessing the screen or clipboard.

        Live capture without the overlay
          reticle annotate --headless [--app NAME] [--at X,Y] [--comment TEXT]
          reticle annotate --headless --app Safari --comment "Check the heading"
          X,Y are global screen points. Omit --at to inspect the center of the
          window or display. Omit --comment to save a session without a pin.

        LEVEL is compact, standard (default), detailed or forensic.
        Run reticle export to print the latest session as Markdown.
        """)
    }

    // MARK: - annotate

    static func runAnnotate(args: [String]) async -> Int32 {
        var appName: String? = nil
        var freeze = true
        var verbosity: OutputVerbosity = .standard
        var headless = false
        var atPoint: CGPoint? = nil
        var comment: String? = nil
        var imagePath: String?
        var jsonOutput = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--app":
                guard let value = optionValue(args, at: i) else {
                    return failCLI("Missing value for --app")
                }
                appName = value
                i += 2
            case "--freeze":
                freeze = true
                i += 1
            case "--no-freeze":
                freeze = false
                i += 1
            case "--verbosity":
                guard i + 1 < args.count, let parsed = OutputVerbosity(rawValue: args[i + 1]) else {
                    return failCLI("Invalid --verbosity (expected compact, standard, detailed, or forensic)")
                }
                verbosity = parsed
                i += 2
            case "--image":
                guard let value = optionValue(args, at: i) else {
                    return failCLI("Missing path for --image. Use a PNG or JPEG file.")
                }
                imagePath = value
                i += 2
            case "--headless":
                headless = true
                i += 1
            case "--at":
                guard i + 1 < args.count, let pt = parseCGPointArg(args[i + 1]) else {
                    return failCLI("Invalid --at value (expected X,Y coordinates, e.g. 450,320)")
                }
                atPoint = pt
                i += 2
            case "--comment":
                guard let value = optionValue(args, at: i) else {
                    return failCLI("Missing value for --comment")
                }
                comment = value
                i += 2
            case "--json":
                jsonOutput = true
                i += 1
            case "-h", "--help":
                printAnnotateHelp()
                return 0
            default:
                return failCLI("Unknown option for annotate: \(arg)")
            }
        }

        if let imagePath {
            guard let comment else {
                return failCLI("Add a note with --comment TEXT. Run 'reticle annotate --help' for examples.")
            }
            guard appName == nil, freeze else {
                return failCLI("--image cannot be combined with --app or --no-freeze.")
            }
            return annotateImage(path: imagePath, at: atPoint, comment: comment, jsonOutput: jsonOutput)
        }

        if headless {
            let capture = await TargetPipeline().captureHeadless(targetAppName: appName, at: atPoint, enableCDP: false)
            let surface = capture.selection.surface
            var session = AnnotationSession(
                title: AnnotationSession.deriveTitle(from: surface),
                surface: surface,
                imageOriginPoints: PointF(cgPoint: capture.bootstrap.imageOriginPoints),
                frozen: freeze
            )
            if let comment {
                let bounds = capture.selection.element?.screenRect ?? surface.windowBounds ?? capture.bootstrap.displayBounds
                let targets = capture.selection.element.map { [$0] } ?? []
                session.annotations.append(Annotation(
                    pinNumber: 1,
                    sessionId: session.id,
                    kind: targets.isEmpty ? .region : .element,
                    comment: comment,
                    quotedText: capture.selection.selectedText,
                    bounds: bounds,
                    targets: targets
                ))
            }
            return saveHeadlessSession(
                session,
                image: capture.bootstrap.frozenImage?.cgImage,
                webAreaFrame: capture.selection.webAreaFrame,
                secureBounds: capture.bootstrap.secureFieldBounds(including: capture.selection),
                jsonOutput: jsonOutput
            )
        }

        if comment != nil || atPoint != nil {
            return failCLI("Use --headless for a live target or --image FILE for a screenshot with --comment or --at.")
        }

        var components = URLComponents()
        components.scheme = "reticle-dev"
        components.host = "annotate"
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "freeze", value: freeze ? "1" : "0"),
            URLQueryItem(name: "verbosity", value: verbosity.rawValue),
        ]
        if let appName, !appName.isEmpty {
            queryItems.append(URLQueryItem(name: "app", value: appName))
        }
        components.queryItems = queryItems

        guard let url = components.url else {
            return failCLI("Failed to construct the Reticle annotation URL")
        }

        let opened = await MainActor.run {
            NSWorkspace.shared.open(url)
        }
        if opened {
            if jsonOutput {
                print("{\"opened\":true,\"url\":\"\(url.absoluteString)\"}")
            }
            return 0
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [url.absoluteString]
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                if jsonOutput {
                    print("{\"opened\":true,\"url\":\"\(url.absoluteString)\"}")
                }
                return 0
            }
        } catch {
            // Fall through to diagnostic
        }

        return failCLI("Could not open \(url.absoluteString). Ensure Reticle Dev.app is installed or pass --headless.")
    }

    private static func annotateImage(path: String, at point: CGPoint?, comment: String, jsonOutput: Bool) -> Int32 {
        do {
            let screenshot = try ScreenshotImport(url: URL(fileURLWithPath: SecurityFS.standardizeExpandedPath(path)))
            let image = screenshot.image
            let viewport = RectF(x: 0, y: 0, width: Double(image.width), height: Double(image.height))
            let bounds: RectF
            if let point {
                guard point.x.rounded() == point.x, point.y.rounded() == point.y,
                      viewport.cgRect.contains(point) else {
                    return failCLI("Invalid --at for \(screenshot.filename). Use whole pixels X=0…\(image.width - 1), Y=0…\(image.height - 1) from the top left.")
                }
                bounds = RectF(x: point.x, y: point.y, width: 1, height: 1)
            } else {
                bounds = viewport
            }
            let created = try screenshot.save(notes: [(bounds, comment)], to: AnnotationStore())
            return reportSavedSession(created, importedScreenshot: true, jsonOutput: jsonOutput)
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    private static func saveHeadlessSession(
        _ draft: AnnotationSession,
        image: CGImage?,
        webAreaFrame: RectF? = nil,
        secureBounds: [RectF] = [],
        jsonOutput: Bool
    ) -> Int32 {
        var session = draft
        let store = AnnotationStore()
        let images = store.prepareExportImages(for: session.id)
        do {
            if let image {
                session.prepareImagePrivacy(additionalBounds: secureBounds)
                let masks = session.imageRedactions(for: nil)
                let scale = max(1, session.surface.displayScale)
                let origin = session.imageOriginPoints?.cgPoint ?? .zero
                guard let raw = ImageRenderer.encodePNG(
                    image, redactionBounds: masks.bounds, displayScale: scale, imageOriginPoints: origin
                ) else { throw ClipCacheError.encodingFailed }
                session.rawFreezeImagePath = try images.stage(raw, filename: masks.filename("\(session.id)-raw.png"))
                if let pin = session.annotations.first {
                    let imageBounds = RectF(
                        x: origin.x, y: origin.y,
                        width: Double(image.width) / scale, height: Double(image.height) / scale
                    )
                    let cropBounds = ImageRenderer.resolveCompositeCropBounds(
                        imageBoundsPoints: imageBounds,
                        windowBounds: session.surface.windowBounds,
                        webAreaFrame: webAreaFrame,
                        annotations: session.annotations
                    )
                    if let crop = ImageRenderer.renderCrop(
                        freezeImage: image, annotation: pin, padding: 56,
                        displayScale: scale, imageOriginPoints: origin,
                        windowBounds: session.surface.windowBounds, redactionBounds: masks.bounds
                    ) {
                        session.annotations[0].cropImagePath = try images.stage(
                            crop, filename: masks.filename("\(session.id)-pin-1.png")
                        )
                    }
                    if let composite = ImageRenderer.renderComposite(
                        freezeImage: image, session: session,
                        displayScale: scale, imageOriginPoints: origin, cropBounds: cropBounds,
                        redactionBounds: masks.bounds
                    ) {
                        session.compositeImagePath = try images.stage(
                            composite, filename: masks.filename("\(session.id)-composite.png")
                        )
                    }
                }
            }

            let created = try store.createSession(session, images: images)
            return reportSavedSession(created, importedScreenshot: false, jsonOutput: jsonOutput)
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    private static func reportSavedSession(
        _ created: AnnotationSession, importedScreenshot: Bool, jsonOutput: Bool
    ) -> Int32 {
        if jsonOutput {
            do {
                try printEncodedJSON(created)
            } catch {
                return failCLI("Saved session \(created.id), but could not write JSON: \(error.localizedDescription)")
            }
        } else {
            print("Saved \(created.annotations.isEmpty ? "session" : "pin #1") on \(created.title)")
            if importedScreenshot, let path = created.rawFreezeImagePath {
                print("Original unchanged. Reticle saved a local PNG copy at")
                print("  \(displayPath(path))")
            }
            print("  reticle export --session \(created.id)")
        }
        return 0
    }

    // MARK: - capture

    static func runCapture(args: [String]) async -> Int32 {
        var appName: String? = nil
        var atPoint: CGPoint? = nil
        var outPath: String? = nil
        var jsonOutput = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--app":
                guard let value = optionValue(args, at: i) else {
                    return failCLI("Missing value for --app")
                }
                appName = value
                i += 2
            case "--at":
                guard i + 1 < args.count, let pt = parseCGPointArg(args[i + 1]) else {
                    return failCLI("Invalid --at value (expected X,Y coordinates, e.g. 450,320)")
                }
                atPoint = pt
                i += 2
            case "--out":
                guard let value = optionValue(args, at: i) else {
                    return failCLI("Missing value for --out")
                }
                outPath = value
                i += 2
            case "--json":
                jsonOutput = true
                i += 1
            case "-h", "--help":
                print("""
                reticle capture [--app NAME] [--at X,Y] [--out PATH] [--json]

                Inspect a point and save an available image to the clip cache.
                Use --out to require a PNG at a specific path. X,Y are screen points.
                If omitted, Reticle inspects the center of the window or display.

                  reticle capture --app Safari --at 450,320 --out page.png
                  reticle capture --json

                Missing an image or element? Run reticle doctor to check permissions.
                """)
                return 0
            default:
                return failCLI("Unknown option for capture: \(arg)")
            }
        }

        let pipeline = TargetPipeline()
        let result = await pipeline.captureHeadless(targetAppName: appName, at: atPoint, enableCDP: true)

        var savedImagePath: String? = nil
        var width: Int? = nil
        var height: Int? = nil

        if let frozen = result.bootstrap.frozenImage {
            width = frozen.width
            height = frozen.height
            let masks = result.bootstrap.secureFieldBounds(including: result.selection)
            func encodeCapture() -> Data? {
                ImageRenderer.encodePNG(
                    frozen.cgImage, redactionBounds: masks, displayScale: result.bootstrap.displayScale,
                    imageOriginPoints: result.bootstrap.imageOriginPoints
                )
            }
            if let outPath {
                guard let pngData = encodeCapture() else {
                    return failCLI("Cannot encode the captured image as PNG.")
                }
                let cleanOut = SecurityFS.standardizeExpandedPath(outPath)
                let parentDir = (cleanOut as NSString).deletingLastPathComponent
                do {
                    try SecurityFS.ensureNotSymlink(cleanOut)
                    if !parentDir.isEmpty && !FileManager.default.fileExists(atPath: parentDir) {
                        try FileManager.default.createDirectory(
                            atPath: parentDir,
                            withIntermediateDirectories: true,
                            attributes: [.posixPermissions: 0o700]
                        )
                    }
                    try SecurityFS.atomicWrite(pngData, to: cleanOut, mode: 0o600)
                    savedImagePath = cleanOut
                } catch {
                    return failCLI("Failed to write capture to \(cleanOut): \(error.localizedDescription)")
                }
            } else {
                do {
                    let cache = ClipCache()
                    let clip: ClipEntry
                    if masks.isEmpty {
                        clip = try cache.save(cgImage: frozen.cgImage)
                    } else {
                        guard let png = encodeCapture() else { throw ClipCacheError.encodingFailed }
                        clip = try cache.registerPNGData(png)
                    }
                    savedImagePath = clip.path
                } catch {
                    writeStderr("reticle: warning: failed to cache capture image: \(error.localizedDescription)\n")
                }
            }
        } else if outPath != nil {
            let msg = result.bootstrap.captureError?.localizedDescription ?? "No image captured"
            return failCLI("Capture failed: \(msg)")
        }

        if jsonOutput {
            let payload = CaptureJSONPayload(
                surface: result.selection.surface,
                element: result.selection.element,
                selectedText: result.selection.selectedText,
                imagePath: savedImagePath,
                width: width,
                height: height,
                permissions: result.bootstrap.permissions,
                captureError: result.bootstrap.captureError?.localizedDescription,
                activationDurationMs: result.bootstrap.activationDurationMs
            )
            do {
                try printEncodedJSON(payload)
            } catch {
                return failCLI(error.localizedDescription)
            }
        } else {
            let surface = result.selection.surface
            print("Surface: \(surface.appName) (\(surface.surfaceKind.rawValue))")
            if let title = surface.windowTitle {
                print("Window: \(title)")
            }
            if let url = surface.web?.url {
                print("URL: \(url)")
            }
            if let savedImagePath, let width, let height {
                print("Image: \(savedImagePath) (\(width)x\(height))")
            } else if let err = result.bootstrap.captureError {
                print("Image: unavailable (\(err.localizedDescription))")
            }
            if let el = result.selection.element {
                print("Element: \(el.role ?? "element") \(el.title ?? el.label ?? el.identifier ?? "")")
            }
        }

        return 0
    }

    // MARK: - export

    static func runExport(args: [String]) -> Int32 {
        var sessionId: String? = nil
        var verbosity: OutputVerbosity = .standard
        var mode: AssetReferenceMode = .path
        var rerender = false
        var copyToPasteboard = false
        var pasteboardName: String?
        var jsonOutput = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--session":
                guard let value = optionValue(args, at: i) else {
                    return failCLI("Missing value for --session")
                }
                sessionId = value
                i += 2
            case "--verbosity":
                guard i + 1 < args.count, let parsed = OutputVerbosity(rawValue: args[i + 1]) else {
                    return failCLI("Invalid --verbosity (expected compact, standard, detailed, or forensic)")
                }
                verbosity = parsed
                i += 2
            case "--mode":
                guard i + 1 < args.count, let parsed = AssetReferenceMode(rawValue: args[i + 1]) else {
                    return failCLI("Invalid --mode (expected path or token)")
                }
                mode = parsed
                i += 2
            case "--rerender":
                rerender = true
                i += 1
            case "--copy":
                copyToPasteboard = true
                i += 1
            case "--pasteboard":
                guard let name = optionValue(args, at: i) else {
                    return failCLI("Missing name for --pasteboard")
                }
                pasteboardName = name
                i += 2
            case "--json":
                jsonOutput = true
                i += 1
            case "-h", "--help":
                print("""
                reticle export [--session ID] [--verbosity LEVEL] [--mode FORMAT]
                               [--rerender] [--copy [--pasteboard NAME]] [--json]

                Print the most recently updated session as Markdown.
                  --session ID        Pick a session from reticle sessions --all.
                  --verbosity LEVEL   compact, standard (default), detailed or forensic
                  --mode FORMAT       path (default) for @files or token for [reticle#…]
                  --rerender          Rebuild crops and composites from saved images.
                  --copy              Also copy Markdown and an available PNG.
                  --pasteboard NAME   Copy to a named pasteboard.
                  --json              Include session data alongside the Markdown.

                  reticle export --copy
                  reticle export --verbosity compact --mode token
                """)
                return 0
            default:
                return failCLI("Unknown option for export: \(arg)")
            }
        }

        if pasteboardName != nil && !copyToPasteboard {
            return failCLI("--pasteboard requires --copy. Run 'reticle export --help'.")
        }

        let store = AnnotationStore()
        do {
            var session: AnnotationSession
            if let sessionId {
                guard let found = try store.getSession(id: sessionId) else {
                    return failCLI("Session '\(sessionId)' not found. Run 'reticle sessions --all' to find an ID.")
                }
                session = found
            } else {
                let sessions = try store.listSessions(includeResolved: true)
                guard let latest = sessions.max(by: { $0.updatedAt < $1.updatedAt }) else {
                    return failCLI("No sessions to export. Run 'reticle annotate' to save your first pin.")
                }
                session = latest
            }

            let allowedRoots = [store.exportsDir, store.homeDir]
            let images = store.prepareExportImages(for: session.id)
            var modifiedSession = try renderAssets(
                for: &session, images: images, allowedRoots: allowedRoots, rerender: rerender
            )

            // Register confined clips if token mode, copying, or whitespace paths need space-free clip refs
            var clipLookup: [Int: ClipEntry] = [:]
            var compositeClip: ClipEntry? = nil
            var frameClips: [String: ClipEntry] = [:]
            func hasWhitespace(_ path: String?) -> Bool {
                path?.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
            }
            let hasWhitespacePath = hasWhitespace(session.compositeImagePath) ||
                session.annotations.contains { hasWhitespace($0.cropImagePath) } ||
                (session.frames ?? []).contains { hasWhitespace($0.compositeImagePath) }

            let needsClips = mode == .token || copyToPasteboard || hasWhitespacePath
            if needsClips {
                let cache = ClipCache()
                // The primary composite is also one of the frame composites.
                // Register each path once, even if several pins share an asset.
                var registered: [String: ClipEntry] = [:]
                func register(_ path: String?) -> ClipEntry? {
                    guard let path else { return nil }
                    if let entry = registered[path] { return entry }
                    guard SecurityFS.isConfined(path: path, toRoots: allowedRoots) else { return nil }
                    let entry: ClipEntry
                    do {
                        if let png = try images.stagedPNG(for: path) {
                            entry = try cache.registerPNGData(png)
                        } else {
                            entry = try cache.registerFile(atPath: path)
                        }
                    } catch { return nil }
                    registered[path] = entry
                    return entry
                }
                compositeClip = register(session.compositeImagePath)
                for (index, frame) in (session.frames ?? []).enumerated() {
                    let entry = register(frame.compositeImagePath)
                    frameClips[frame.id] = entry
                    if frame.compositeClipId != entry?.id {
                        session.frames?[index].compositeClipId = entry?.id
                        modifiedSession = true
                    }
                }
                for idx in session.annotations.indices {
                    let entry = register(session.annotations[idx].cropImagePath)
                    if let entry { clipLookup[entry.id] = entry }
                    // A missing crop's old ID may now belong to another pin.
                    if session.annotations[idx].clipId != entry?.id {
                        session.annotations[idx].clipId = entry?.id
                        modifiedSession = true
                    }
                }
            }

            let prepared = session
            if modifiedSession {
                session = try store.upsertSession(prepared, requireExisting: true, images: images)
            } else if needsClips {
                // A cache hit can also wait behind another writer. Pick up
                // new secure-field masks without emitting a store event.
                guard let latest = try store.getSession(id: prepared.id) else {
                    throw AnnotationStoreError.sessionNotFound(prepared.id)
                }
                session = latest
            }
            if needsClips && session != prepared {
                // A concurrent edit can change paths or add pins carrying the
                // same integers. Bind only the assets verified for this owner.
                let pins = Dictionary(prepared.annotations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for index in session.annotations.indices {
                    let pin = session.annotations[index]
                    let previous = pins[pin.id]
                    session.annotations[index].clipId = previous?.referencesSameCrop(as: pin) == true ? previous?.clipId : nil
                }
                if session.compositeImagePath != prepared.compositeImagePath { compositeClip = nil }
                let frames = Dictionary((prepared.frames ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for (index, frame) in (session.frames ?? []).enumerated() {
                    if frames[frame.id]?.compositeImagePath != frame.compositeImagePath { frameClips[frame.id] = nil }
                    session.frames?[index].compositeClipId = frameClips[frame.id]?.id
                }
            }

            let markdown = MarkdownExporter.export(
                session: session,
                options: MarkdownExportOptions(
                    verbosity: verbosity,
                    assetMode: mode
                ),
                clipLookup: clipLookup,
                compositeClip: compositeClip,
                frameClips: frameClips
            )

            if copyToPasteboard {
                func readImage(_ path: String?) -> Data? {
                    guard let path, SecurityFS.isConfined(path: path, toRoots: allowedRoots) else { return nil }
                    return try? Data(contentsOf: URL(fileURLWithPath: path))
                }
                let primaryPNGData = readImage(session.compositeImagePath)
                    ?? session.annotations.lazy.compactMap { readImage($0.cropImagePath) }.first
                let pasteboard = ClipCache.resolvePasteboard(name: pasteboardName)
                guard writePasteboard(pasteboard, text: markdown, png: primaryPNGData) else {
                    return failCLI("Could not copy the export. Run 'reticle export' to print it.")
                }
            }

            if jsonOutput {
                let payload = ExportJSONPayload(
                    session: session,
                    markdown: markdown,
                    compositeClip: compositeClip
                )
                try printEncodedJSON(payload)
            } else {
                print(markdown)
            }
            return 0
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    /// A repeated export should never read or decode a raw screenshot when
    /// the composite and crops already exist. Only hold one frame at a time.
    private static func renderAssets(
        for session: inout AnnotationSession,
        images: AnnotationStore.ExportImages,
        allowedRoots: [String],
        rerender: Bool
    ) throws -> Bool {
        func needsRender(_ path: String?) -> Bool {
            guard !rerender, let path, SecurityFS.isConfined(path: path, toRoots: allowedRoots) else {
                return true
            }
            var info = stat()
            return Darwin.lstat(path, &info) != 0 || info.st_mode & S_IFMT != S_IFREG || info.st_size == 0
        }

        // Older and headless sessions carry their one image on the session.
        // Keep their filenames and persisted representation unchanged.
        let legacy = session.frames?.isEmpty != false
        var frames = legacy ? [CaptureFrame(
            id: session.id,
            rawImagePath: session.rawFreezeImagePath,
            compositeImagePath: session.compositeImagePath,
            imageOriginPoints: session.imageOriginPoints ?? .zero,
            displayScale: session.surface.displayScale,
            windowBounds: session.surface.windowBounds
        )] : (session.frames ?? [])
        guard let fallbackID = frames.last?.id else { return false }
        let knownIDs = Set(frames.map(\.id))
        let indicesByFrame = Dictionary(grouping: session.annotations.indices) { idx -> String in
            guard let id = session.annotations[idx].frameId, knownIDs.contains(id) else { return fallbackID }
            return id
        }
        var modified = false
        var firstComposite: String?
        for index in frames.indices {
            var frame = frames[index]
            let indices = indicesByFrame[frame.id] ?? []
            guard legacy || !indices.isEmpty || (session.annotations.isEmpty && frame.id == fallbackID) else { continue }

            let missingCrops = indices.filter { needsRender(session.annotations[$0].cropImagePath) }
            let missingComposite = needsRender(frame.compositeImagePath)
            if missingComposite || !missingCrops.isEmpty,
               let path = frame.rawImagePath,
               SecurityFS.isConfined(path: path, toRoots: allowedRoots),
               let raw = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
               let image = ClipCache.decodeCGImage(from: raw) {
                let scale = max(1, frame.displayScale)
                let origin = frame.imageOriginPoints.cgPoint
                let window = frame.windowBounds ?? session.surface.windowBounds
                let masks = session.imageRedactions(for: legacy ? nil : frame.id)
                for idx in missingCrops {
                    let pin = session.annotations[idx]
                    guard let crop = ImageRenderer.renderCrop(
                        freezeImage: image, annotation: pin, padding: 56,
                        displayScale: scale, imageOriginPoints: origin,
                        windowBounds: window, redactionBounds: masks.bounds
                    ) else { continue }
                    let filename = legacy ? "\(session.id)-pin-\(pin.pinNumber).png" : "crop_\(session.id)_\(pin.id).png"
                    session.annotations[idx].cropImagePath = try images.stage(crop, filename: masks.filename(filename))
                    session.annotations[idx].clipId = nil
                    modified = true
                }
                if missingComposite {
                    let pins = indices.map { session.annotations[$0] }
                    let imageBounds = RectF(
                        x: origin.x, y: origin.y,
                        width: Double(image.width) / scale, height: Double(image.height) / scale
                    )
                    let cropBounds = ImageRenderer.resolveCompositeCropBounds(
                        imageBoundsPoints: imageBounds,
                        windowBounds: window,
                        webAreaFrame: frame.webAreaFrame,
                        annotations: pins
                    )
                    if let composite = ImageRenderer.renderComposite(
                        freezeImage: image, annotations: pins, displayScale: scale,
                        imageOriginPoints: origin, cropBounds: cropBounds,
                        windowBounds: window, redactionBounds: masks.bounds
                    ) {
                        let filename = legacy ? "\(session.id)-composite.png" : "composite_\(session.id)_\(frame.id).png"
                        frame.compositeImagePath = try images.stage(composite, filename: masks.filename(filename))
                        frame.compositeClipId = nil
                        frame.compositeCropBounds = cropBounds ?? imageBounds
                        frames[index] = frame
                        modified = true
                    }
                }
            }
            if firstComposite == nil { firstComposite = frame.compositeImagePath }
        }
        if !legacy { session.frames = frames }
        if let firstComposite, session.compositeImagePath != firstComposite {
            session.compositeImagePath = firstComposite
            modified = true
        }
        return modified
    }

    // MARK: - sessions

    static func runSessions(args: [String]) -> Int32 {
        var includeResolved = false
        var jsonOutput = false

        for arg in args {
            switch arg {
            case "--include-resolved", "--all":
                includeResolved = true
            case "--json":
                jsonOutput = true
            case "-h", "--help":
                print("""
                reticle sessions [--include-resolved | --all] [--json]

                List sessions with active pins or no pins. Use --all for closed sessions.
                To export a specific session, run reticle export --session ID.
                """)
                return 0
            default:
                return failCLI("Unknown option for sessions: \(arg)")
            }
        }

        let store = AnnotationStore()
        do {
            let sessions = try store.listSessions(includeResolved: includeResolved)
            if jsonOutput {
                try printEncodedJSON(sessions)
            } else if sessions.isEmpty {
                print(includeResolved
                    ? "No saved sessions. Run 'reticle annotate' to save your first pin."
                    : "No open sessions. Try 'reticle annotate' or 'reticle sessions --all'.")
            } else {
                for session in sessions.sorted(by: { $0.updatedAt > $1.updatedAt }) {
                    var counts: [AnnotationStatus: Int] = [:]
                    for pin in session.annotations { counts[pin.status, default: 0] += 1 }
                    let labels = AnnotationStatus.allCases.compactMap { status in
                        counts[status].map { "\($0) \(status.rawValue)" }
                    }
                    let summary = labels.isEmpty ? "no pins" : labels.joined(separator: ", ")
                    print("\(session.id)  \(session.title)  \(summary)")
                }
            }
            return 0
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    // MARK: - status & doctor

    static func runStatusOrDoctor(args: [String], isDoctor: Bool) async -> Int32 {
        var jsonOutput = false
        for arg in args {
            switch arg {
            case "--json":
                jsonOutput = true
            case "-h", "--help":
                print("reticle \(isDoctor ? "doctor" : "status") [--json]")
                print("Check CLI permissions, storage, installed binaries and MCP clients.")
                print(isDoctor
                    ? "Run reticle doctor --json for a machine-readable report."
                    : "Run reticle doctor for setup instructions.")
                return 0
            default:
                return failCLI("Unknown option: \(arg)")
            }
        }

        let perms = PermissionManager.currentStatus()
        let store = AnnotationStore()
        let clipCache = ClipCache()

        let homeCheck = checkSecureDirectory(store.homeDir)
        let clipCheck = checkSecureDirectory(clipCache.cacheDir)

        var sessionCount = 0
        var pendingCount = 0
        var storeHealthy = true
        var storeError: String? = nil

        if homeCheck.secure {
            do {
                // A health check must not create the store or quarantine user data.
                let snap = try await store.readSnapshotForReview()
                sessionCount = snap.sessions.count
                for session in snap.sessions {
                    for pin in session.annotations where pin.status == .pending || pin.status == .acknowledged {
                        pendingCount += 1
                    }
                }
            } catch {
                storeHealthy = false
                storeError = error.localizedDescription
            }
        } else {
            storeHealthy = false
            storeError = homeCheck.error
        }

        let appBundlePath = findReticleAppBundle()
        let mcpBinaryPath = findReticleMCPBinary()
        let clientStatuses = MCPConfigurator.inspectClientRegistrations()

        let report = StatusReportPayload(
            version: reticleVersion,
            activationRequired: false,
            activationMessage: nil,
            permissions: perms,
            reticleHome: DirectorySecurityStatus(
                path: store.homeDir,
                exists: homeCheck.exists,
                permissionsOctal: homeCheck.modeOctal,
                secure: homeCheck.secure,
                error: homeCheck.error
            ),
            reticleClipDir: DirectorySecurityStatus(
                path: clipCache.cacheDir,
                exists: clipCheck.exists,
                permissionsOctal: clipCheck.modeOctal,
                secure: clipCheck.secure,
                error: clipCheck.error
            ),
            storeHealthy: storeHealthy,
            storeError: storeError,
            sessionCount: sessionCount,
            pendingAnnotationCount: pendingCount,
            appBundlePath: appBundlePath,
            mcpBinaryPath: mcpBinaryPath,
            mcpClients: clientStatuses
        )

        if jsonOutput {
            do {
                try printEncodedJSON(report)
            } catch {
                return failCLI(error.localizedDescription)
            }
        } else {
            let sessions = sessionCount == 1 ? "1 session" : "\(sessionCount) sessions"
            let pins = pendingCount == 1 ? "1 active pin" : "\(pendingCount) active pins"
            func directory(_ path: String, _ check: DirectoryCheckResult) -> String {
                let state = check.secure
                    ? (check.modeOctal ?? "created on first use")
                    : (check.error ?? "check permissions")
                return "\(displayPath(path)) (\(state))"
            }
            print("Reticle \(reticleVersion)   \(storeHealthy ? "\(sessions), \(pins)" : "Store unavailable")")
            if !storeHealthy { print("  \(storeError ?? "Cannot read the session store.")") }
            print("")
            print("Live capture from this terminal")
            print("  Screen Recording   \(perms.screenRecording ? "granted" : "off   Needed to capture your display.")")
            print("  Accessibility      \(perms.accessibility ? "granted" : "off   Needed for native control details.")")
            print("")
            print("Local files")
            print("  Sessions    \(directory(store.homeDir, homeCheck))")
            print("  Clips       \(directory(clipCache.cacheDir, clipCheck))")
            print("  Reticle Dev.app \(appBundlePath.map(displayPath) ?? "not found in .build or Applications")")
            print("  reticle-mcp \(mcpBinaryPath.map(displayPath) ?? "not built beside the development CLI")")
            print("")
            print("Agent connections")
            for client in clientStatuses {
                let state = client.configured ? "configured" : (client.configExists ? "not configured" : "no config")
                let name = client.client.padding(toLength: 8, withPad: " ", startingAt: 0)
                print("  \(name) \(state)   \(displayPath(client.configPath))")
            }
            if isDoctor {
                var steps: [String] = []
                if !homeCheck.secure { steps.append("Set RETICLE_HOME to a private directory you own (0700).") }
                if !clipCheck.secure { steps.append("Set RETICLE_CLIP_DIR to a private directory you own (0700).") }
                if !perms.allGranted {
                    steps.append("For live capture, enable the missing permissions for this terminal in\n  System Settings > Privacy & Security.")
                }
                if appBundlePath == nil { steps.append("For the overlay, run 'make app' in the project directory.") }
                if mcpBinaryPath == nil {
                    steps.append("For agent access, run 'make build'.")
                } else if !clientStatuses.contains(where: \.configured) {
                    steps.append("Preview an agent connection with 'reticle setup-mcp --client codex --dry-run'.")
                }
                if !steps.isEmpty {
                    print("")
                    print("Setup")
                    for step in steps { print("  \(step)") }
                }
                if homeCheck.secure && storeHealthy {
                    print("")
                    if sessionCount > 0 {
                        print("Print the latest session with 'reticle export'.")
                    } else if appBundlePath != nil && perms.allGranted {
                        print("Run 'reticle annotate' to save your first pin.")
                    } else {
                        print("Try a screenshot without live capture permissions")
                        print("  reticle annotate --image checkout.png --comment \"Align the price\"")
                    }
                }
            }
        }

        if !homeCheck.secure || !clipCheck.secure || !storeHealthy {
            return 1
        }
        return 0
    }

    // MARK: - clip

    private static func writePasteboard(_ pasteboard: NSPasteboard, text: String, png: Data?) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { return false }
        if let png, !item.setData(png, forType: .png) { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    static func runClip(args: [String]) -> Int32 {
        guard let sub = args.first else {
            printClipHelp()
            return 1
        }
        let rest = Array(args.dropFirst())
        if rest.contains("--help") || rest.contains("-h") {
            printClipHelp()
            return 0
        }
        switch sub {
        case "-h", "--help", "help":
            printClipHelp()
            return 0
        case "save":
            return runClipSaveOrCopy(args: rest, copyToPasteboard: false)
        case "copy":
            return runClipSaveOrCopy(args: rest, copyToPasteboard: true)
        case "list":
            return runClipList(args: rest)
        case "resolve":
            return runClipResolve(args: rest)
        case "clear":
            guard rest.isEmpty else { return failCLI("Usage: reticle clip clear") }
            return runClipClear()
        default:
            return failCLI("Unknown clip subcommand '\(sub)'. Run 'reticle clip --help'.")
        }
    }

    static func printClipHelp() {
        print("""
        reticle clip save [options]          Save the image on the clipboard.
        reticle clip copy [FILE] [options]   Copy a reference and the image.
        reticle clip list [--json]           List temporary images.
        reticle clip resolve ID|TEXT [--json]
        reticle clip clear                   Delete cached clips.

        Options for save and copy
          --mode token|path   Print a [reticle#…] token (default) or @file.
          --max-dim N         Limit the longest edge to N pixels.
          --no-dedupe         Keep a separate copy of identical images.
          --pasteboard NAME   Read or write a named pasteboard.
          --json              Include dimensions, SHA-256 and file path.

          reticle clip copy checkout.png --mode path
          reticle clip resolve 1

        Exit codes are 0 for success, 1 for an error and 2 for no clipboard image.
        """)
    }

    static func runClipSaveOrCopy(args: [String], copyToPasteboard: Bool) -> Int32 {
        var mode: ClipOutputMode = .token
        var maxDim: Int? = nil
        var dedupe = true
        var jsonOutput = false
        var pasteboardName: String? = nil
        var inputPath: String? = nil

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--mode":
                guard i + 1 < args.count, let parsed = ClipOutputMode(rawValue: args[i + 1]) else {
                    return failCLI("Invalid --mode value (expected token or path)")
                }
                mode = parsed
                i += 2
            case "--max-dim":
                guard i + 1 < args.count, let val = Int(args[i + 1]), val > 0 else {
                    return failCLI("Invalid --max-dim value (expected positive integer)")
                }
                maxDim = val
                i += 2
            case "--pasteboard":
                guard let name = optionValue(args, at: i) else {
                    return failCLI("Missing name for --pasteboard")
                }
                pasteboardName = name
                i += 2
            case "--no-dedupe":
                dedupe = false
                i += 1
            case "--json":
                jsonOutput = true
                i += 1
            default:
                if copyToPasteboard && !arg.hasPrefix("-") && inputPath == nil {
                    inputPath = arg
                    i += 1
                } else {
                    return failCLI("Unknown option for clip: \(arg)")
                }
            }
        }

        let cache = ClipCache()
        let resolvedMaxDim = ClipCache.resolveMaxDim(explicit: maxDim)
        let pasteboard = ClipCache.resolvePasteboard(name: pasteboardName)

        do {
            let entry: ClipEntry
            if let inputPath {
                entry = try cache.registerFile(
                    atPath: inputPath,
                    maxDim: resolvedMaxDim,
                    dedupe: dedupe
                )
            } else {
                guard let rawImg = ClipCache.extractPasteboardImage(from: pasteboard),
                      rawImg.width > 0,
                      rawImg.height > 0 else {
                    return failCLI("No image on the pasteboard. Copy an image or use 'reticle clip copy FILE'.", code: 2)
                }
                entry = try cache.save(
                    cgImage: rawImg,
                    maxDim: resolvedMaxDim,
                    dedupe: dedupe
                )
            }

            let formatted = ClipCache.formattedOutput(for: entry, mode: mode)
            if copyToPasteboard {
                let pngData = try Data(contentsOf: URL(fileURLWithPath: entry.path))
                guard writePasteboard(pasteboard, text: formatted, png: pngData) else {
                    return failCLI("Could not copy the image. The file is saved at \(entry.path).")
                }
            }

            if jsonOutput {
                let payload = ClipSaveJSONPayload(
                    id: entry.id,
                    path: entry.path,
                    width: entry.width,
                    height: entry.height,
                    sha256: entry.sha256,
                    byteCount: entry.byteCount,
                    token: ClipCache.formattedOutput(for: entry, mode: .token),
                    output: formatted
                )
                try printEncodedJSON(payload)
            } else {
                print(formatted)
            }
            return 0
        } catch let err as ClipCacheError {
            writeStderr("reticle: \(err.localizedDescription)\n")
            return err.exitCode
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    static func runClipList(args: [String]) -> Int32 {
        var jsonOutput = false
        for arg in args {
            if arg == "--json" {
                jsonOutput = true
            } else {
                return failCLI("Unknown option for clip list: \(arg)")
            }
        }

        let cache = ClipCache()
        do {
            let entries = try cache.list()
            if jsonOutput {
                try printEncodedJSON(entries)
            } else {
                for entry in entries {
                    let kb = max(1, (entry.byteCount + 512) / 1024)
                    print("#\(entry.id)  \(entry.width)x\(entry.height)  \(kb)KB  \(entry.path)")
                }
            }
            return 0
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    static func runClipResolve(args: [String]) -> Int32 {
        var jsonOutput = false
        var positional: [String] = []
        for arg in args {
            if arg == "--json" {
                jsonOutput = true
            } else {
                positional.append(arg)
            }
        }
        guard !positional.isEmpty else {
            return failCLI("Usage: reticle clip resolve <id|token|text> [--json]")
        }

        let input = positional.joined(separator: " ")
        let cache = ClipCache()

        do {
            // 1. Direct integer ID or "#N"
            let stripped = input.trimmingCharacters(in: .whitespacesAndNewlines)
            if let directId = Int(stripped.hasPrefix("#") ? String(stripped.dropFirst()) : stripped) {
                guard let entry = try cache.resolve(id: directId) else {
                    return failCLI("Clip #\(directId) not found. Run 'reticle clip list' to see available clips.")
                }
                if jsonOutput {
                    try printEncodedJSON(entry)
                } else {
                    print(entry.path)
                }
                return 0
            }

            // 2. Single token "[reticle#N WxH]"
            let tokenPattern = #"\[reticle#(\d+)\s+(\d+)x(\d+)\]"#
            let regex = try NSRegularExpression(pattern: tokenPattern)
            let nsRange = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
            let matches = regex.matches(in: stripped, range: nsRange)
            let source = stripped as NSString
            func matchesDimensions(_ match: NSTextCheckingResult, _ entry: ClipEntry) -> Bool {
                Int(source.substring(with: match.range(at: 2))) == entry.width &&
                Int(source.substring(with: match.range(at: 3))) == entry.height
            }

            if matches.count == 1,
               matches[0].range == nsRange,
               let id = Int(source.substring(with: matches[0].range(at: 1))) {
                guard let entry = try cache.resolve(id: id) else {
                    return failCLI("Clip #\(id) not found. Run 'reticle clip list' to see available clips.")
                }
                guard matchesDimensions(matches[0], entry) else {
                    return failCLI("Clip #\(id) doesn't match those dimensions. Re-export the image for a current token.")
                }
                if jsonOutput {
                    try printEncodedJSON(entry)
                } else {
                    print(entry.path)
                }
                return 0
            }

            // One cache snapshot for the whole prompt. Reopening, pruning
            // and decoding the manifest for every token scales quadratically.
            let entries = matches.isEmpty ? [] : try cache.list()
            let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var cursor = 0
            var outputText = ""
            var resolvedEntries: [ClipEntry] = []
            for match in matches {
                guard let id = Int(source.substring(with: match.range(at: 1))),
                      let entry = byID[id],
                      matchesDimensions(match, entry),
                      SecurityFS.isConfined(path: entry.path, toRoots: [cache.cacheDir]),
                      FileManager.default.fileExists(atPath: entry.path) else { continue }
                resolvedEntries.append(entry)
                outputText += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                outputText += "@\(entry.path)"
                cursor = NSMaxRange(match.range)
            }
            outputText += source.substring(from: cursor)

            if jsonOutput {
                let payload = ClipResolveTextPayload(
                    resolvedText: outputText,
                    entries: resolvedEntries
                )
                try printEncodedJSON(payload)
            } else {
                print(outputText)
            }
            return 0
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    static func runClipClear() -> Int32 {
        do {
            try ClipCache().clear()
            return 0
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    // MARK: - setup-mcp

    static func runSetupMCP(args: [String]) -> Int32 {
        var client: MCPClientKind? = nil
        var configPath: String? = nil
        var printOnly = false
        var dryRun = false
        var uninstall = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--client":
                guard i + 1 < args.count, let parsed = MCPClientKind(rawValue: args[i + 1]) else {
                    return failCLI("Invalid --client (expected claude, codex, cursor, agy, neon, or all)")
                }
                client = parsed
                i += 2
            case "--config":
                guard let value = optionValue(args, at: i) else {
                    return failCLI("Missing value for --config")
                }
                configPath = value
                i += 2
            case "--print":
                printOnly = true
                i += 1
            case "--dry-run":
                dryRun = true
                i += 1
            case "--uninstall":
                uninstall = true
                i += 1
            case "-h", "--help":
                print("""
                reticle setup-mcp --client CLIENT [--config PATH] [--dry-run] [--uninstall]
                reticle setup-mcp [--client CLIENT] --print

                Connect a coding agent to local pins, replies and status updates.
                CLIENT is claude, codex, cursor, agy, neon or all.
                Use all for the first 4 clients. For neon, supply --config or get a snippet.

                  reticle setup-mcp --client codex --print     Print the TOML snippet.
                  reticle setup-mcp --client codex --dry-run   Preview a change.
                  reticle setup-mcp --client codex             Write the configuration.
                  reticle setup-mcp --client codex --uninstall

                Run reticle doctor to check for reticle-mcp and client registrations.
                """)
                return 0
            default:
                return failCLI("Unknown option for setup-mcp: \(arg)")
            }
        }

        let mcpBinary = findReticleMCPBinary()
        if !uninstall && mcpBinary == nil {
            return failCLI("Build reticle-mcp beside the development CLI with 'make build'.")
        }
        let mcpCommand = mcpBinary ?? "reticle-mcp"

        if printOnly {
            if client == .codex {
                print(MCPConfigurator.codexBlock(command: mcpCommand))
            } else {
                print(MCPConfigurator.genericJSONSnippet(command: mcpCommand))
            }
            return 0
        }

        let targets: [MCPClientKind]
        if let client {
            targets = client == .all ? [.claude, .codex, .cursor, .agy] : [client]
        } else {
            return failCLI("Specify --client <claude|codex|cursor|agy|neon|all> or --print")
        }

        if configPath != nil && targets.count > 1 {
            return failCLI("--config PATH cannot be used with --client all")
        }

        do {
            for target in targets {
                if target == .neon && configPath == nil {
                    print(MCPConfigurator.genericJSONSnippet(command: mcpCommand))
                    continue
                }
                let result = try MCPConfigurator.apply(
                    client: target,
                    explicitConfigPath: configPath,
                    command: mcpCommand,
                    uninstall: uninstall,
                    dryRun: dryRun
                )
                if !result.changed {
                    let reason = !result.existed ? "absent" : (uninstall ? "no managed entry" : "already configured")
                    print("Skipped \(target.rawValue) at \(displayPath(result.path)) (\(reason))")
                } else {
                    let verb = uninstall ? "Removed" : "Configured"
                    let prefix = dryRun ? "[dry-run] Would \(uninstall ? "remove" : "configure")" : verb
                    print("\(prefix) \(target.rawValue) at \(displayPath(result.path))")
                    if dryRun && !uninstall {
                        // A preview must never echo other servers' credentials.
                        print(target == .codex
                            ? MCPConfigurator.codexBlock(command: mcpCommand)
                            : MCPConfigurator.genericJSONSnippet(command: mcpCommand))
                    }
                }
            }
            return 0
        } catch {
            return failCLI(error.localizedDescription)
        }
    }

    // MARK: - Helpers

    private static func displayPath(_ path: String) -> String {
        let home = SecurityFS.resolveHomeDirectory()
        for prefix in [home + "/", SecurityFS.standardizeExpandedPath(home) + "/"] where path.hasPrefix(prefix) {
            return "~/" + path.dropFirst(prefix.count)
        }
        return path
    }

    private static func optionValue(_ args: [String], at index: Int) -> String? {
        guard index + 1 < args.count else { return nil }
        let value = args[index + 1]
        guard !value.hasPrefix("--"), value != "-h",
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private static func parseCGPointArg(_ raw: String) -> CGPoint? {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let y = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              x.isFinite, y.isFinite else {
            return nil
        }
        return CGPoint(x: x, y: y)
    }

    private static func failCLI(_ message: String, code: Int32 = 1) -> Int32 {
        writeStderr("reticle: \(message)\n")
        return code
    }

    private static func writeStderr(_ message: String) {
        if let data = message.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    private static func printEncodedJSON<T: Encodable>(_ value: T) throws {
        var data = try ReticleJSON.makeEncoder(prettyPrinted: true).encode(value)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    private struct DirectoryCheckResult {
        let exists: Bool
        let secure: Bool
        let modeOctal: String?
        let error: String?
    }

    private static func checkSecureDirectory(_ path: String) -> DirectoryCheckResult {
        var st = stat()
        if Darwin.lstat(path, &st) != 0 {
            if errno == ENOENT {
                return DirectoryCheckResult(exists: false, secure: true, modeOctal: nil, error: nil)
            }
            return DirectoryCheckResult(
                exists: false,
                secure: false,
                modeOctal: nil,
                error: String(cString: strerror(errno))
            )
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return DirectoryCheckResult(exists: true, secure: false, modeOctal: nil, error: "Symlink rejected")
        }
        guard fileType == S_IFDIR else {
            return DirectoryCheckResult(exists: true, secure: false, modeOctal: nil, error: "Not a directory")
        }
        guard st.st_uid == Darwin.getuid() else {
            return DirectoryCheckResult(exists: true, secure: false, modeOctal: nil, error: "Owned by another user")
        }

        let mode = st.st_mode & 0o777
        let octal = String(format: "%04o", mode)
        let secure = mode == 0o700
        return DirectoryCheckResult(
            exists: true,
            secure: secure,
            modeOctal: octal,
            error: secure ? nil : "Expected 0700 permissions, got \(octal)"
        )
    }

    private static func findReticleAppBundle() -> String? {
        let home = SecurityFS.resolveHomeDirectory()
        let candidates = [
            "/Applications/Reticle Dev.app",
            "\(home)/Applications/Reticle Dev.app",
            "\(FileManager.default.currentDirectoryPath)/.build/Reticle Dev.app",
        ]
        for path in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                return path
            }
        }
        return nil
    }

    static func findReticleMCPBinary() -> String? {
        let fm = FileManager.default
        if let exeArg = CommandLine.arguments.first {
            let exeURL = URL(fileURLWithPath: exeArg).resolvingSymlinksInPath()
            let sibling = exeURL.deletingLastPathComponent().appendingPathComponent("reticle-mcp").path
            if fm.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }

        return nil
    }
}

// MARK: - CLI JSON Payloads

private struct CaptureJSONPayload: Encodable {
    let surface: TargetSurfaceContext
    let element: TargetElementMeta?
    let selectedText: String?
    let imagePath: String?
    let width: Int?
    let height: Int?
    let permissions: PermissionStatus
    let captureError: String?
    let activationDurationMs: Double
}

private struct ExportJSONPayload: Encodable {
    let session: AnnotationSession
    let markdown: String
    let compositeClip: ClipEntry?
}

private struct ClipSaveJSONPayload: Encodable {
    let id: Int
    let path: String
    let width: Int
    let height: Int
    let sha256: String
    let byteCount: Int
    let token: String
    let output: String
}

private struct ClipResolveTextPayload: Encodable {
    let resolvedText: String
    let entries: [ClipEntry]
}

private struct DirectorySecurityStatus: Encodable {
    let path: String
    let exists: Bool
    let permissionsOctal: String?
    let secure: Bool
    let error: String?
}

private struct StatusReportPayload: Encodable {
    let version: String
    let activationRequired: Bool
    let activationMessage: String?
    let permissions: PermissionStatus
    let reticleHome: DirectorySecurityStatus
    let reticleClipDir: DirectorySecurityStatus
    let storeHealthy: Bool
    let storeError: String?
    let sessionCount: Int
    let pendingAnnotationCount: Int
    let appBundlePath: String?
    let mcpBinaryPath: String?
    let mcpClients: [MCPClientRegistrationStatus]
}

// MARK: - Entry Point

let exitCode = await ReticleCLIRunner.run(arguments: Array(CommandLine.arguments.dropFirst()))
Darwin.exit(exitCode)
