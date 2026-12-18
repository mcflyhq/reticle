import AppKit
import SwiftUI
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

/// Optional 30 fps replay. The clock, pointer and target app are synthetic. Only views owned
/// by this test are sampled, with no screen capture, global events or user session data.
/// Set RETICLE_UI_FRAMES to an empty directory to save the sample window and numbered frames.
@MainActor
final class OffscreenRecording {
    private let folder: URL
    private let host: OffscreenSession
    private let viewport: CGRect
    private let target: CGImage
    private var receiver: NSView?
    private var timing = "Simulated input at 30 fps, no wall-clock latency measurements\nframe\tseconds\tevent\n"

    init?(host: OffscreenSession, viewport: CGRect) throws {
        guard let path = ProcessInfo.processInfo.environment["RETICLE_UI_FRAMES"], !path.isEmpty else { return nil }
        self.folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.host = host
        self.viewport = CGRect(x: viewport.minX, y: host.canvas.bounds.height - viewport.maxY,
                               width: viewport.width, height: viewport.height)
        let window = NSWindow(contentRect: viewport, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        defer { window.close() }
        let app = NSHostingView(rootView: Fieldwork().frame(width: viewport.width, height: viewport.height))
        window.contentView = app
        window.layoutIfNeeded()
        target = try Self.bitmap(app)
        // The MCP example starts with the same window, before the overlay appears.
        try writePNG(target, named: "fieldwork.png")
    }

    private static func bitmap(_ view: NSView) throws -> CGImage {
        view.layoutSubtreeIfNeeded()
        let size = view.bounds.size
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return try XCTUnwrap(rep.cgImage)
    }

    func showReceiver(_ window: NSWindow) throws {
        window.layoutIfNeeded()
        receiver = try XCTUnwrap(window.contentView?.superview)
    }

    func capture(
        _ frame: Int, event: String?, pointer: CGPoint, cursor: NSCursor,
        editor: CGRect?, motion: ComposerMotion?, elapsed: TimeInterval
    ) throws {
        if let event { timing += "\(frame)\t\(Double(frame) / 30)\t\(event)\n" }
        let bounds = host.canvas.bounds
        let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(bounds.width * 2), height: Int(bounds.height * 2),
                                         bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.scaleBy(x: 2, y: 2)
        ctx.setFillColor(CGColor(red: 0.73, green: 0.78, blue: 0.83, alpha: 1))
        ctx.fill(bounds)
        func drawWindow(_ image: CGImage, frame: CGRect, opacity: CGFloat = 1) {
            ctx.saveGState()
            ctx.setAlpha(opacity)
            ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 17,
                          color: CGColor(gray: 0.05, alpha: 0.26))
            ctx.draw(image, in: frame)
            ctx.restoreGState()
        }
        drawWindow(target, frame: viewport)
        ctx.draw(try Self.bitmap(host.canvas), in: bounds)
        if let editor {
            // No presentation clock runs on an unpresented panel. Sample the same
            // motion function used to construct the shipping layer's keyframes.
            let pose = motion?.sample(at: elapsed) ?? (offset: .zero, opacity: 1)
            let frame = editor.offsetBy(dx: pose.offset.x, dy: pose.offset.y)
            drawWindow(try Self.bitmap(XCTUnwrap(host.composer.contentView)), frame: frame, opacity: pose.opacity)
        }
        if let receiver {
            let frame = CGRect(origin: CGPoint(x: bounds.midX - receiver.bounds.midX, y: 128), size: receiver.bounds.size)
            drawWindow(try Self.bitmap(receiver), frame: frame)
        }
        let tools = try XCTUnwrap(host.toolbar.contentView)
        let bar = CGRect(origin: CGPoint(x: bounds.midX - tools.bounds.midX, y: 22), size: tools.bounds.size)
        drawWindow(try Self.bitmap(tools), frame: bar)
        // Some headless AppKit hosts don't provide a cursor image through WindowServer.
        let mark = cursor.image
        if let image = mark.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let location = CGPoint(x: pointer.x - cursor.hotSpot.x,
                                   y: bounds.height - pointer.y - mark.size.height + cursor.hotSpot.y)
            ctx.draw(image, in: CGRect(origin: location, size: mark.size))
        } else {
            let cross = cursor == .crosshair
            let symbol = cross ? "plus" : (cursor == .pointingHand ? "hand.point.up.left.fill" : "cursorarrow")
            let icon = try XCTUnwrap(NSImage(systemSymbolName: symbol, accessibilityDescription: nil))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            icon.draw(in: CGRect(x: pointer.x - (cross ? 9 : 0), y: bounds.height - pointer.y - (cross ? 9 : 18),
                                 width: cross ? 18 : 13, height: 18))
            NSGraphicsContext.restoreGraphicsState()
        }
        try writePNG(XCTUnwrap(ctx.makeImage()), named: String(format: "%04d.png", frame))
    }

    private func writePNG(_ image: CGImage, named name: String) throws {
        let bitmap = NSBitmapImageRep(cgImage: image)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: folder.appendingPathComponent(name))
    }

    func finish(note: String, markdown: String) throws {
        try timing.write(to: folder.appendingPathComponent("timeline.tsv"), atomically: true, encoding: .utf8)
        try note.write(to: folder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        try markdown.write(to: folder.appendingPathComponent("feedback.md"), atomically: true, encoding: .utf8)
    }
}

/// A deliberately undersized Invite button gives the note a concrete, repeatable target.
private struct Fieldwork: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ForEach([Color.red, .yellow, .green], id: \.self) { color in
                    Circle().fill(color).frame(width: 12, height: 12)
                }
                Text("Fieldwork").fontWeight(.semibold).padding(.leading, 12)
                Spacer()
                Image(systemName: "sidebar.right").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20).frame(height: 46).background(Color(white: 0.97))
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text("Team access").font(.system(size: 21, weight: .semibold)).frame(height: 32)
                HStack(spacing: 12) {
                    TextField("Email address", text: .constant("ana@example.com"))
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                    Button {} label: {
                        Text("Invite").fontWeight(.medium).foregroundStyle(.white)
                            .frame(width: 76, height: 20).background(Color.blue, in: .rect(cornerRadius: 6))
                    }.buttonStyle(.plain).frame(width: 108)
                }.frame(height: 42)
                Text("Members").fontWeight(.medium).foregroundStyle(.secondary)
                    .padding(.top, 25).padding(.bottom, 10)
                row("NS", "Nora Stone", "Owner", .indigo)
                row("AR", "Alex Rivera", "Editor", .teal)
                row("JK", "Jules Kim", "Editor", .orange)
            }.padding(24)
            Spacer(minLength: 0)
        }
        .background(.white).clipShape(RoundedRectangle(cornerRadius: 14))
        .environment(\.colorScheme, .light)
    }

    private func row(_ initials: String, _ name: String, _ role: String, _ color: Color) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Text(initials).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(color).frame(width: 30, height: 30).background(color.opacity(0.12), in: Circle())
                Text(name)
                Spacer()
                Text(role).foregroundStyle(.secondary)
            }.frame(height: 56)
        }
    }
}
