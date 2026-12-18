import AppKit
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class ReticleUpdaterTests: XCTestCase {
    func testReadingSetupOrFeedbackOnlyDefersBackgroundOffers() {
        let activity = ReticleUpdater.Activity.viewing
        XCTAssertFalse(activity.allowsScheduledOffer)
        XCTAssertNil(activity.relaunchWarning)
        XCTAssertTrue(ReticleUpdater.Activity.idle.allowsScheduledOffer)
        XCTAssertNil(ReticleUpdater.Activity.idle.relaunchWarning)
    }

    func testRealWorkDefersBothUpdatePathsWithSpecificGuidance() throws {
        let cases: [ReticleUpdater.Activity] = [
            .annotating, .savingPins, .unsavedPins, .image, .reply, .sampleNote, .filePicker, .restarting,
        ]
        let titles = try cases.map { activity in
            XCTAssertFalse(activity.allowsScheduledOffer)
            let warning = try XCTUnwrap(activity.relaunchWarning)
            XCTAssertFalse(warning.action.isEmpty)
            return warning.title
        }
        XCTAssertEqual(Set(titles).count, cases.count)
    }

    @MainActor
    func testDevelopmentBuildOnlyOffersManualDownload() {
        _ = NSApplication.shared
        let driver = ReticleUpdater()
        let menu = NSMenu()
        driver.addCommands(to: menu)
        XCTAssertEqual(menu.items.map(\.title), ["Download Reticle for Mac…"])
        XCTAssertTrue(menu.items.first?.target === driver)
    }
}
