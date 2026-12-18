import Foundation

public enum AssetReferenceMode: String, Codable, Sendable, Equatable, CaseIterable {
    case path
    case token
}

public struct MarkdownExportOptions: Sendable, Equatable {
    public var verbosity: OutputVerbosity
    public var assetMode: AssetReferenceMode
    public var includeResolved: Bool
    public var includeDismissed: Bool

    public init(
        verbosity: OutputVerbosity = .standard,
        assetMode: AssetReferenceMode = .path,
        includeResolved: Bool = true,
        includeDismissed: Bool = false
    ) {
        self.verbosity = verbosity
        self.assetMode = assetMode
        self.includeResolved = includeResolved
        self.includeDismissed = includeDismissed
    }
}

public enum MarkdownExporter {
    private struct ActiveFrameGroup {
        let frame: CaptureFrame?
        let annotations: [Annotation]
    }

    public static func export(
        session: AnnotationSession,
        options: MarkdownExportOptions = MarkdownExportOptions(),
        clipLookup: [Int: ClipEntry] = [:],
        compositeClip: ClipEntry? = nil,
        frameClips: [String: ClipEntry] = [:]
    ) -> String {
        let filtered = filterAnnotations(session.annotations, options: options)
        let frameGroups = resolveFrameGroups(session: session, annotations: filtered)
        var lines: [String] = []

        lines.append("# Reticle Visual Feedback: \(session.title)")
        lines.append("")
        lines.append(contentsOf: renderSessionHeaderLines(
            session: session,
            annotationsForCounts: filtered,
            frameGroups: frameGroups,
            options: options,
            compositeClip: compositeClip,
            frameClips: frameClips
        ))

        if filtered.isEmpty {
            lines.append("")
            lines.append("_No matching annotations in this session._")
            return lines.joined(separator: "\n") + "\n"
        }

        let isMultiFrame = frameGroups.count > 1
        if isMultiFrame {
            for group in frameGroups {
                guard let frame = group.frame else { continue }
                if options.verbosity != .compact {
                    let pinList = group.annotations.map { "#\($0.pinNumber)" }.joined(separator: ", ")
                    let ctxCandidate = [frame.viewContext, frame.pageTitle, frame.url]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first(where: { !$0.isEmpty })
                    let ctxSuffix = ctxCandidate.map { " · \($0)" } ?? ""
                    lines.append("")
                    lines.append("## Frame \(frame.id) (pins \(pinList))\(ctxSuffix)")
                    if let compRef = formatAssetRef(
                        path: frame.compositeImagePath,
                        clip: frameClips[frame.id],
                        mode: options.assetMode
                    ) {
                        lines.append("")
                        lines.append("Composite: \(compRef)")
                    }
                }

                for annotation in group.annotations {
                    lines.append("")
                    lines.append(contentsOf: renderAnnotationLines(
                        annotation,
                        session: session,
                        frame: frame,
                        isMultiFrame: true,
                        options: options,
                        clipLookup: clipLookup
                    ))
                }
            }
        } else {
            let activeFrame = frameGroups.first?.frame
            for annotation in filtered.sorted(by: { $0.pinNumber < $1.pinNumber }) {
                lines.append("")
                lines.append(contentsOf: renderAnnotationLines(
                    annotation,
                    session: session,
                    frame: activeFrame,
                    isMultiFrame: false,
                    options: options,
                    clipLookup: clipLookup
                ))
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    public static func export(
        annotation: Annotation,
        session: AnnotationSession,
        options: MarkdownExportOptions = MarkdownExportOptions(),
        clipLookup: [Int: ClipEntry] = [:]
    ) -> String {
        let matchingFrame = annotation.frameId.flatMap { fid in
            session.frames?.first(where: { $0.id == fid })
        }
        let groups = matchingFrame.map { [ActiveFrameGroup(frame: $0, annotations: [annotation])] } ?? []
        var lines: [String] = []
        lines.append("# Reticle Annotation #\(annotation.pinNumber): \(session.title)")
        lines.append("")
        lines.append(contentsOf: renderSessionHeaderLines(
            session: session,
            annotationsForCounts: [annotation],
            frameGroups: groups,
            options: options,
            compositeClip: nil,
            frameClips: [:]
        ))
        lines.append("")
        lines.append(contentsOf: renderAnnotationLines(
            annotation,
            session: session,
            frame: matchingFrame,
            isMultiFrame: false,
            options: options,
            clipLookup: clipLookup
        ))
        return lines.joined(separator: "\n") + "\n"
    }

    public static func exportAllPending(
        sessions: [AnnotationSession],
        options: MarkdownExportOptions = MarkdownExportOptions(),
        clipLookup: [Int: ClipEntry] = [:]
    ) -> String {
        var pendingOptions = options
        pendingOptions.includeResolved = false
        pendingOptions.includeDismissed = false

        let nonEmpty = sessions.filter { !filterAnnotations($0.annotations, options: pendingOptions).isEmpty }
        if nonEmpty.isEmpty {
            return "# Reticle Pending Annotations\n\n_No pending annotations._\n"
        }
        return nonEmpty
            .map {
                export(session: $0, options: pendingOptions, clipLookup: clipLookup)
                    .trimmingCharacters(in: .newlines)
            }
            .joined(separator: "\n\n---\n\n") + "\n"
    }

    // MARK: - Section Renderers

    private static func resolveFrameGroups(
        session: AnnotationSession,
        annotations: [Annotation]
    ) -> [ActiveFrameGroup] {
        guard !annotations.isEmpty else {
            return []
        }
        guard let frames = session.frames, !frames.isEmpty else {
            return [ActiveFrameGroup(frame: nil, annotations: annotations.sorted(by: { $0.pinNumber < $1.pinNumber }))]
        }

        let knownIDs = Set(frames.map(\.id))
        let orphans = annotations.filter { ann in
            guard let fid = ann.frameId else { return true }
            return !knownIDs.contains(fid)
        }

        let grouped = Dictionary(grouping: annotations, by: \.frameId)
        var buckets: [(frame: CaptureFrame, items: [Annotation])] = []
        for frame in frames {
            let matching = (grouped[frame.id] ?? [])
                .sorted(by: { $0.pinNumber < $1.pinNumber })
            buckets.append((frame, matching))
        }

        if !orphans.isEmpty {
            if let lastNonEmptyIdx = buckets.lastIndex(where: { !$0.items.isEmpty }) {
                buckets[lastNonEmptyIdx].items.append(contentsOf: orphans)
                buckets[lastNonEmptyIdx].items.sort { $0.pinNumber < $1.pinNumber }
            } else if !buckets.isEmpty {
                buckets[buckets.count - 1].items.append(contentsOf: orphans)
                buckets[buckets.count - 1].items.sort { $0.pinNumber < $1.pinNumber }
            }
        }

        return buckets
            .filter { !$0.items.isEmpty }
            .map { ActiveFrameGroup(frame: $0.frame, annotations: $0.items) }
    }

    private static func filterAnnotations(
        _ annotations: [Annotation],
        options: MarkdownExportOptions
    ) -> [Annotation] {
        annotations.filter { ann in
            switch ann.status {
            case .pending, .acknowledged:
                return true
            case .resolved:
                return options.includeResolved
            case .dismissed:
                return options.includeDismissed
            }
        }
    }

    private static func renderSessionHeaderLines(
        session: AnnotationSession,
        annotationsForCounts: [Annotation],
        frameGroups: [ActiveFrameGroup],
        options: MarkdownExportOptions,
        compositeClip: ClipEntry?,
        frameClips: [String: ClipEntry]
    ) -> [String] {
        var lines: [String] = []
        let surface = session.surface
        let isMultiFrame = frameGroups.count > 1
        let singleFrame = isMultiFrame ? nil : frameGroups.first?.frame
        // Filtering can hide the frame that supplied the session-wide clip.
        // A failed registration for the visible frame must fall back to its
        // own path, never a token for that hidden image.
        let singleCompPath = singleFrame?.compositeImagePath ?? session.compositeImagePath
        let singleCompClip = singleFrame.flatMap { frameClips[$0.id] }
            ?? (singleCompPath == session.compositeImagePath ? compositeClip : nil)

        if options.verbosity == .compact {
            var summary = "- **Surface**: \(surface.appName) (`\(surface.surfaceKind.rawValue)`)"
            if let url = surface.web?.url {
                summary += " (`\(url)`)"
            } else if let sim = surface.simulator {
                summary += " (\(sim.deviceName), \(sim.runtime))"
            } else if !isMultiFrame,
                      let title = (frameGroups.first?.frame?.windowTitle ?? surface.windowTitle).map(singleLine),
                      !title.isEmpty,
                      !session.title.localizedCaseInsensitiveContains(title),
                      title.caseInsensitiveCompare(surface.appName) != .orderedSame {
                summary += " · \(title)"
            }
            lines.append(summary)
            if isMultiFrame {
                for group in frameGroups {
                    guard let frame = group.frame else { continue }
                    if let compRef = formatAssetRef(
                        path: frame.compositeImagePath,
                        clip: frameClips[frame.id],
                        mode: options.assetMode
                    ) {
                        lines.append("- **Composite (\(frame.id))**: \(compRef)")
                    }
                }
            } else {
                if let compositeRef = formatAssetRef(path: singleCompPath, clip: singleCompClip, mode: options.assetMode) {
                    lines.append("- **Composite**: \(compositeRef)")
                }
            }
            return lines
        }

        let pendingCount = annotationsForCounts.filter { $0.status == .pending }.count
        let ackCount = annotationsForCounts.filter { $0.status == .acknowledged }.count
        let resolvedCount = annotationsForCounts.filter { $0.status == .resolved }.count
        let firstFrame = frameGroups.first?.frame

        lines.append("```yaml")
        lines.append("schema: reticle/v1")
        lines.append("session_id: \(session.id)")
        lines.append("surface: \(surface.surfaceKind.rawValue)")
        lines.append("app: \(yamlQuote(surface.appName))")
        if let bundle = surface.bundleIdentifier, !bundle.isEmpty {
            lines.append("bundle_id: \(yamlQuote(bundle))")
        }
        if let windowTitle = surface.windowTitle {
            let trimmedWindow = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedWindow.isEmpty {
                lines.append("window: \(yamlQuote(trimmedWindow))")
            }
        }
        if let effectiveVC = (singleFrame?.viewContext ?? surface.viewContext)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !effectiveVC.isEmpty {
            lines.append("view_context: \(yamlQuote(effectiveVC))")
        }
        if let web = surface.web {
            if let url = web.url, !url.isEmpty {
                lines.append("url: \(yamlQuote(url))")
            }
            if let pageTitle = web.pageTitle, !pageTitle.isEmpty {
                lines.append("page_title: \(yamlQuote(pageTitle))")
            }
            if web.cdpConnected {
                lines.append("web_bridge: \"CDP connected\"")
            }
        }
        if let sim = surface.simulator {
            var simFields = [
                "device: \(yamlQuote(sim.deviceName))",
                "runtime: \(yamlQuote(sim.runtime))",
                "udid: \(yamlQuote(sim.udid))",
            ]
            if let screenBounds = sim.screenBoundsInWindow {
                simFields.append("viewport: \(yamlQuote(formatRect(screenBounds)))")
            }
            lines.append("simulator: { \(simFields.joined(separator: ", ")) }")
        }
        let headerBounds = firstFrame?.compositeCropBounds ?? firstFrame?.webAreaFrame ?? firstFrame?.windowBounds ?? surface.windowBounds
        let headerScale = firstFrame?.displayScale ?? surface.displayScale
        if let wb = headerBounds {
            lines.append(
                "viewport: { x: \(Int(wb.x.rounded())), y: \(Int(wb.y.rounded())), w: \(Int(wb.width.rounded())), h: \(Int(wb.height.rounded())), scale: \(formatScale(headerScale)) }"
            )
        } else {
            lines.append("scale: \(formatScale(headerScale))")
        }

        if isMultiFrame {
            lines.append("capture_mode: multi_frame")
            lines.append("frame_count: \(frameGroups.count)")
            lines.append("frozen: false")
            lines.append(
                "counts: { total: \(annotationsForCounts.count), pending: \(pendingCount), acknowledged: \(ackCount), resolved: \(resolvedCount) }"
            )
            lines.append("frames:")
            for group in frameGroups {
                guard let frame = group.frame else { continue }
                let pins = group.annotations.map { String($0.pinNumber) }.joined(separator: ", ")
                lines.append("  - id: \(frame.id)")
                lines.append("    pins: [\(pins)]")
                if let fvc = frame.viewContext?.trimmingCharacters(in: .whitespacesAndNewlines), !fvc.isEmpty {
                    lines.append("    view_context: \(yamlQuote(fvc))")
                }
                if let fwin = frame.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !fwin.isEmpty {
                    lines.append("    window: \(yamlQuote(fwin))")
                }
                if let furl = frame.url, !furl.isEmpty {
                    lines.append("    url: \(yamlQuote(furl))")
                }
                if let fvp = frame.compositeCropBounds ?? frame.webAreaFrame ?? frame.windowBounds {
                    lines.append(
                        "    viewport: { x: \(Int(fvp.x.rounded())), y: \(Int(fvp.y.rounded())), w: \(Int(fvp.width.rounded())), h: \(Int(fvp.height.rounded())), scale: \(formatScale(frame.displayScale)) }"
                    )
                }
                lines.append("    captured_at: \(yamlQuote(formatISO8601UTC(frame.capturedAt)))")
                if let fcomp = frame.compositeImagePath, !fcomp.isEmpty {
                    lines.append("    composite_path: \(yamlQuote(fcomp))")
                }
            }
            lines.append("```")
        } else {
            lines.append("capture_mode: single_frame")
            lines.append("frozen: \(session.frozen ? "true" : "false")")
            lines.append(
                "counts: { total: \(annotationsForCounts.count), pending: \(pendingCount), acknowledged: \(ackCount), resolved: \(resolvedCount) }"
            )
            if let compPath = singleCompPath, !compPath.isEmpty {
                lines.append("composite_path: \(yamlQuote(compPath))")
            }
            lines.append("```")

            if let compositeRef = formatAssetRef(path: singleCompPath, clip: singleCompClip, mode: options.assetMode) {
                lines.append("")
                lines.append("Composite: \(compositeRef)")
            }
        }

        return lines
    }

    private static func renderAnnotationLines(
        _ annotation: Annotation,
        session: AnnotationSession,
        frame: CaptureFrame?,
        isMultiFrame: Bool,
        options: MarkdownExportOptions,
        clipLookup: [Int: ClipEntry]
    ) -> [String] {
        var lines: [String] = []
        let clipEntry = annotation.clipId.flatMap { clipLookup[$0] }
        let assetRef = formatAssetRef(path: annotation.cropImagePath, clip: clipEntry, mode: options.assetMode)

        if options.verbosity == .compact {
            let targetDesc = compactTargetSummary(annotation)
            let layoutPrefix = annotation.layoutIntent != .feedback ? "[layout: \(annotation.layoutIntent.rawValue)] " : ""
            var line = "- #\(annotation.pinNumber) \(layoutPrefix)\(targetDesc) (`\(formatRect(annotation.bounds))`): \(singleLine(annotation.comment))"
            if let quoted = annotation.quotedText, !quoted.isEmpty {
                line += " | quoted: \"\(singleLine(quoted))\""
            }
            if isMultiFrame, let frameId = annotation.frameId, !frameId.isEmpty {
                line += " [\(frameId)]"
            }
            if let assetRef {
                line += " | \(assetRef)"
            }
            lines.append(line)
            if !annotation.thread.isEmpty {
                for msg in annotation.thread {
                    lines.append("  - **\(msg.author)**: \(msg.body)")
                }
            }
            return lines
        }

        var tags: [String] = []
        if annotation.status != .pending {
            tags.append(annotation.status.rawValue)
        }
        if annotation.layoutIntent != .feedback {
            tags.append("layout: \(annotation.layoutIntent.rawValue)")
        }
        let tagSegment = tags.isEmpty ? "" : " [\(tags.joined(separator: " | "))]"
        let headline = singleLine(annotation.comment)
        lines.append("### #\(annotation.pinNumber)\(tagSegment) \(headline)")

        lines.append("- id: `\(annotation.id)`")
        if let frameId = annotation.frameId, !frameId.isEmpty {
            lines.append("- frame_id: `\(frameId)`")
        }
        lines.append("- kind: `\(annotation.kind.rawValue)`")

        if let primary = annotation.targets.first {
            var targetLine = compactElementHeadline(primary)
            if let val = primary.valuePreview, !val.isEmpty {
                targetLine += " value=\(yamlQuote(singleLine(val)))"
            }
            lines.append("- target: \(targetLine)")
            if annotation.targets.count > 1 {
                lines.append("- targets_count: \(annotation.targets.count)")
                let exportWinBounds = (frame?.windowBounds ?? session.surface.windowBounds).flatMap {
                    ($0.width > 0 && $0.height > 0) ? $0 : nil
                }
                let moveDelta: (dx: Double, dy: Double)? = annotation.proposedBounds.flatMap { proposed in
                    guard !proposed.isEmpty else { return nil }
                    return (proposed.x - annotation.bounds.x, proposed.y - annotation.bounds.y)
                }
                lines.append("- selected_targets:")
                for (index, target) in annotation.targets.enumerated() {
                    var parts = [compactElementHeadline(target)]
                    if let wb = exportWinBounds {
                        let winRect = RectF(
                            x: target.screenRect.x - wb.x,
                            y: target.screenRect.y - wb.y,
                            width: target.screenRect.width,
                            height: target.screenRect.height
                        )
                        parts.append("bounds_window: `\(formatRect(winRect))`")
                    }
                    parts.append("bounds_screen: `\(formatRect(target.screenRect))`")
                    if let delta = moveDelta {
                        let shifted = RectF(
                            x: target.screenRect.x + delta.dx,
                            y: target.screenRect.y + delta.dy,
                            width: target.screenRect.width,
                            height: target.screenRect.height
                        )
                        parts.append("move_to_screen: `\(formatRect(shifted))`")
                    }
                    lines.append("  - #\(index + 1): \(parts.joined(separator: " | "))")
                }
            }
            if let id = primary.identifier, !id.isEmpty {
                lines.append("- identifier: `\(id)`")
            }
            if let css = primary.cssSelector, !css.isEmpty {
                lines.append("- css_selector: `\(css)`")
            }
            if !primary.hierarchyPath.isEmpty {
                lines.append("- hierarchy: `\(primary.hierarchyPath.joined(separator: " > "))`")
            }
            if let stack = primary.componentStack, !stack.isEmpty {
                lines.append("- components: `\(stack.joined(separator: " > "))`")
            }
            if let src = primary.sourceLocation, !src.isEmpty {
                lines.append("- source: `\(src)`")
            }
        }

        if let quoted = annotation.quotedText, !quoted.isEmpty {
            lines.append("- quoted: \(yamlQuote(singleLine(quoted)))")
        }

        if let nearby = annotation.nearbyText, !nearby.isEmpty {
            let formatted = nearby.map { "`\($0)`" }.joined(separator: " | ")
            lines.append("- nearby_text: \(formatted)")
        }

        let primaryWindowRect = annotation.targets.first?.windowRelativeRect
        let winBounds = (frame?.windowBounds ?? session.surface.windowBounds).flatMap {
            ($0.width > 0 && $0.height > 0) ? $0 : nil
        }
        let frameBounds = [frame?.compositeCropBounds, frame?.webAreaFrame, winBounds]
            .compactMap { $0 }
            .first(where: { $0.width > 0 && $0.height > 0 })

        if let fb = frameBounds {
            let frameRect = RectF(
                x: annotation.bounds.x - fb.x,
                y: annotation.bounds.y - fb.y,
                width: annotation.bounds.width,
                height: annotation.bounds.height
            )
            let zone = spatialZone(windowRect: frameRect, windowBounds: fb)
            let norm = RectF(
                x: max(0, min(1, frameRect.x / fb.width)),
                y: max(0, min(1, frameRect.y / fb.height)),
                width: max(0, min(1, frameRect.width / fb.width)),
                height: max(0, min(1, frameRect.height / fb.height))
            )
            lines.append("- zone: `\(zone)` (norm `\(formatNormalizedRect(norm))`)")
            if fb != winBounds {
                lines.append("- bounds_frame: `\(formatRect(frameRect))`")
            }
        }

        if let wb = winBounds {
            let windowRect = RectF(
                x: annotation.bounds.x - wb.x,
                y: annotation.bounds.y - wb.y,
                width: annotation.bounds.width,
                height: annotation.bounds.height
            )
            lines.append("- bounds_window: `\(formatRect(windowRect))`")
        } else if let primaryWindowRect {
            lines.append("- bounds_window: `\(formatRect(primaryWindowRect))`")
        }

        lines.append("- bounds_screen: `\(formatRect(annotation.bounds))`")

        if let proposed = annotation.proposedBounds, !proposed.isEmpty {
            let dx = Int((proposed.x - annotation.bounds.x).rounded())
            let dy = Int((proposed.y - annotation.bounds.y).rounded())
            let dxStr = dx >= 0 ? "+\(dx)" : "\(dx)"
            let dyStr = dy >= 0 ? "+\(dy)" : "\(dy)"
            lines.append("- move_delta: `dx:\(dxStr), dy:\(dyStr)`")
            if let wb = winBounds {
                let destWin = RectF(
                    x: proposed.x - wb.x,
                    y: proposed.y - wb.y,
                    width: proposed.width,
                    height: proposed.height
                )
                lines.append("- move_to_window: `\(formatRect(destWin))`")
            }
            lines.append("- move_to_screen: `\(formatRect(proposed))`")
        }

        if let dr = annotation.targets.first?.deviceNormalizedRect {
            lines.append("- Device Normalized: `\(formatNormalizedRect(dr))`")
        }

        if !annotation.thread.isEmpty {
            lines.append("- thread:")
            for msg in annotation.thread {
                let tag = msg.needsClarification ? " [needs clarification]" : ""
                lines.append("  - **\(msg.author)**\(tag): \(msg.body)")
            }
        }

        if let summary = annotation.resolutionSummary, !summary.isEmpty {
            lines.append("- resolution: \(summary)")
        }
        if let reason = annotation.dismissalReason, !reason.isEmpty {
            lines.append("- dismissed_reason: \(reason)")
        }
        if let cropPath = annotation.cropImagePath, !cropPath.isEmpty {
            lines.append("- crop_path: \(yamlQuote(cropPath))")
        }
        if let assetRef {
            lines.append("- asset: \(assetRef)")
        }

        if options.verbosity == .detailed || options.verbosity == .forensic {
            if !annotation.targets.isEmpty {
                lines.append("- **Target Elements Detail**:")
                for (index, target) in annotation.targets.enumerated() {
                    lines.append("  - **Element \(index + 1)**: \(compactElementHeadline(target))")
                    lines.append("    - Screen Rect: `\(formatRect(target.screenRect))`")
                    if let wr = target.windowRelativeRect {
                        lines.append("    - Window Relative Rect: `\(formatRect(wr))`")
                    }
                    if let dr = target.deviceNormalizedRect {
                        lines.append("    - Device Normalized Rect: `\(formatNormalizedRect(dr))`")
                    }
                    if !target.hierarchyPath.isEmpty {
                        lines.append("    - Hierarchy: `\(target.hierarchyPath.joined(separator: " > "))`")
                    }
                    if let classes = target.domClasses, !classes.isEmpty {
                        lines.append("    - DOM Classes: `\(classes.joined(separator: " "))`")
                    }
                    if let stack = target.componentStack, !stack.isEmpty {
                        lines.append("    - Component Stack: `\(stack.joined(separator: " > "))`")
                    }
                    if let src = target.sourceLocation, !src.isEmpty {
                        lines.append("    - Source: `\(src)`")
                    }
                }
            }
        }

        if options.verbosity == .forensic {
            for (index, target) in annotation.targets.enumerated() {
                if let styles = target.computedStyles, !styles.isEmpty {
                    lines.append("- **Computed Styles (Element \(index + 1))**:")
                    for key in styles.keys.sorted() {
                        if let val = styles[key] {
                            lines.append("  - `\(key)`: `\(val)`")
                        }
                    }
                }
            }
            if let jsonBlock = encodeForensicJSON(annotation) {
                lines.append("- **Forensic JSON**:")
                lines.append("```json")
                lines.append(jsonBlock)
                lines.append("```")
            }
        }

        return lines
    }

    private static func compactTargetSummary(_ annotation: Annotation) -> String {
        guard let first = annotation.targets.first else {
            return annotation.kind.rawValue
        }
        let base = compactElementHeadline(first)
        if annotation.targets.count > 1 {
            return "\(base) (+\(annotation.targets.count - 1) more)"
        }
        return base
    }

    private static func compactElementHeadline(_ target: TargetElementMeta) -> String {
        var parts: [String] = []
        if let role = target.role, !role.isEmpty {
            parts.append("`\(role)`")
        }
        if let css = target.cssSelector, !css.isEmpty {
            parts.append("`\(css)`")
        } else if let id = target.identifier, !id.isEmpty {
            parts.append("`#\(id)`")
        }
        if let label = target.label, !label.isEmpty {
            parts.append("\"\(label)\"")
        } else if let title = target.title, !title.isEmpty {
            parts.append("\"\(title)\"")
        }
        if parts.isEmpty {
            return "element"
        }
        return parts.joined(separator: " ")
    }

    private static func formatAssetRef(path: String?, clip: ClipEntry?, mode: AssetReferenceMode) -> String? {
        // A stored integer can name different pixels after the temporary index
        // is rebuilt. Only a clip supplied by this export may become a token.
        if mode == .token, let clip {
            return ClipCache.formattedOutput(for: clip, mode: .token)
        }
        guard let path, !path.isEmpty else { return nil }
        if path.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            if let clipPath = clip?.path, !clipPath.isEmpty,
               clipPath.rangeOfCharacter(from: .whitespacesAndNewlines) == nil {
                return "@\(clipPath)"
            }
            return "@\(path.replacingOccurrences(of: " ", with: "\\ "))"
        }
        return "@\(path)"
    }

    private static func formatRect(_ rect: RectF) -> String {
        "x:\(Int(rect.x.rounded())), y:\(Int(rect.y.rounded())), w:\(Int(rect.width.rounded())), h:\(Int(rect.height.rounded()))"
    }

    private static func formatNormalizedRect(_ rect: RectF) -> String {
        String(format: "x:%.3f, y:%.3f, w:%.3f, h:%.3f", rect.x, rect.y, rect.width, rect.height)
    }

    private static func formatScale(_ scale: Double) -> String {
        if scale.rounded() == scale {
            return "\(Int(scale))"
        }
        return String(format: "%.2f", scale)
    }

    private static func yamlQuote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        return "\"\(escaped)\""
    }

    private static func spatialZone(windowRect: RectF, windowBounds: RectF) -> String {
        let cx = windowRect.x + windowRect.width / 2.0
        let cy = windowRect.y + windowRect.height / 2.0
        let nx = max(0.0, min(1.0, cx / max(1.0, windowBounds.width)))
        let ny = max(0.0, min(1.0, cy / max(1.0, windowBounds.height)))

        let vZone: String
        if ny < 0.33 {
            vZone = "top"
        } else if ny > 0.67 {
            vZone = "bottom"
        } else {
            vZone = "middle"
        }

        let hZone: String
        if nx < 0.33 {
            hZone = "left"
        } else if nx > 0.67 {
            hZone = "right"
        } else {
            hZone = "center"
        }

        if vZone == "middle" && hZone == "center" {
            return "center"
        }
        return "\(vZone)-\(hZone)"
    }

    private static func formatISO8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func singleLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func encodeForensicJSON(_ annotation: Annotation) -> String? {
        let encoder = ReticleJSON.makeEncoder(prettyPrinted: false)
        guard let data = try? encoder.encode(annotation) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
