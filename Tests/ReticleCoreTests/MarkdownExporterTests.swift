import Foundation
import XCTest
@testable import ReticleCore

final class MarkdownExporterTests: XCTestCase {
    func testRemainingFrameCannotBorrowAFilteredFramesCompositeClip() {
        var session = makeWebSession()
        session.compositeImagePath = "/first.png"
        session.frames = [
            CaptureFrame(id: "first", compositeImagePath: "/first.png"),
            CaptureFrame(id: "second", compositeImagePath: "/second.png"),
        ]
        session.annotations = Array(session.annotations.prefix(2))
        session.annotations[0].frameId = "first"
        session.annotations[0].status = .dismissed
        session.annotations[1].frameId = "second"
        session.annotations[1].status = .pending
        let first = ClipEntry(id: 777, path: "/clip.png", width: 50, height: 20, sha256: "a", createdAt: 0, byteCount: 300)
        for verbosity in [OutputVerbosity.compact, .standard] {
            let text = MarkdownExporter.export(
                session: session, options: .init(verbosity: verbosity, assetMode: .token),
                compositeClip: first
            )
            XCTAssertFalse(text.contains("reticle#777"))
            XCTAssertTrue(text.contains("@/second.png"))
        }
    }

    private func makeWebSession() -> AnnotationSession {
        let surface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Dia",
            bundleIdentifier: "company.thebrowser.dia",
            pid: 9001,
            windowTitle: "Journal — Dashboard",
            windowID: 88,
            windowBounds: RectF(x: 0, y: 0, width: 1440, height: 900),
            displayScale: 2.0,
            web: WebPageMeta(
                url: "http://localhost:3000/dashboard",
                pageTitle: "Journal Dashboard",
                browserBundleID: "company.thebrowser.dia",
                cdpConnected: true
            )
        )

        let target = TargetElementMeta(
            role: "button",
            identifier: "refresh-btn",
            title: "Refresh",
            label: "Refresh holdings",
            valuePreview: "Refresh",
            cssSelector: "#refresh-btn.btn-primary",
            domClasses: ["btn-primary", "toolbar-action"],
            componentStack: ["App", "DashboardHeader", "RefreshButton"],
            sourceLocation: "src/components/DashboardHeader.tsx:42",
            computedStyles: ["display": "flex", "padding": "8px 12px"],
            hierarchyPath: ["main", "header", "div.actions", "button#refresh-btn"],
            screenRect: RectF(x: 1200, y: 64, width: 96, height: 32),
            windowRelativeRect: RectF(x: 1200, y: 64, width: 96, height: 32)
        )

        let secureTarget = TargetElementMeta(
            role: "AXSecureTextField",
            identifier: "api-secret-field",
            label: "API Key",
            valuePreview: ReticleConstants.redactedSecureFieldValue,
            hierarchyPath: ["Window", "SettingsSheet", "API Key"],
            screenRect: RectF(x: 400, y: 300, width: 240, height: 28)
        )

        let ann1 = Annotation(
            id: "ann_web_1",
            pinNumber: 1,
            sessionId: "ses_web_1",
            kind: .element,
            layoutIntent: .feedback,
            intent: .bug,
            severity: .blocking,
            status: .acknowledged,
            comment: "Spinner overlaps label on hover.",
            quotedText: "Refresh",
            bounds: target.screenRect,
            targets: [target],
            cropImagePath: "/tmp/reticle-test/crop-1.png",
            clipId: 7,
            thread: [
                ThreadMessage(
                    author: "agent",
                    body: "Should the spinner replace the icon instead of shifting text?",
                    needsClarification: true
                ),
            ]
        )

        let ann2 = Annotation(
            id: "ann_sec_2",
            pinNumber: 2,
            sessionId: "ses_web_1",
            kind: .textSelection,
            layoutIntent: .placement,
            intent: .layout,
            severity: .minor,
            status: .pending,
            comment: "Keep password masked and align helper link below field.",
            quotedText: ReticleConstants.redactedSecureFieldValue,
            bounds: secureTarget.screenRect,
            targets: [secureTarget],
            cropImagePath: "/tmp/reticle-test/crop-2.png",
            clipId: 8
        )

        return AnnotationSession(
            id: "ses_web_1",
            title: "Dia — localhost:3000",
            surface: surface,
            compositeImagePath: "/tmp/reticle-test/composite.png",
            annotations: [ann1, ann2],
            frozen: true
        )
    }

    func testCompactNativeWindowContextIsReadableAndNotRepeated() {
        var session = makeWebSession()
        session.annotations = [session.annotations[0]]
        session.title = "Fieldwork"
        session.surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS, appName: "Fieldwork", windowTitle: "Team\naccess"
        )
        let options = MarkdownExportOptions(verbosity: .compact)
        let first = MarkdownExporter.export(session: session, options: options)
        XCTAssertTrue(first.contains(" · Team access"))
        XCTAssertTrue(first.contains("Refresh holdings"))
        session.title = "Fieldwork (Team access)"
        let second = MarkdownExporter.export(session: session, options: options)
        XCTAssertEqual(second.components(separatedBy: "Team access").count, 2)
    }

    func testAllFourVerbosityLevelsAndTokenVsPathModes() {
        let session = makeWebSession()
        let clips: [Int: ClipEntry] = [
            7: ClipEntry(id: 7, path: "/tmp/reticle-clips/20261208-7.png", width: 320, height: 192, sha256: "abc", createdAt: 1, byteCount: 1000),
            8: ClipEntry(id: 8, path: "/tmp/reticle-clips/20261208-8.png", width: 608, height: 184, sha256: "def", createdAt: 1, byteCount: 1200),
        ]

        let compactPath = MarkdownExporter.export(
            session: session,
            options: MarkdownExportOptions(verbosity: .compact, assetMode: .path),
            clipLookup: clips
        )
        XCTAssertTrue(compactPath.contains("@/tmp/reticle-test/composite.png"))
        XCTAssertTrue(compactPath.contains("@/tmp/reticle-test/crop-1.png"))
        XCTAssertTrue(compactPath.contains("Spinner overlaps label on hover."))
        XCTAssertFalse(compactPath.contains("Forensic JSON"))
        XCTAssertFalse(compactPath.contains("Component Stack"))

        let standardToken = MarkdownExporter.export(
            session: session,
            options: MarkdownExportOptions(verbosity: .standard, assetMode: .token),
            clipLookup: clips
        )
        XCTAssertTrue(standardToken.contains("[reticle#7 320x192]"))
        XCTAssertTrue(standardToken.contains("[reticle#8 608x184]"))
        XCTAssertTrue(standardToken.contains("[needs clarification]"))
        XCTAssertTrue(standardToken.contains("[layout: placement]"))
        XCTAssertTrue(standardToken.contains(ReticleConstants.redactedSecureFieldValue))
        XCTAssertTrue(standardToken.contains("CDP connected"))

        let detailed = MarkdownExporter.export(
            session: session,
            options: MarkdownExportOptions(verbosity: .detailed, assetMode: .path),
            clipLookup: clips
        )
        XCTAssertTrue(detailed.contains("Target Elements Detail"))
        XCTAssertTrue(detailed.contains("DOM Classes: `btn-primary toolbar-action`"))
        XCTAssertTrue(detailed.contains("src/components/DashboardHeader.tsx:42"))
        XCTAssertFalse(detailed.contains("Forensic JSON"))

        let forensic = MarkdownExporter.export(
            session: session,
            options: MarkdownExportOptions(verbosity: .forensic, assetMode: .path),
            clipLookup: clips
        )
        XCTAssertTrue(forensic.contains("Computed Styles (Element 1)"))
        XCTAssertTrue(forensic.contains("`padding`: `8px 12px`"))
        XCTAssertTrue(forensic.contains("Forensic JSON"))
        XCTAssertTrue(forensic.contains("\"ann_web_1\""))
    }

    func testSimulatorMetadataExport() {
        let simSurface = TargetSurfaceContext(
            surfaceKind: .iosSimulator,
            appName: "Simulator",
            bundleIdentifier: "com.apple.iphonesimulator",
            windowTitle: "iPhone 16 Pro — iOS 18.2",
            windowBounds: RectF(x: 200, y: 80, width: 430, height: 932),
            displayScale: 2.0,
            simulator: SimulatorMeta(
                udid: "11111111-2222-3333-4444-555555555555",
                deviceName: "iPhone 16 Pro",
                runtime: "iOS 18.2",
                screenBoundsInWindow: RectF(x: 18, y: 54, width: 393, height: 852)
            )
        )
        let target = TargetElementMeta(
            role: "AXButton",
            label: "Checkout",
            hierarchyPath: ["Window", "CartView", "Checkout"],
            screenRect: RectF(x: 240, y: 800, width: 350, height: 50),
            deviceNormalizedRect: RectF(x: 0.056, y: 0.782, width: 0.891, height: 0.059)
        )
        let ann = Annotation(
            id: "ann_sim_1",
            pinNumber: 1,
            sessionId: "ses_sim_1",
            kind: .element,
            intent: .change,
            severity: .important,
            comment: "Raise CTA above home indicator.",
            bounds: target.screenRect,
            targets: [target]
        )
        let session = AnnotationSession(
            id: "ses_sim_1",
            title: "iPhone 16 Pro (iOS 18.2)",
            surface: simSurface,
            annotations: [ann]
        )

        let md = MarkdownExporter.export(session: session, options: MarkdownExportOptions(verbosity: .standard))
        XCTAssertTrue(md.contains("ios_simulator"))
        XCTAssertTrue(md.contains("iPhone 16 Pro (iOS 18.2)"))
        XCTAssertTrue(md.contains("11111111-2222-3333-4444-555555555555"))
        XCTAssertTrue(md.contains("Device Normalized"))
        XCTAssertTrue(md.contains("x:0.056, y:0.782"))
    }

    func testDeriveTitleDeduplicatesMatchingAppAndWindowTitle() {
        let sameTitle = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            bundleIdentifier: "com.example.journal",
            windowTitle: "Journal"
        )
        XCTAssertEqual(AnnotationSession.deriveTitle(from: sameTitle), "Journal")

        let caseInsensitiveMatch = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            bundleIdentifier: "com.example.journal",
            windowTitle: " journal "
        )
        XCTAssertEqual(AnnotationSession.deriveTitle(from: caseInsensitiveMatch), "Journal")

        let distinctWindow = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            bundleIdentifier: "com.example.journal",
            windowTitle: "Settings"
        )
        XCTAssertEqual(AnnotationSession.deriveTitle(from: distinctWindow), "Journal · Settings")
    }

    func testMachineFirstYAMLHeaderSpatialZonesQuotedPathsAndNearbyText() {
        var session = makeWebSession()
        session.compositeImagePath = "/tmp/Application Support/Reticle/composite.png"
        session.annotations[0].nearbyText = ["Total Value", "$10.19"]

        let md = MarkdownExporter.export(session: session, options: MarkdownExportOptions(verbosity: .standard))

        XCTAssertTrue(md.contains("schema: reticle/v1"))
        XCTAssertTrue(md.contains("capture_mode: single_frame"))
        XCTAssertTrue(md.contains("composite_path: \"/tmp/Application Support/Reticle/composite.png\""))
        XCTAssertTrue(md.contains("\nComposite: @/tmp/Application\\ Support/Reticle/composite.png\n"))
        XCTAssertTrue(md.contains("### #1 [acknowledged] Spinner overlaps label on hover."))
        XCTAssertFalse(md.contains("[pending |"))
        XCTAssertFalse(md.contains("change | important"))
        XCTAssertTrue(md.contains("- nearby_text: `Total Value` | `$10.19`"))
        XCTAssertTrue(md.contains("- zone: `top-right` (norm `x:0.833, y:0.071, w:0.067, h:0.036`)"))
        XCTAssertTrue(md.contains("- bounds_window: `x:1200, y:64, w:96, h:32`"))
        XCTAssertTrue(md.contains("- bounds_screen: `x:1200, y:64, w:96, h:32`"))
        XCTAssertTrue(md.hasSuffix("\n"))

        let clip = ClipEntry(id: 99, path: "/tmp/reticle-clips/20261209-99.png", width: 1440, height: 900, sha256: "abc", createdAt: 1, byteCount: 100)
        let mdWithClip = MarkdownExporter.export(
            session: session,
            options: MarkdownExportOptions(verbosity: .standard),
            compositeClip: clip
        )
        XCTAssertTrue(mdWithClip.contains("composite_path: \"/tmp/Application Support/Reticle/composite.png\""))
        XCTAssertTrue(mdWithClip.contains("\nComposite: @/tmp/reticle-clips/20261209-99.png\n"))

        // #2 has nearbyText == nil and a region-level placement layout intent
        XCTAssertTrue(md.contains("### #2 [layout: placement] Keep password masked and align helper link below field."))
        XCTAssertEqual(md.components(separatedBy: "- nearby_text:").count - 1, 1)
    }

    func testMultiFrameExportGroupsPinsEmitsViewContextAndEndsWithNewline() {
        var session = makeWebSession()
        session.surface.viewContext = "Balances / Overview"
        session.frames = [
            CaptureFrame(
                id: "frame_1",
                rawImagePath: "/tmp/Application Support/Reticle/freeze_1.png",
                compositeImagePath: "/tmp/Application Support/Reticle/comp_1.png",
                imageOriginPoints: .zero,
                displayScale: 2.0,
                windowBounds: RectF(x: 0, y: 0, width: 1440, height: 900),
                webAreaFrame: RectF(x: 0, y: 60, width: 1440, height: 840),
                url: "https://layout.example/#hero",
                pageTitle: "Folio Hero",
                windowTitle: "Folio",
                viewContext: "Balances / Margin"
            ),
            CaptureFrame(
                id: "frame_2",
                rawImagePath: "/tmp/Application Support/Reticle/freeze_2.png",
                compositeImagePath: "/tmp/Application Support/Reticle/comp_2.png",
                imageOriginPoints: .zero,
                displayScale: 2.0,
                windowBounds: RectF(x: 0, y: 0, width: 1440, height: 900),
                webAreaFrame: RectF(x: 0, y: 60, width: 1440, height: 840),
                url: "https://layout.example/#proof",
                pageTitle: "Folio Proof",
                windowTitle: "Folio",
                viewContext: "Overview"
            ),
        ]
        session.annotations[0].frameId = "frame_1"
        session.annotations[1].frameId = "frame_1"

        var ann3 = session.annotations[0]
        ann3.id = "ann_web_3"
        ann3.pinNumber = 3
        ann3.frameId = "frame_2"
        ann3.comment = "Check proof canvas alignment."
        session.annotations.append(ann3)

        let frameClips: [String: ClipEntry] = [
            "frame_1": ClipEntry(id: 10, path: "/tmp/reticle-clips/f1.png", width: 1440, height: 840, sha256: "f1", createdAt: 1, byteCount: 100),
            "frame_2": ClipEntry(id: 11, path: "/tmp/reticle-clips/f2.png", width: 1440, height: 840, sha256: "f2", createdAt: 1, byteCount: 100),
        ]

        let md = MarkdownExporter.export(
            session: session,
            options: MarkdownExportOptions(verbosity: .standard),
            frameClips: frameClips
        )

        XCTAssertTrue(md.contains("capture_mode: multi_frame"))
        XCTAssertTrue(md.contains("frame_count: 2"))
        XCTAssertTrue(md.contains("frozen: false"))
        XCTAssertTrue(md.contains("  - id: frame_1\n    pins: [1, 2]\n    view_context: \"Balances / Margin\""))
        XCTAssertTrue(md.contains("  - id: frame_2\n    pins: [3]\n    view_context: \"Overview\""))
        XCTAssertTrue(md.contains("## Frame frame_1 (pins #1, #2) · Balances / Margin"))
        XCTAssertTrue(md.contains("\nComposite: @/tmp/reticle-clips/f1.png\n"))
        XCTAssertTrue(md.contains("## Frame frame_2 (pins #3) · Overview"))
        XCTAssertTrue(md.contains("\nComposite: @/tmp/reticle-clips/f2.png\n"))
        XCTAssertTrue(md.contains("- frame_id: `frame_1`"))
        XCTAssertTrue(md.contains("- frame_id: `frame_2`"))
        XCTAssertTrue(md.hasSuffix("\n"))

        let singleAnnMD = MarkdownExporter.export(annotation: ann3, session: session)
        XCTAssertTrue(singleAnnMD.hasSuffix("\n"))

        let pendingMD = MarkdownExporter.exportAllPending(sessions: [session])
        XCTAssertTrue(pendingMD.hasSuffix("\n"))
    }

    func testTextSelectionBoundsWindowAndBoundsFrameUseAnnotationBoundsNotClippedTarget() {
        let winBounds = RectF(x: 0, y: 33, width: 1512, height: 949)
        let cropBounds = RectF(x: 10, y: 83, width: 1492, height: 889)
        let surface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 42,
            windowTitle: "Folio",
            windowID: 7,
            windowBounds: winBounds,
            displayScale: 2.0,
            web: WebPageMeta(url: "http://127.0.0.1:8000/", pageTitle: "Folio", cdpConnected: true)
        )
        let clippedTarget = TargetElementMeta(
            role: "AXImage",
            cssSelector: "#outcomes img.plate-img",
            screenRect: RectF(x: 200, y: 83, width: 687, height: 1),
            windowRelativeRect: RectF(x: 200, y: 50, width: 687, height: 1)
        )
        let ann1 = Annotation(
            id: "ann_1",
            pinNumber: 1,
            sessionId: "ses_coords",
            kind: .textSelection,
            comment: "Redesign footer",
            quotedText: "Verify the exact binary you ship.",
            bounds: RectF(x: 197, y: 589, width: 1096, height: 150),
            targets: [clippedTarget],
            frameId: "frame_1"
        )
        let ann2 = Annotation(
            id: "ann_2",
            pinNumber: 2,
            sessionId: "ses_coords",
            kind: .region,
            comment: "Hero check",
            bounds: RectF(x: 100, y: 120, width: 200, height: 100),
            targets: [],
            frameId: "frame_2"
        )
        let session = AnnotationSession(
            id: "ses_coords",
            title: "Arc — 127.0.0.1:8000",
            surface: surface,
            frames: [
                CaptureFrame(
                    id: "frame_1",
                    compositeImagePath: "/tmp/reticle-clips/f1.png",
                    displayScale: 2.0,
                    windowBounds: winBounds,
                    webAreaFrame: RectF(x: 0, y: 60, width: 1512, height: 922),
                    compositeCropBounds: cropBounds
                ),
                CaptureFrame(
                    id: "frame_2",
                    compositeImagePath: "/tmp/reticle-clips/f2.png",
                    displayScale: 2.0,
                    windowBounds: winBounds,
                    webAreaFrame: cropBounds,
                    compositeCropBounds: cropBounds
                ),
            ],
            annotations: [ann1, ann2],
            frozen: false
        )

        let md = MarkdownExporter.export(session: session, options: MarkdownExportOptions(verbosity: .standard))
        XCTAssertTrue(md.contains("\nviewport: { x: 10, y: 83, w: 1492, h: 889, scale: 2 }\n"))
        XCTAssertTrue(md.contains("    viewport: { x: 10, y: 83, w: 1492, h: 889, scale: 2 }\n"))
        XCTAssertTrue(md.contains("- zone: `center` (norm `x:0.125, y:0.569, w:0.735, h:0.169`)"))
        XCTAssertTrue(md.contains("- bounds_frame: `x:187, y:506, w:1096, h:150`"))
        XCTAssertTrue(md.contains("- bounds_window: `x:197, y:556, w:1096, h:150`"))
        XCTAssertTrue(md.contains("- bounds_screen: `x:197, y:589, w:1096, h:150`"))
        XCTAssertFalse(md.contains("x:200, y:50, w:687, h:1"))
    }

    func testCleanPendingHeadingAndLayoutRearrangeMoveFieldsExport() {
        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            windowTitle: "Overview",
            windowBounds: RectF(x: 100, y: 50, width: 1200, height: 800),
            displayScale: 2.0
        )
        let pendingAnn = Annotation(
            id: "ann_clean_1",
            pinNumber: 1,
            sessionId: "ses_clean",
            kind: .element,
            status: .pending,
            comment: "Bump title contrast",
            bounds: RectF(x: 140, y: 90, width: 180, height: 28)
        )
        let moveAnn = Annotation(
            id: "ann_move_2",
            pinNumber: 2,
            sessionId: "ses_clean",
            kind: .element,
            layoutIntent: .rearrange,
            status: .pending,
            comment: "Move CTA beside filter",
            bounds: RectF(x: 200, y: 180, width: 120, height: 34),
            proposedBounds: RectF(x: 340, y: 144, width: 120, height: 34)
        )
        let session = AnnotationSession(
            id: "ses_clean",
            title: "Journal — Overview",
            surface: surface,
            annotations: [pendingAnn, moveAnn]
        )

        let md = MarkdownExporter.export(session: session, options: MarkdownExportOptions(verbosity: .standard))
        XCTAssertTrue(md.contains("### #1 Bump title contrast"))
        XCTAssertFalse(md.contains("[pending"))
        XCTAssertFalse(md.contains("change"))
        XCTAssertFalse(md.contains("important"))
        XCTAssertTrue(md.contains("### #2 [layout: rearrange] Move CTA beside filter"))
        XCTAssertTrue(md.contains("- move_delta: `dx:+140, dy:-36`"))
        XCTAssertTrue(md.contains("- move_to_window: `x:240, y:94, w:120, h:34`"))
        XCTAssertTrue(md.contains("- move_to_screen: `x:340, y:144, w:120, h:34`"))

        let compact = MarkdownExporter.export(session: session, options: MarkdownExportOptions(verbosity: .compact))
        XCTAssertTrue(compact.contains("- #1 element (`x:140, y:90, w:180, h:28`): Bump title contrast"))
        XCTAssertTrue(compact.contains("- #2 [layout: rearrange] element (`x:200, y:180, w:120, h:34`): Move CTA beside filter"))
    }

    func testStandardExportListsAllSelectedMultiTargetsWithMoveCoordinates() {
        let surface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            windowBounds: RectF(x: 0, y: 40, width: 1440, height: 860),
            displayScale: 2.0
        )
        let first = TargetElementMeta(
            role: "AXHeading",
            title: "Card A",
            cssSelector: "#guarantees > div.card-a",
            screenRect: RectF(x: 100, y: 300, width: 240, height: 32)
        )
        let second = TargetElementMeta(
            role: "AXHeading",
            title: "Card C",
            cssSelector: "#guarantees > div.card-c",
            screenRect: RectF(x: 700, y: 300, width: 240, height: 32)
        )
        let union = first.screenRect.union(second.screenRect)
        let moved = RectF(x: union.x + 20, y: union.y - 80, width: union.width, height: union.height)
        let ann = Annotation(
            id: "ann_multi_1",
            pinNumber: 1,
            sessionId: "ses_multi",
            kind: .multiElement,
            layoutIntent: .rearrange,
            comment: "Move these two headings up",
            bounds: union,
            targets: [first, second],
            proposedBounds: moved
        )
        let session = AnnotationSession(
            id: "ses_multi",
            title: "Arc — Guarantees",
            surface: surface,
            annotations: [ann]
        )
        let md = MarkdownExporter.export(session: session, options: MarkdownExportOptions(verbosity: .standard))
        XCTAssertTrue(md.contains("- targets_count: 2"))
        XCTAssertTrue(md.contains("- selected_targets:"))
        XCTAssertTrue(md.contains("#guarantees > div.card-a"))
        XCTAssertTrue(md.contains("#guarantees > div.card-c"))
        XCTAssertTrue(md.contains("move_to_screen: `x:120, y:220, w:240, h:32`"))
        XCTAssertTrue(md.contains("move_to_screen: `x:720, y:220, w:240, h:32`"))
    }
}
