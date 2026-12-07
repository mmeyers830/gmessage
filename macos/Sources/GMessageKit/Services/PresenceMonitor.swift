import AppKit
import CoreGraphics
import Foundation
import Observation

public enum SyncPresenceMode: String, CaseIterable, Identifiable, Sendable {
    case always = "always"
    case pauseWhenAway = "pause_when_away"
    case activeOnly = "active_only"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .always: return "Always Connected"
        case .pauseWhenAway: return "Pause When Away / Locked"
        case .activeOnly: return "Only While GMessage Is Focused"
        }
    }

    public var subtitle: String {
        switch self {
        case .always:
            return "Stay synced in the background continuously."
        case .pauseWhenAway:
            return "Disconnects when you lock your Mac or step away so your Android phone gets all alerts; reconnects automatically when you return."
        case .activeOnly:
            return "Disconnects shortly after you switch away from GMessage so your phone always alerts unless you're actively looking at GMessage."
        }
    }
}

public enum DesiredSyncState: Equatable, Sendable {
    case connected
    case paused(reason: String)
}

@MainActor
@Observable
public final class PresenceMonitor {
    public static let shared = PresenceMonitor()

    public var mode: SyncPresenceMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "gmessage.syncPresenceMode")
            evaluateNow()
        }
    }
    public var awayIdleMinutes: Int {
        didSet {
            UserDefaults.standard.set(awayIdleMinutes, forKey: "gmessage.awayIdleMinutes")
            evaluateNow()
        }
    }
    public var pauseOnScreenLock: Bool {
        didSet {
            UserDefaults.standard.set(pauseOnScreenLock, forKey: "gmessage.pauseOnScreenLock")
            evaluateNow()
        }
    }
    public var backgroundDisconnectSeconds: Int {
        didSet {
            UserDefaults.standard.set(backgroundDisconnectSeconds, forKey: "gmessage.backgroundDisconnectSeconds")
            evaluateNow()
        }
    }
    public var preventIdleAutoRead: Bool {
        didSet {
            UserDefaults.standard.set(preventIdleAutoRead, forKey: "gmessage.preventIdleAutoRead")
        }
    }
    public var autoReadIdleSeconds: Int {
        didSet {
            UserDefaults.standard.set(autoReadIdleSeconds, forKey: "gmessage.autoReadIdleSeconds")
        }
    }

    public var isManuallyPaused: Bool = false {
        didSet {
            if !suppressManualNotify {
                evaluateNow()
            }
        }
    }
    @ObservationIgnored private var suppressManualNotify = false

    public func setManuallyPaused(_ paused: Bool, notify: Bool = true) {
        suppressManualNotify = !notify
        isManuallyPaused = paused
        suppressManualNotify = false
        if !notify {
            lastDesiredState = paused ? .paused(reason: "manual") : .connected
        }
    }
    public private(set) var isScreenLocked: Bool = false
    public private(set) var isDisplayAsleep: Bool = false
    public private(set) var lastDesiredState: DesiredSyncState = .connected

    @ObservationIgnored public var onPauseNeeded: ((String) -> Void)?
    @ObservationIgnored public var onResumeNeeded: (() -> Void)?

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundSince: Date?
    @ObservationIgnored private var observersInstalled = false
    @ObservationIgnored private var isStarted = false

    private init() {
        let ud = UserDefaults.standard
        if let raw = ud.string(forKey: "gmessage.syncPresenceMode"),
           let parsed = SyncPresenceMode(rawValue: raw) {
            self.mode = parsed
        } else {
            self.mode = .pauseWhenAway
        }
        let idleMin = ud.object(forKey: "gmessage.awayIdleMinutes") as? Int ?? 3
        self.awayIdleMinutes = max(1, idleMin)
        self.pauseOnScreenLock = ud.object(forKey: "gmessage.pauseOnScreenLock") as? Bool ?? true
        let bgSec = ud.object(forKey: "gmessage.backgroundDisconnectSeconds") as? Int ?? 15
        self.backgroundDisconnectSeconds = max(5, bgSec)
        self.preventIdleAutoRead = ud.object(forKey: "gmessage.preventIdleAutoRead") as? Bool ?? true
        let readSec = ud.object(forKey: "gmessage.autoReadIdleSeconds") as? Int ?? 60
        self.autoReadIdleSeconds = max(15, readSec)
    }

    public func start() {
        isStarted = true
        installObserversIfNeeded()
        if let app = NSApp, !app.isActive {
            backgroundSince = Date()
        }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                self?.evaluateNow()
            }
        }
        evaluateNow()
    }

    public func stop() {
        isStarted = false
        pollTask?.cancel()
        pollTask = nil
    }

    /// Returns true only when the user is genuinely present at an unlocked Mac
    /// (preventing GMessage from silently marking texts read while you're away from your desk).
    public func isUserActivelyPresentForAutoRead() -> Bool {
        if isScreenLocked || isDisplayAsleep {
            return false
        }
        if !preventIdleAutoRead {
            return true
        }
        return Self.systemIdleSeconds() <= Double(autoReadIdleSeconds)
    }

    /// Forces re-evaluation even if the desired state hasn't changed (e.g. after core crash-restart or completing pairing).
    public func reapply() {
        evaluateNow(force: true)
    }

    public func evaluateNow(force: Bool = false) {
        guard isStarted, let app = NSApp else { return }
        let hasVisibleWindow = app.windows.contains { $0.isVisible && $0.canBecomeMain && !$0.isMiniaturized }
        let isFocused = app.isActive && hasVisibleWindow
        if isFocused {
            backgroundSince = nil
        } else if backgroundSince == nil {
            backgroundSince = Date()
        }

        let bgElapsed = backgroundSince.map { Date().timeIntervalSince($0) } ?? 0
        let idle = Self.systemIdleSeconds()

        let desired = Self.evaluateDesiredState(
            mode: mode,
            isManuallyPaused: isManuallyPaused,
            isScreenLocked: isScreenLocked,
            isDisplayAsleep: isDisplayAsleep,
            isAppFocused: isFocused,
            idleSeconds: idle,
            awayIdleMinutes: awayIdleMinutes,
            pauseOnScreenLock: pauseOnScreenLock,
            backgroundElapsedSeconds: bgElapsed,
            backgroundDisconnectSeconds: backgroundDisconnectSeconds
        )

        let changed = (desired != lastDesiredState)
        lastDesiredState = desired
        switch desired {
        case .paused(let reason):
            if changed || force {
                onPauseNeeded?(reason)
            }
        case .connected:
            if changed {
                onResumeNeeded?()
            }
        }
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isScreenLocked = true
                self?.evaluateNow()
            }
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isScreenLocked = false
                self?.evaluateNow()
            }
        }

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isDisplayAsleep = true
                self?.evaluateNow()
            }
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isDisplayAsleep = false
                self?.evaluateNow()
            }
        }
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isDisplayAsleep = true
                self?.evaluateNow()
            }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isDisplayAsleep = false
                self?.evaluateNow()
            }
        }

        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.backgroundSince = nil
                self?.evaluateNow()
            }
        }
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.backgroundSince = Date()
                self?.evaluateNow()
            }
        }
        nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                self?.evaluateNow()
            }
        }
    }

    // MARK: - Pure Static Helpers (Unit Tested)

    public nonisolated static func systemIdleSeconds() -> Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    public nonisolated static func evaluateDesiredState(
        mode: SyncPresenceMode,
        isManuallyPaused: Bool,
        isScreenLocked: Bool,
        isDisplayAsleep: Bool,
        isAppFocused: Bool,
        idleSeconds: Double,
        awayIdleMinutes: Int,
        pauseOnScreenLock: Bool,
        backgroundElapsedSeconds: Double,
        backgroundDisconnectSeconds: Int
    ) -> DesiredSyncState {
        if isManuallyPaused {
            return .paused(reason: "manual")
        }
        if pauseOnScreenLock && (isScreenLocked || isDisplayAsleep) {
            return .paused(reason: "screen_locked")
        }
        switch mode {
        case .always:
            return .connected
        case .pauseWhenAway:
            if idleSeconds >= Double(max(1, awayIdleMinutes) * 60) {
                return .paused(reason: "away")
            }
            return .connected
        case .activeOnly:
            if !isAppFocused && backgroundElapsedSeconds >= Double(max(1, backgroundDisconnectSeconds)) {
                return .paused(reason: "background")
            }
            if idleSeconds >= Double(max(1, awayIdleMinutes) * 60) {
                return .paused(reason: "away")
            }
            return .connected
        }
    }
}
