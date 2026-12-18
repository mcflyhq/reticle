import AppKit

@MainActor
final class ReticleUpdater: NSObject {
    // A background offer can wait for an idle app. An explicit install only
    // needs to wait for work that a restart would interrupt or discard.
    enum Activity: Equatable {
        case idle, viewing
        case annotating, savingPins, unsavedPins, image, reply, sampleNote, filePicker, restarting

        var allowsScheduledOffer: Bool { self == .idle }

        var relaunchWarning: (title: String, action: String)? {
            switch self {
            case .idle, .viewing:
                nil
            case .annotating:
                ("Finish your annotation first", "Save your pins or dismiss the annotation overlay.")
            case .savingPins:
                ("Reticle is saving your pins", "Wait for the save to finish.")
            case .unsavedPins:
                ("Some pins haven’t been saved", "Retry saving your pins from the Reticle menu.")
            case .image:
                ("Finish working on your image", "Save or copy your changes and close the image editor.")
            case .reply:
                ("You have an unsent reply", "Open Review Feedback and send or discard the reply.")
            case .sampleNote:
                ("Your sample note is temporary", "To keep it, choose Copy sample. Close Permissions & Sample Pin when you’re done.")
            case .filePicker:
                ("A file picker is open", "Finish choosing an image or cancel the file picker.")
            case .restarting:
                ("Reticle is already restarting", "Wait for Reticle to reopen.")
            }
        }
    }

    func addCommands(to menu: NSMenu) {
        menu.addItem(withTitle: "Download Reticle for Mac…", action: #selector(openDownloads),
                     keyEquivalent: "").target = self
    }

    @objc private func openDownloads() {
        let page = Bundle.main.object(forInfoDictionaryKey: "ReticleReleasePageURL") as? String
        if let url = URL(string: page ?? "https://usereticle.app/") {
            NSWorkspace.shared.open(url)
        }
    }
}
