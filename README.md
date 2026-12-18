<img src="assets/reticle-mark.svg" width="64" align="right" alt="">

# Reticle

Pin feedback to a Mac app, a website (including localhost), or iOS Simulator. Paste Markdown into your terminal or let a coding agent watch for pins over MCP.

[Download for Mac](https://usereticle.app/downloads/Reticle-0.1.10.dmg) · [Demo](https://usereticle.app/#workbench) · [Build locally](#build-from-source)

```sh
brew install mcflyhq/tap/reticle &&
  open -a Reticle
```

Free for Apple silicon and Intel Macs running macOS 14 or later. No account required.

![Reticle’s toolbar and a note on the Invite button asking to match the height of the email field.](assets/annotating.png)

## What the agent sees

Press **⇧⌘A** over a window. Click a control or drag around an area, type your note, and press Return. Choose **Copy** in the toolbar to put the Markdown on your clipboard.

The screenshot and the Markdown below come from [the same UI test](Tests/UI/PinInteractionTests.swift). To get this shorter format, open the gear menu and choose **Compact** under **Output Detail** before copying.

```markdown
# Reticle Visual Feedback: Fieldwork · Team access

- **Surface**: Fieldwork (`native_macos`)

- #1 region (`x:670, y:147, w:92, h:34`): Make the Invite button as tall as the email field.
```

Press **M** to select several controls for one note. Press **L** and drag to suggest a layout change. Reticle records the horizontal and vertical offsets in points. The control stays where it is.

For live windows, Accessibility identifies controls and Screen Recording captures the pixels. To try Reticle without either permission, open [the sample image](examples/fieldwork.png) with **Annotate Image…** in the menu bar.

## Connect a coding agent

If you installed with Homebrew, run this once and restart Codex.

```sh
reticle setup-mcp --client codex
```

If you installed from the disk image, use `/Applications/Reticle.app/Contents/SharedSupport/bin/reticle` in place of `reticle`.

Replace `codex` with `claude` for Claude Code or `cursor` for Cursor. Add `--dry-run` to preview the change.

> Watch for new Reticle pins in Safari. Ask questions on the pin. Once you’ve verified a fix, mark the pin resolved and tell me what changed.

Open **Review Feedback…** to answer questions. Reticle saves pins locally. A connected agent can read [notes, URLs, and screenshots](SECURITY.md#what-a-pin-can-reveal) and may send them to its provider.

## Build from source

Open [Reticle.xcodeproj](Reticle.xcodeproj/) in Xcode and run the **Reticle** scheme on your Mac. You’ll need Swift 6. The Swift package has no external dependencies.

To build the app with its CLI and MCP server from Terminal, run both commands from the project root.

```sh
make app
open '.build/Reticle Dev.app'
```

Reticle Dev has its own pin store, bundle identifier, and `reticle-dev` MCP registration. Quit the installed app first if it already owns **⇧⌘A**. Local builds use ad hoc signing, so macOS may ask for permissions again after a rebuild.

```sh
make test
make demo
```

The [demo](examples/watch.py) uses Python 3.9 or later and a temporary store. It pins the sample image with the CLI, reads the pin over MCP, and sends a scripted reply. You don’t need an agent or API key.

```text
Pin #1   Make the Invite button as tall as the email field.
Reply    Should the button stay the same width?
Status   pending → acknowledged
```

## Where to start in the code

The [overlay](Sources/ReticleApp/OverlayCanvasView.swift) is an AppKit `NSPanel` with an `NSView` for drawing pins and handling pointer events. The review and setup windows host SwiftUI views.

Open the **Reply to a pin** preview in [ReviewPane.swift](Sources/ReticleApp/ReviewPane.swift) and answer the question from the demo. [OnboardingView.swift](Sources/ReticleApp/OnboardingView.swift) shows what happens after a relaunch. Both previews use sample data.

[How pins follow scrolling content](docs/HowPinsWork.md#scrolling) · [How replies reach the app](docs/HowPinsWork.md#replies)

## License

The [Mac app](APP-LICENSE.txt) is free to use on any project, including client work.

The developer build of Reticle 0.1.10 is source-available under the [Reticle Source License](LICENSE). You can build and modify it privately. Redistribution of covered code requires permission. [Earlier licenses and third-party notices](THIRD-PARTY-NOTICES.txt) still apply to the materials they cover.
