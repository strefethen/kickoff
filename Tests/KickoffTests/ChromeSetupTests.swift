import CoreGraphics
import Foundation
import XCTest
@testable import Kickoff

final class ChromeSetupTests: XCTestCase {
    private enum StubError: Error, Equatable {
        case setup
        case verify
    }

    private final class FakeSession: ChromeWindowSettingUp {
        let id: Int
        let events: (String) -> Void
        var setupError: Error?
        var splitError: Error?
        var verifyError: Error?
        var closeError: Error?
        var ownsWindow = true
        var insets = ChromeBrowserInsets(top: 100, bottom: 0)

        init(id: Int, events: @escaping (String) -> Void) {
            self.id = id
            self.events = events
        }

        func setup() throws {
            events("setup:\(id)")
            if let setupError { throw setupError }
        }

        func setupSingleWindow() throws {
            events("single:\(id)")
            if let setupError { throw setupError }
        }

        func setupSplitWindow(frame: CGRect) throws {
            events("split:\(id):\(NSStringFromRect(frame))")
            if let splitError { throw splitError }
        }

        func measuredBrowserInsets() throws -> ChromeBrowserInsets {
            events("measure:\(id)")
            return insets
        }

        func placeWindow(frame: CGRect) throws {
            events("place:\(id):\(NSStringFromRect(frame))")
        }

        func raiseWindow() throws {
            events("raise:\(id)")
        }

        func verifySplitWindow(frame: CGRect) throws {
            events("verify:\(id):\(NSStringFromRect(frame))")
            if let verifyError { throw verifyError }
        }

        func closeOwnedWindow() throws -> Bool {
            events("close:\(id)")
            if let closeError { throw closeError }
            return ownsWindow
        }
    }

    private final class FakeLog: SetupLogging {
        let location = "/logs/setup.log"
        var writeFailure: String?
        private(set) var lines: [String] = []
        func record(_ line: String) { lines.append(line) }
    }

    func testInstalledChromeIsOpenedBeforeSetupNeedsIt() throws {
        let url = URL(fileURLWithPath: "/Applications/Google Chrome.app")
        var running = false
        var openedURL: URL?

        try ChromeApplication.ensureRunning(
            userChromeIsRunning: { running },
            installedURL: { url },
            open: { requestedURL, completion in
                openedURL = requestedURL
                running = true
                completion(.success(()))
            }
        )

        XCTAssertEqual(openedURL, url)
    }

    func testRunningChromeIsReusedWithoutOpeningIt() throws {
        try ChromeApplication.ensureRunning(
            userChromeIsRunning: { true },
            installedURL: { XCTFail("Chrome should not be looked up again"); return nil },
            open: { _, _ in XCTFail("Chrome should not be opened again") }
        )
    }

    func testSetupExplainsWhenChromeIsNotInstalled() {
        XCTAssertThrowsError(try ChromeApplication.ensureRunning(
            userChromeIsRunning: { false },
            installedURL: { nil },
            open: { _, _ in XCTFail("No app should be opened") }
        )) { error in
            XCTAssertEqual(String(describing: error), "Google Chrome is not installed.")
        }
    }

    func testSetupReportsChromeLaunchFailure() {
        XCTAssertThrowsError(try ChromeApplication.ensureRunning(
            userChromeIsRunning: { false },
            installedURL: { URL(fileURLWithPath: "/Applications/Google Chrome.app") },
            open: { _, completion in
                completion(.failure(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)))
            }
        )) { error in
            XCTAssertTrue(String(describing: error).hasPrefix("Could not open Google Chrome:"))
        }
    }

    func testQuadFramesUseMeasuredUnequalBrowserInsetsAndOverlapBottomChrome() throws {
        let visible = CGRect(x: 0, y: 25, width: 2560, height: 1415)
        let topInsets = ChromeBrowserInsets(top: 121, bottom: 0)
        let bottomInsets = ChromeBrowserInsets(top: 87, bottom: 0)

        let frames = try ChromeSetup.quadFrames(
            in: visible,
            topInsets: topInsets,
            bottomInsets: bottomInsets
        )

        XCTAssertEqual(frames.top, CGRect(x: 0, y: 25, width: 2560, height: 768))
        XCTAssertEqual(frames.bottom, CGRect(x: 0, y: 706, width: 2560, height: 734))
        XCTAssertEqual(frames.top.maxY, frames.bottom.minY + bottomInsets.top)
        XCTAssertEqual(frames.bottom.maxY, visible.maxY)
    }

    func testQuadFramesGiveOddContentRemainderToBottomViewport() throws {
        let visible = CGRect(x: -1440, y: 20, width: 1440, height: 1000)
        let topInsets = ChromeBrowserInsets(top: 100, bottom: 10)
        let bottomInsets = ChromeBrowserInsets(top: 80, bottom: 9)

        let frames = try ChromeSetup.quadFrames(
            in: visible,
            topInsets: topInsets,
            bottomInsets: bottomInsets
        )

        XCTAssertEqual(frames.top, CGRect(x: -1440, y: 20, width: 1440, height: 550))
        XCTAssertEqual(frames.bottom, CGRect(x: -1440, y: 490, width: 1440, height: 530))
        XCTAssertEqual(frames.top.height - topInsets.top - topInsets.bottom, 440)
        XCTAssertEqual(frames.bottom.height - bottomInsets.top - bottomInsets.bottom, 441)
        XCTAssertEqual(frames.top.maxY, frames.bottom.minY + bottomInsets.top)
    }

    func testSplitModeCreatesOneSessionAndRoutesExistingSetup() throws {
        var events: [String] = []
        let monitor = makeMonitor()
        let target = MonitorTarget(monitor: monitor, discover: { [monitor] })
        let website = try WebsiteURL("https://example.com/watch")
        var capturedMonitors: [Monitor] = []
        var capturedWebsites: [WebsiteURL] = []
        let setup = ChromeSetup(target: target, website: website, maxAttempts: 1, openLog: { FakeLog() }) { target, website, _ in
            capturedMonitors.append(target.monitor)
            capturedWebsites.append(website)
            return FakeSession(id: capturedMonitors.count, events: { events.append($0) })
        }

        try setup.setup(mode: .split)

        XCTAssertEqual(events, ["setup:1"])
        XCTAssertEqual(capturedMonitors, [monitor])
        XCTAssertEqual(capturedWebsites, [website])
    }

    func testSingleModeCreatesOneSessionWithTargetAndWebsiteWithoutSplitCalls() throws {
        var events: [String] = []
        var factoryCalls = 0
        let monitor = makeMonitor()
        let target = MonitorTarget(monitor: monitor, discover: { [monitor] })
        let website = try WebsiteURL("https://example.com/game")
        let setup = ChromeSetup(target: target, website: website, maxAttempts: 1, openLog: { FakeLog() }) { capturedTarget, capturedWebsite, _ in
            factoryCalls += 1
            XCTAssertEqual(capturedTarget.monitor, monitor)
            XCTAssertEqual(capturedWebsite, website)
            return FakeSession(id: factoryCalls, events: { events.append($0) })
        }
        try setup.setup(mode: .single)
        XCTAssertEqual(factoryCalls, 1)
        XCTAssertEqual(events, ["single:1"])
    }

    func testSingleModeFailurePropagatesWithoutReplacementOrSplit() throws {
        var events: [String] = []
        var factoryCalls = 0
        let monitor = makeMonitor()
        let setup = ChromeSetup(target: MonitorTarget(monitor: monitor, discover: { [monitor] }), website: .approvedDefault, maxAttempts: 1, openLog: { FakeLog() }) { _, _, _ in
            factoryCalls += 1
            let session = FakeSession(id: factoryCalls, events: { events.append($0) })
            session.setupError = StubError.setup
            return session
        }
        XCTAssertThrowsError(try setup.setup(mode: .single)) { XCTAssertEqual(($0 as? ChromeSetupFailure)?.cause as? StubError, .setup) }
        XCTAssertEqual(factoryCalls, 1)
        XCTAssertEqual(events, ["single:1", "close:1"])
    }

    func testQuadUsesTwoSequentialSessionsThenVerifiesPair() throws {
        var events: [String] = []
        let monitor = makeMonitor(visibleBounds: CGRect(x: 0, y: 25, width: 2560, height: 1415))
        let target = MonitorTarget(monitor: monitor, discover: { [monitor] })
        let website = try WebsiteURL("https://example.com/watch")
        var capturedWebsites: [WebsiteURL] = []
        let setup = ChromeSetup(target: target, website: website, maxAttempts: 1, openLog: { FakeLog() }) { target, capturedWebsite, _ in
            XCTAssertEqual(target.monitor, monitor)
            capturedWebsites.append(capturedWebsite)
            let id = capturedWebsites.count
            events.append("make:\(id)")
            let session = FakeSession(id: id, events: { events.append($0) })
            session.insets = id == 1
                ? ChromeBrowserInsets(top: 121, bottom: 0)
                : ChromeBrowserInsets(top: 87, bottom: 0)
            return session
        }

        try setup.setup(mode: .quad)

        let frames = try ChromeSetup.quadFrames(
            in: monitor.visibleBounds,
            topInsets: ChromeBrowserInsets(top: 121, bottom: 0),
            bottomInsets: ChromeBrowserInsets(top: 87, bottom: 0)
        )
        XCTAssertEqual(events, [
            "make:1",
            "split:1:\(NSStringFromRect(monitor.visibleBounds))",
            "make:2",
            "split:2:\(NSStringFromRect(monitor.visibleBounds))",
            "measure:1",
            "measure:2",
            "place:1:\(NSStringFromRect(frames.top))",
            "place:2:\(NSStringFromRect(frames.bottom))",
            "verify:1:\(NSStringFromRect(frames.top))",
            "verify:2:\(NSStringFromRect(frames.bottom))",
            "measure:1",
            "measure:2",
            "raise:1",
        ])
        XCTAssertEqual(capturedWebsites, [website, website])
    }

    func testFirstWindowFailureDoesNotCreateAnotherSession() throws {
        var factoryCalls = 0
        let monitor = makeMonitor()
        let target = MonitorTarget(monitor: monitor, discover: { [monitor] })
        let setup = ChromeSetup(target: target, website: .approvedDefault, maxAttempts: 1, openLog: { FakeLog() }) { _, _, _ in
            factoryCalls += 1
            let session = FakeSession(id: factoryCalls, events: { _ in })
            session.splitError = StubError.setup
            return session
        }

        XCTAssertThrowsError(try setup.setup(mode: .quad)) { error in
            XCTAssertEqual((error as? ChromeSetupFailure)?.cause as? StubError, .setup)
        }
        XCTAssertEqual(factoryCalls, 1)
    }

    func testFinalVerificationFailureDoesNotCreateReplacementSession() throws {
        var factoryCalls = 0
        var verifyCalls: [Int] = []
        let monitor = makeMonitor()
        let target = MonitorTarget(monitor: monitor, discover: { [monitor] })
        let setup = ChromeSetup(target: target, website: .approvedDefault, maxAttempts: 1, openLog: { FakeLog() }) { _, _, _ in
            factoryCalls += 1
            let id = factoryCalls
            let session = FakeSession(id: id, events: { event in
                if event.hasPrefix("verify:") { verifyCalls.append(id) }
            })
            if factoryCalls == 1 { session.verifyError = StubError.verify }
            return session
        }

        XCTAssertThrowsError(try setup.setup(mode: .quad)) { error in
            XCTAssertEqual((error as? ChromeSetupFailure)?.cause as? StubError, .verify)
        }
        XCTAssertEqual(factoryCalls, 2)
        XCTAssertEqual(verifyCalls, [1])
    }

    func testQuadFailureClosesEveryCreatedWindowNewestFirstAndSaysSo() throws {
        var events: [String] = []
        var factoryCalls = 0
        let monitor = makeMonitor()
        let log = FakeLog()
        let setup = ChromeSetup(target: MonitorTarget(monitor: monitor, discover: { [monitor] }), website: .approvedDefault, maxAttempts: 1, openLog: { log }) { _, _, _ in
            factoryCalls += 1
            let session = FakeSession(id: factoryCalls, events: { events.append($0) })
            if factoryCalls == 2 { session.splitError = AccessibilityFailure("Create window on Test Display: placement failed.") }
            return session
        }

        XCTAssertThrowsError(try setup.setup(mode: .quad)) { error in
            XCTAssertEqual(String(describing: error), "Create window on Test Display: placement failed.")
        }
        XCTAssertEqual(Array(events.suffix(2)), ["close:2", "close:1"])
        XCTAssertTrue(log.lines.contains { $0.hasPrefix("setup-failed mode=quad") })
        XCTAssertEqual(log.lines.last, "setup-cleanup closed=2 failures=0")
    }

    func testCleanupFailureIsReportedAndRemainingWindowsStillClose() throws {
        var events: [String] = []
        var factoryCalls = 0
        let monitor = makeMonitor()
        let setup = ChromeSetup(target: MonitorTarget(monitor: monitor, discover: { [monitor] }), website: .approvedDefault, maxAttempts: 1, openLog: { FakeLog() }) { _, _, _ in
            factoryCalls += 1
            let session = FakeSession(id: factoryCalls, events: { events.append($0) })
            if factoryCalls == 2 {
                session.splitError = StubError.setup
                session.closeError = AccessibilityFailure("Chrome kept the setup window open.")
            }
            return session
        }

        XCTAssertThrowsError(try setup.setup(mode: .quad)) { error in
            let description = String(describing: error)
            XCTAssertTrue(description.hasSuffix("One Chrome window Kickoff opened could not be closed."))
            XCTAssertFalse(description.contains("setup.log"))
        }
        XCTAssertEqual(Array(events.suffix(2)), ["close:2", "close:1"])
    }

    func testFailureBeforeAnyWindowExistsDoesNotClaimCleanup() throws {
        let monitor = makeMonitor()
        let setup = ChromeSetup(target: MonitorTarget(monitor: monitor, discover: { [monitor] }), website: .approvedDefault, maxAttempts: 1, openLog: { FakeLog() }) { _, _, _ in
            let session = FakeSession(id: 1, events: { _ in })
            session.ownsWindow = false
            session.setupError = StubError.setup
            return session
        }

        XCTAssertThrowsError(try setup.setup(mode: .split)) { error in
            XCTAssertEqual((error as? ChromeSetupFailure)?.unclosedWindows, 0)
            XCTAssertEqual(String(describing: error), String(describing: StubError.setup))
        }
    }

    private func retryingSetup(
        log: FakeLog = FakeLog(),
        configure: @escaping (Int, FakeSession) -> Void
    ) -> (ChromeSetup, () -> [String], () -> Int) {
        var events: [String] = []
        var factoryCalls = 0
        var sleeps = 0
        let monitor = makeMonitor()
        let setup = ChromeSetup(
            target: MonitorTarget(monitor: monitor, discover: { [monitor] }),
            website: .approvedDefault,
            sleep: { _ in sleeps += 1 },
            openLog: { log }
        ) { _, _, _ in
            factoryCalls += 1
            let session = FakeSession(id: factoryCalls, events: { events.append($0) })
            configure(factoryCalls, session)
            return session
        }
        return (setup, { events }, { sleeps })
    }

    func testPresentationFailurePreservesLoadedWindowWithoutRetry() {
        for mode in [ChromeSetupMode.single, .split] {
            let (setup, events, sleeps) = retryingSetup { _, session in
                session.setupError = ChromePresentationFailure(cause: StubError.verify)
            }
            XCTAssertThrowsError(try setup.setup(mode: mode)) { error in
                XCTAssertTrue(error is ChromePresentationFailure)
            }
            XCTAssertEqual(events(), [mode == .split ? "setup:1" : "single:1"])
            XCTAssertEqual(sleeps(), 0)
        }
    }

    func testFailedFirstAttemptIsClosedThenRetriedToSuccess() throws {
        for mode in [ChromeSetupMode.single, .split] {
            let log = FakeLog()
            let (setup, events, sleeps) = retryingSetup(log: log) { id, session in
                if id == 1 { session.setupError = StubError.setup }
            }
            try setup.setup(mode: mode)
            XCTAssertTrue(events().contains("close:1"))
            XCTAssertFalse(events().contains("close:2"))
            XCTAssertEqual(sleeps(), 1)
            XCTAssertTrue(log.lines.contains { $0.hasPrefix("setup-failed mode=\(mode) attempt=1") })
            XCTAssertEqual(log.lines.last, "setup-complete mode=\(mode) attempt=2")
        }
    }

    func testQuadRetryClosesBothWindowsOfTheFailedAttempt() throws {
        let (setup, events, _) = retryingSetup() { id, session in
            if id == 2 { session.splitError = StubError.setup }
        }
        try setup.setup(mode: .quad)
        let log = events()
        let secondAttemptStart = try XCTUnwrap(log.firstIndex { $0.hasPrefix("split:3") })
        XCTAssertEqual(log.firstIndex(of: "close:2").map { $0 < secondAttemptStart }, true)
        XCTAssertEqual(log.firstIndex(of: "close:1").map { $0 < secondAttemptStart }, true)
        XCTAssertFalse(log.contains("close:3"))
    }

    func testRetriesStopAfterMaxAttemptsWithTheLastCause() {
        let log = FakeLog()
        let (setup, events, sleeps) = retryingSetup(log: log) { id, session in
            session.setupError = id == 3 ? StubError.verify : StubError.setup
        }
        XCTAssertThrowsError(try setup.setup(mode: .split)) { error in
            XCTAssertEqual((error as? ChromeSetupFailure)?.cause as? StubError, .verify)
        }
        XCTAssertEqual(events().filter { $0.hasPrefix("setup:") }.count, 3)
        XCTAssertEqual(sleeps(), 2)
        for attempt in 1...3 {
            XCTAssertTrue(log.lines.contains { $0.hasPrefix("setup-failed mode=split attempt=\(attempt) ") })
        }
        XCTAssertEqual(log.lines.filter { $0.hasPrefix("setup-cleanup ") }.count, 3)
    }

    func testNoRetryWhenAWindowCouldNotBeClosed() {
        let (setup, events, _) = retryingSetup() { _, session in
            session.setupError = StubError.setup
            session.closeError = AccessibilityFailure("Chrome kept the setup window open.")
        }
        XCTAssertThrowsError(try setup.setup(mode: .split))
        XCTAssertEqual(events().filter { $0.hasPrefix("setup:") }.count, 1)
    }

    func testRequestedWindowLeftOpenStopsRetriesAndIsReported() {
        let (setup, events, _) = retryingSetup() { _, session in
            session.ownsWindow = false
            session.setupError = SetupStepFailure(
                step: "Create window on Test Display",
                cause: ChromeWindowLeftOpen(description: "Chrome did not open the requested window.")
            )
        }
        XCTAssertThrowsError(try setup.setup(mode: .split)) { error in
            XCTAssertEqual((error as? ChromeSetupFailure)?.unclosedWindows, 1)
            XCTAssertTrue(String(describing: error).hasSuffix("One Chrome window Kickoff opened could not be closed."))
        }
        XCTAssertEqual(events().filter { $0.hasPrefix("setup:") }.count, 1)
    }

    func testUnavailableSplitCommandClosesWindowWithoutRetry() {
        let (setup, events, sleeps) = retryingSetup() { _, session in
            session.setupError = SetupStepFailure(
                step: "Create split view",
                cause: ChromeSplitCommandUnavailable.unavailable
            )
        }
        XCTAssertThrowsError(try setup.setup(mode: .split))
        XCTAssertEqual(events(), ["setup:1", "close:1"])
        XCTAssertEqual(sleeps(), 0)
    }

    func testNoRetryForPermissionProblems() {
        let permissionErrors: [Error] = [
            ChromeScriptingFailure.from(errorNumber: -1743, message: ""),
            ChromeScriptingFailure.from(errorNumber: -1712, message: ""),
            AccessibilityFailure("Accessibility permission is missing.", axError: .apiDisabled),
            SetupStepFailure(step: "Create window", cause: ChromeScriptingFailure.from(errorNumber: -1743, message: "")),
        ]
        for permissionError in permissionErrors {
            let (setup, events, _) = retryingSetup() { _, session in
                session.setupError = permissionError
            }
            XCTAssertThrowsError(try setup.setup(mode: .split))
            XCTAssertEqual(events().filter { $0.hasPrefix("setup:") }.count, 1)
        }
    }

    func testUnavailableSetupLogStopsBeforeAnyChromeWindow() throws {
        var factoryCalls = 0
        let monitor = makeMonitor()
        let setup = ChromeSetup(
            target: MonitorTarget(monitor: monitor, discover: { [monitor] }),
            website: .approvedDefault,
            openLog: { throw AccessibilityFailure("Kickoff could not open its setup log.") }
        ) { _, _, _ in
            factoryCalls += 1
            return FakeSession(id: factoryCalls, events: { _ in })
        }

        XCTAssertThrowsError(try setup.setup(mode: .single)) { error in
            XCTAssertEqual(String(describing: error), "Kickoff could not open its setup log.")
        }
        XCTAssertEqual(factoryCalls, 0)
    }

    func testSetupLogAppendsTimestampedLinesAndRotatesWhenLarge() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("setup.log")
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try SetupLog(url: url, maximumBytes: 10, now: { Date(timeIntervalSince1970: 0) })
        first.record("one")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "1970-01-01T00:00:00Z one\n")

        let second = try SetupLog(url: url, maximumBytes: 10, now: { Date(timeIntervalSince1970: 0) })
        second.record("two")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "1970-01-01T00:00:00Z two\n")
        XCTAssertEqual(
            try String(contentsOf: directory.appendingPathComponent("setup.1.log"), encoding: .utf8),
            "1970-01-01T00:00:00Z one\n"
        )
        XCTAssertNil(second.writeFailure)
    }

    private func makeMonitor(
        visibleBounds: CGRect = CGRect(x: 0, y: 25, width: 1920, height: 1055)
    ) -> Monitor {
        Monitor(
            identifier: "test-display",
            displayID: 7,
            name: "Test Display",
            isPrimary: false,
            bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleBounds: visibleBounds
        )
    }
}
