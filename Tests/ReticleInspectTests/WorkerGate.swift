import Dispatch
import XCTest

/// Holds a simulated synchronous AX or Vision call past the caller's deadline.
/// Opening once releases all workers, including one that hasn't started yet.
final class WorkerGate: Sendable {
    private let group = DispatchGroup()

    init() {
        group.enter()
    }

    func wait(timeout: Double, file: StaticString = #filePath, line: UInt = #line) {
        if group.wait(timeout: .now() + timeout) == .timedOut {
            XCTFail("Test did not release the worker before its deadline", file: file, line: line)
        }
    }

    func open() {
        // Match BoundedProbe's priority so the worker never waits on the test runner.
        DispatchQueue.global(qos: .userInitiated).async { [group] in group.leave() }
    }
}
