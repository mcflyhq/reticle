import AppKit
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class ToolbarTests: XCTestCase {
    func testCompactPreferenceFollowsTargetAndPhysicalScreen() {
        XCTAssertTrue(ToolbarSize.automatic.usesCompactLayout(targetWidth: 390, screenWidth: 1440))
        XCTAssertFalse(ToolbarSize.automatic.usesCompactLayout(targetWidth: 700, screenWidth: 1440))
        XCTAssertFalse(ToolbarSize.full.usesCompactLayout(targetWidth: 390, screenWidth: 1440))
        XCTAssertTrue(ToolbarSize.full.usesCompactLayout(targetWidth: 390, screenWidth: 500))
    }

    @MainActor
    func testScrollHintDoesNotRenameInteractForVoiceOver() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        for mode in [OverlayMode.region, .cursor, .text] {
            let state = ToolbarViewState(
                appName: "Fieldwork", appIcon: nil, mode: mode, frozen: false, markersHidden: false,
                verbosity: .standard, markerColor: .blue, clearAfterCopy: false, clickMarkerToDelete: false,
                singleKeyShortcutsEnabled: true, annotationCount: 0, copyableCount: 0,
                allPermissionsGranted: false, compact: false
            )
            host.tools.applyState(state, animatedMode: false)
            let control = try host.tools.button("Interact with App")
            let help = try XCTUnwrap(control.accessibilityHelp())
            XCTAssertTrue(help.contains("Shortcut 1"))
            XCTAssertEqual(help.contains("Hold Option"), mode != .cursor)
        }
    }

    @MainActor
    func testToolsRemainReachableAfterResizing() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let tools = host.tools
        let labels: [OverlayMode: (full: String, compact: String)] = [
            .cursor: ("Interact with App", "Interact"), .element: ("Inspect Element", "Inspect"),
            .multiSelect: ("Multi-Select", "Group"), .text: ("Select Text", "Text"),
            .region: ("Capture Area", "Area"), .layout: ("Layout Move & Place", "Layout"),
        ]
        // Exercise both transitions on the same view, including an all-dismissed session.
        var fullButtons: [NSButton] = []
        for compact in [false, true, false] {
            for mode in OverlayMode.allCases {
                for count in [0, 1, 9, 12, 12_345] {
                    let state = ToolbarViewState(
                        appName: "Fieldwork", appIcon: nil, mode: mode, frozen: true, markersHidden: true,
                        verbosity: .standard, markerColor: .blue, clearAfterCopy: false, clickMarkerToDelete: false,
                        singleKeyShortcutsEnabled: false, annotationCount: count + 1, copyableCount: count,
                        allPermissionsGranted: true, compact: compact
                    )
                    tools.applyState(state, animatedMode: false)
                    host.toolbar.layoutIfNeeded()
                    tools.layoutSubtreeIfNeeded()
                    let buttons = tools.controls(of: NSButton.self)
                    XCTAssertEqual(host.toolbar.frame.width, compact ? 343 : 548, accuracy: 0.5)
                    XCTAssertEqual(buttons.count, compact ? 6 : 13)
                    let names = try XCTUnwrap(labels[mode])
                    let choice = try tools.button(compact ? "Change tool, \(names.compact)" : names.full)
                    XCTAssertNil(choice.accessibilityHelp())
                    if !compact { fullButtons = buttons }
                    let selected = try XCTUnwrap(fullButtons.first { $0.accessibilityLabel() == names.full })
                    XCTAssertTrue(selected.isAccessibilitySelected())
                    XCTAssertNil(selected.accessibilityHelp())
                    let clear = try XCTUnwrap(fullButtons.first { $0.accessibilityLabel() == "Clear all pins" })
                    XCTAssertTrue(clear.isEnabled)
                    XCTAssertEqual(clear.isHidden, compact)
                    let copy = try tools.button(count == 1 ? "Copy 1 pin" : "Copy \(count) pins")
                    XCTAssertEqual(copy.isEnabled, count > 0)
                    for button in buttons {
                        XCTAssertFalse((button.accessibilityLabel() ?? "").isEmpty)
                        let box = button.convert(button.bounds, to: tools)
                        XCTAssertTrue(tools.bounds.contains(box))
                        XCTAssertGreaterThanOrEqual(box.height, 32)
                        let hit = tools.hitTest(NSPoint(x: box.midX, y: box.midY))
                        XCTAssertTrue(hit === button, "Missed \(button.accessibilityLabel() ?? "")")
                    }
                }
            }
        }
    }
}
