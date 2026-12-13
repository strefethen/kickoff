import AppKit
import CoreGraphics
import Foundation

enum ChromeSetupMode: Equatable {
    case single
    case split
    case quad
}

struct ChromeBrowserInsets: Equatable {
    let top: CGFloat
    let bottom: CGFloat

    func matches(_ other: ChromeBrowserInsets) -> Bool {
        abs(top - other.top) <= 1 && abs(bottom - other.bottom) <= 1
    }
}

protocol ChromeWindowSettingUp: AnyObject {
    func setup() throws
    func setupSingleWindow() throws
    func setupSplitWindow(frame: CGRect) throws
    func measuredBrowserInsets() throws -> ChromeBrowserInsets
    func placeWindow(frame: CGRect) throws
    func raiseWindow() throws
    func verifySplitWindow(frame: CGRect) throws
    func closeOwnedWindow() throws -> Bool
}

extension ChromeLayout: ChromeWindowSettingUp {}

struct SetupStepFailure: Error, CustomStringConvertible {
    let step: String
    let cause: Error

    var description: String { "\(step): \(cause)" }

    static func rootCause(of error: Error) -> Error {
        var current = error
        while let step = current as? SetupStepFailure { current = step.cause }
        return current
    }
}

struct ChromePresentationFailure: Error, CustomStringConvertible {
    let cause: Error

    var description: String {
        "\(cause)\n\nKickoff left the loaded Chrome window alone. You can continue watching or enter full screen manually."
    }
}

struct ChromeSetupFailure: Error, CustomStringConvertible {
    let cause: Error
    let unclosedWindows: Int

    var description: String {
        let cause = String(describing: self.cause)
        switch unclosedWindows {
        case 0: return cause
        case 1: return "\(cause)\n\nOne Chrome window Kickoff opened could not be closed."
        default: return "\(cause)\n\n\(unclosedWindows) Chrome windows Kickoff opened could not be closed."
        }
    }
}

/// Coordinates complete Chrome layouts while each session owns one new window.
final class ChromeSetup {
    typealias SessionFactory = (MonitorTarget, WebsiteURL, SetupLogging) throws -> ChromeWindowSettingUp

    private let target: MonitorTarget
    private let website: WebsiteURL
    private let openLog: () throws -> SetupLogging
    private let makeSession: SessionFactory
    private let maxAttempts: Int
    private let retryDelay: TimeInterval
    private let sleep: (TimeInterval) -> Void

    init(
        target: MonitorTarget,
        website: WebsiteURL,
        maxAttempts: Int = 3,
        retryDelay: TimeInterval = 1,
        sleep: @escaping (TimeInterval) -> Void = Thread.sleep,
        openLog: @escaping () throws -> SetupLogging = { try SetupLog() },
        makeSession: @escaping SessionFactory = { target, website, log in
            try ChromeApplication.ensureRunning()
            let chrome = try ChromeAccessibilityClient()
            return try ChromeLayout(
                target: target,
                website: website,
                chrome: chrome,
                setupLog: log,
                scripting: ChromeAppleScriptClient(pid: chrome.pid)
            )
        }
    ) {
        self.target = target
        self.website = website
        self.openLog = openLog
        self.makeSession = makeSession
        precondition(maxAttempts >= 1)
        self.maxAttempts = maxAttempts
        self.retryDelay = retryDelay
        self.sleep = sleep
    }

    func setup(mode: ChromeSetupMode) throws {
        let log = try openLog()
        log.record("setup-start mode=\(mode) display=\(target.monitor.name) bounds=\(NSStringFromRect(target.monitor.bounds)) visible=\(NSStringFromRect(target.monitor.visibleBounds))")
        var attempt = 1
        while true {
            do {
                try runAttempt(mode: mode, attempt: attempt, log: log)
                log.record("setup-complete mode=\(mode) attempt=\(attempt)")
                return
            } catch let failure as ChromeSetupFailure {
                guard attempt < maxAttempts, failure.unclosedWindows == 0, Self.isRetryable(failure.cause) else {
                    throw failure
                }
                attempt += 1
                log.record("setup-retry attempt=\(attempt)")
                sleep(retryDelay)
            }
        }
    }

    static func isRetryable(_ error: Error) -> Bool {
        let error = SetupStepFailure.rootCause(of: error)
        if error is ChromeSplitCommandUnavailable { return false }
        if let scripting = error as? ChromeScriptingFailure {
            return scripting.kind != .notPermitted && scripting.kind != .timedOut
        }
        if let accessibility = error as? AccessibilityFailure {
            return accessibility.axError != .apiDisabled
        }
        return true
    }

    private func runAttempt(mode: ChromeSetupMode, attempt: Int, log: SetupLogging) throws {
        var sessions: [ChromeWindowSettingUp] = []
        let session = { () throws -> ChromeWindowSettingUp in
            let created = try self.makeSession(self.target, self.website, log)
            sessions.append(created)
            return created
        }
        do {
            switch mode {
            case .single:
                try session().setupSingleWindow()
            case .split:
                try session().setup()
            case .quad:
                try setupQuad(session: session)
            }
        } catch {
            log.record("setup-failed mode=\(mode) attempt=\(attempt) error=\(String(describing: error).replacingOccurrences(of: "\n", with: " "))")
            if error is ChromePresentationFailure {
                log.record("setup-preserved mode=\(mode) attempt=\(attempt)")
                throw error
            }
            var closedWindows = 0
            var unclosedWindows = SetupStepFailure.rootCause(of: error) is ChromeWindowLeftOpen ? 1 : 0
            for created in sessions.reversed() {
                do {
                    if try created.closeOwnedWindow() { closedWindows += 1 }
                } catch {
                    unclosedWindows += 1
                    log.record("setup-cleanup-failed error=\(String(describing: error).replacingOccurrences(of: "\n", with: " "))")
                }
            }
            log.record("setup-cleanup closed=\(closedWindows) failures=\(unclosedWindows)")
            throw ChromeSetupFailure(cause: error, unclosedWindows: unclosedWindows)
        }
    }

    static func quadFrames(
        in visibleBounds: CGRect,
        topInsets: ChromeBrowserInsets,
        bottomInsets: ChromeBrowserInsets
    ) throws -> (top: CGRect, bottom: CGRect) {
        let values = [
            visibleBounds.minX, visibleBounds.minY, visibleBounds.width, visibleBounds.height,
            topInsets.top, topInsets.bottom, bottomInsets.top, bottomInsets.bottom,
        ]
        guard values.allSatisfy(\.isFinite),
              visibleBounds.width > 0, visibleBounds.height > 0,
              topInsets.top >= 0, topInsets.bottom >= 0,
              bottomInsets.top >= 0, bottomInsets.bottom >= 0 else {
            throw AccessibilityFailure("Chrome exposed invalid geometry for quad view.")
        }
        let availableViewport = visibleBounds.height - topInsets.top - topInsets.bottom - bottomInsets.bottom
        let topViewport = floor(availableViewport / 2)
        let bottomViewport = availableViewport - topViewport
        guard topViewport > 0, bottomViewport > 0 else {
            throw AccessibilityFailure("The selected monitor cannot fit two Chrome website viewports.")
        }
        let top = CGRect(
            x: visibleBounds.minX,
            y: visibleBounds.minY,
            width: visibleBounds.width,
            height: topInsets.top + topViewport + topInsets.bottom
        )
        let bottomHeight = bottomInsets.top + bottomViewport + bottomInsets.bottom
        let bottom = CGRect(
            x: visibleBounds.minX,
            y: visibleBounds.maxY - bottomHeight,
            width: visibleBounds.width,
            height: bottomHeight
        )
        guard visibleBounds.contains(top), visibleBounds.contains(bottom),
              abs(top.maxY - (bottom.minY + bottomInsets.top)) <= 1 else {
            throw AccessibilityFailure("The selected monitor cannot contain the measured Chrome quad view.")
        }
        return (top, bottom)
    }

    private func setupQuad(session: () throws -> ChromeWindowSettingUp) throws {
        _ = try target.validate()
        let visibleBounds = target.monitor.visibleBounds

        let top = try session()
        try top.setupSplitWindow(frame: visibleBounds)

        let bottom = try session()
        try bottom.setupSplitWindow(frame: visibleBounds)

        let topInsets = try top.measuredBrowserInsets()
        let bottomInsets = try bottom.measuredBrowserInsets()
        let frames = try Self.quadFrames(
            in: visibleBounds,
            topInsets: topInsets,
            bottomInsets: bottomInsets
        )

        try top.placeWindow(frame: frames.top)
        try bottom.placeWindow(frame: frames.bottom)

        try top.verifySplitWindow(frame: frames.top)
        try bottom.verifySplitWindow(frame: frames.bottom)
        guard try top.measuredBrowserInsets().matches(topInsets),
              try bottom.measuredBrowserInsets().matches(bottomInsets) else {
            throw AccessibilityFailure("Chrome's browser viewport insets changed while arranging quad view.")
        }
        try top.raiseWindow()
    }
}

/// Starts the user's Chrome only when setup needs a new browser window.
enum ChromeApplication {
    static func ensureRunning(
        userChromeIsRunning: () -> Bool = { UserChrome.runningPID() != nil },
        installedURL: () -> URL? = {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: UserChrome.bundleIdentifier)
        },
        open: (URL, @escaping (Result<Void, Error>) -> Void) -> Void = { url, completion in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
                if let error {
                    completion(.failure(error))
                } else if app != nil {
                    completion(.success(()))
                } else {
                    completion(.failure(AccessibilityFailure("macOS did not start Google Chrome.")))
                }
            }
        },
        launchTimeout: TimeInterval = 10
    ) throws {
        if userChromeIsRunning() { return }
        guard let url = installedURL() else {
            throw AccessibilityFailure("Google Chrome is not installed.")
        }

        let completed = DispatchSemaphore(value: 0)
        var launchResult: Result<Void, Error>?
        open(url) { result in
            launchResult = result
            completed.signal()
        }
        guard completed.wait(timeout: .now() + launchTimeout) == .success else {
            throw AccessibilityFailure("Google Chrome did not start within \(Int(launchTimeout)) seconds.")
        }
        guard let launchResult else {
            throw AccessibilityFailure("macOS did not report whether Google Chrome started.")
        }
        do {
            try launchResult.get()
        } catch {
            throw AccessibilityFailure("Could not open Google Chrome: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(launchTimeout)
        repeat {
            if userChromeIsRunning() { return }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        throw AccessibilityFailure("Google Chrome started but never became ready.")
    }
}
