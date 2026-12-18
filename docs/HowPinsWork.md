# How pins work

The Invite button in the [README](../README.md) is in a SwiftUI view called [Fieldwork](../Tests/UI/OffscreenRecording.swift). Its height is deliberately set to 20 points. [PinInteractionTests](../Tests/UI/PinInteractionTests.swift) drags a rectangle around it, types the note into Reticle’s composer, presses Return, and pastes the resulting Markdown into an offscreen text view.

That test supplies the target window. On a real desktop, [TargetPipeline](../Sources/ReticleInspect/TargetPipeline.swift) finds the window and inspects what’s under the pointer. The two paths meet at [AnnotationDraft](../Sources/ReticleApp/AnnotationDraft.swift).

## Scrolling

Imagine pinning a toolbar button and a row in a list. Scroll the list up 80 points. The row should move 80 points, the toolbar should stay still, and both pins should still refer to the original screenshot.

Reticle keeps the captured bounds on the annotation. The [overlay](../Sources/ReticleApp/OverlayCoordinator.swift) computes a separate rectangle for drawing. Look for `projectedAnnotationsForActiveCanvas()`.

The tricky part is timing. Wheel events arrive before macOS Accessibility necessarily reports a new frame. If you apply the wheel movement, then add the full measured change, the pin jumps twice.

[ScrollProjection.swift](../Sources/ReticleInspect/ScrollProjection.swift) handles this in 3 steps.

1. `advanceForWheel` predicts the position between Accessibility samples.
2. `classifyDirectAnchorFrame` checks the new observation. A row clipped at the top of a list can look shorter. A sticky header can stop moving, then start again.
3. `stepDirectAnchorTracking` reconciles the measurement with movement already in flight. If a single control is unreliable, `solveConsensusContentShift` estimates document movement from other visible elements.

Input routing is a separate problem. A two-finger gesture can start before the first scroll event. [LiveWheelTests](../Tests/UI/LiveWheelTests.swift) covers which window receives it and when the overlay takes the pointer back. [TargetPipelineTests](../Tests/ReticleInspectTests/TargetPipelineTests.swift) covers what happens to the pins.

## Replies

The app and the MCP server run in separate processes. They share an [annotation store](../Sources/ReticleCore/AnnotationStore.swift). Each change gets an event sequence number. A client can resume from that number even if two changes share a timestamp.

The [example client](../examples/watch.py) reads the current sequence **before** the CLI writes a sample pin. It then passes that sequence as `sinceSeq` to `reticle_watch_annotations`. This deliberately exercises the gap between creating a pin and starting a watch.

When the client calls `reticle_reply` with `needsClarification`, the [MCP handler](../Sources/ReticleMCPCore/MCPHandlers.swift) adds the question to the pin’s thread. A pending pin becomes acknowledged. Open [ReviewPane.swift](../Sources/ReticleApp/ReviewPane.swift) in Xcode to see the reply editor with the same question.

[FeedbackReview](../Sources/ReticleApp/FeedbackReview.swift) holds a snapshot of the pins you selected. If an agent changes a pin while you’re deciding what to copy, the clipboard still matches the preview. Deselecting a pin also removes the shared composite image from that export. Otherwise the excluded feedback could still be visible in the screenshot.

To see a real pin arrive, run `make app`, open `.build/Reticle Dev.app`, then start the watcher.

```sh
python3 examples/watch.py --app Safari --dev-store
```

Add a pin in Safari within 30 seconds. The watcher prints the note and exits. It leaves the pin pending. The `--dev-store` flag reads Reticle Dev’s saved pins. Without it, the script creates a temporary store and prints the paths a second terminal can use.

## Follow it in a debugger

Run these from the project root on a Mac with a logged-in desktop session.

```sh
swift test --filter TargetPipelineTests.testTrueFixedHeaderRemainsStationaryAcrossDeepScroll
swift test --filter AgentHandoffTests.testOverlayToWatchingAgentAndBack
```

The second test starts the actual `reticle-mcp` executable. Set breakpoints in `saveNewAnnotation`, `AnnotationStore.apply`, and `FeedbackReview.receive` to follow the same pin ID through the overlay, store, and review window. Attach to the server process for the breakpoint inside `apply`.

The shared Xcode project is checked in. If you change targets or add files, update [project.yml](../project.yml) as needed and run `xcodegen generate` from the root with [XcodeGen](https://github.com/yonaskolb/XcodeGen).
