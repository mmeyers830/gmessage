import AppKit
import ApplicationServices
import Foundation
import Observation
import SwiftUI

public struct OTPBannerPayload: Sendable, Equatable {
    public let code: String
    public let sender: String
    public let conversationId: String
    public let autoCopied: Bool
}

@MainActor
@Observable
public final class OTPAutoFillService {
    public static let shared = OTPAutoFillService()

    public var autoCopyOTPCodes: Bool {
        didSet { UserDefaults.standard.set(autoCopyOTPCodes, forKey: "gmessage.autoCopyOTPCodes") }
    }
    public var showOTPAutoFillHUD: Bool {
        didSet { UserDefaults.standard.set(showOTPAutoFillHUD, forKey: "gmessage.showOTPAutoFillHUD") }
    }
    public var markReadOnOTPUse: Bool {
        didSet { UserDefaults.standard.set(markReadOnOTPUse, forKey: "gmessage.markReadOnOTPUse") }
    }

    public private(set) var accessibilityGranted: Bool = AXIsProcessTrusted()
    public private(set) var activePayload: OTPBannerPayload?
    public private(set) var statusNote: String?

    @ObservationIgnored public var onMarkRead: ((String) -> Void)?
    @ObservationIgnored private var panel: OTPFloatingPanel?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var isHoveringHUD = false

    private init() {
        let ud = UserDefaults.standard
        self.autoCopyOTPCodes = ud.object(forKey: "gmessage.autoCopyOTPCodes") as? Bool ?? true
        self.showOTPAutoFillHUD = ud.object(forKey: "gmessage.showOTPAutoFillHUD") as? Bool ?? true
        self.markReadOnOTPUse = ud.object(forKey: "gmessage.markReadOnOTPUse") as? Bool ?? true
        self.accessibilityGranted = AXIsProcessTrusted()
    }

    public func refreshAccessibilityStatus() {
        accessibilityGranted = AXIsProcessTrusted()
    }

    public func requestAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        refreshAccessibilityStatus()
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Called whenever a brand-new incoming message arrives with an extracted OTP verification code.
    public func handleIncomingOTP(code: String, sender: String, conversationId: String, isMuted: Bool) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isMuted else { return }

        var copied = false
        if autoCopyOTPCodes {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(trimmed, forType: .string)
            copied = true
        }

        if showOTPAutoFillHUD {
            presentHUD(OTPBannerPayload(
                code: trimmed,
                sender: sender.isEmpty ? "Verification Code" : sender,
                conversationId: conversationId,
                autoCopied: copied
            ))
        }
    }

    /// Trigger a sample floating HUD so the user can test Auto-Fill in any text field.
    public func showTestHUD() {
        let sampleCode = "482910"
        var copied = false
        if autoCopyOTPCodes {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(sampleCode, forType: .string)
            copied = true
        }
        presentHUD(OTPBannerPayload(
            code: sampleCode,
            sender: "Test Verification",
            conversationId: "",
            autoCopied: copied
        ))
    }

    public func copyActiveCode() {
        guard let payload = activePayload else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(payload.code, forType: .string)
        statusNote = "Copied!"
        if markReadOnOTPUse, !payload.conversationId.isEmpty {
            onMarkRead?(payload.conversationId)
        }
        scheduleDismiss(after: 1.0)
    }

    /// Pastes the OTP code directly into whichever text field is currently focused in the active app,
    /// without stealing focus from that app, and restores the user's prior clipboard afterward.
    public func autoFillActiveCode() {
        guard let payload = activePayload else { return }
        refreshAccessibilityStatus()

        guard accessibilityGranted else {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(payload.code, forType: .string)
            statusNote = "Copied — allow Accessibility to auto-paste"
            requestAccessibilityPermission()
            scheduleDismiss(after: 6.0)
            return
        }

        let pb = NSPasteboard.general
        let previousString = pb.string(forType: .string)
        let shouldRestore = previousString != nil && previousString != payload.code

        pb.clearContents()
        pb.setString(payload.code, forType: .string)
        let pasteChangeCount = pb.changeCount

        // Hide our non-activating panel first, then synthesize Cmd+V into the already-focused field
        dismissHUD()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            Self.sendCommandV()
            if shouldRestore, let prev = previousString {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    if NSPasteboard.general.changeCount == pasteChangeCount {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prev, forType: .string)
                    }
                }
            }
        }

        if markReadOnOTPUse, !payload.conversationId.isEmpty {
            onMarkRead?(payload.conversationId)
        }
    }

    public func setHoveringHUD(_ hovering: Bool) {
        isHoveringHUD = hovering
        if hovering {
            dismissTask?.cancel()
        } else if activePayload != nil {
            scheduleDismiss(after: 8.0)
        }
    }

    public func dismissHUD() {
        dismissTask?.cancel()
        dismissTask = nil
        activePayload = nil
        statusNote = nil
        isHoveringHUD = false
        panel?.orderOut(nil)
    }

    // MARK: - Floating Non-Activating Panel

    private func presentHUD(_ payload: OTPBannerPayload) {
        refreshAccessibilityStatus()
        activePayload = payload
        statusNote = nil
        isHoveringHUD = false

        let hudView = OTPHUDView(service: self)
        let hosting = NSHostingView(rootView: hudView)
        hosting.frame = NSRect(x: 0, y: 0, width: 340, height: 84)
        let fitting = hosting.fittingSize
        let size = NSSize(width: max(320, min(380, fitting.width)), height: max(76, fitting.height))

        let p: OTPFloatingPanel
        if let existing = panel {
            p = existing
            p.contentView = hosting
        } else {
            p = OTPFloatingPanel(contentRect: NSRect(origin: .zero, size: size))
            p.contentView = hosting
            panel = p
        }

        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        if let vf = targetScreen?.visibleFrame {
            let origin = NSPoint(
                x: vf.maxX - size.width - 16,
                y: vf.maxY - size.height - 16
            )
            p.setFrame(NSRect(origin: origin, size: size), display: true)
        }

        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            p.animator().alphaValue = 1
        }

        scheduleDismiss(after: 20.0)
    }

    private func scheduleDismiss(after seconds: TimeInterval) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, !self.isHoveringHUD else { return }
            self.dismissHUD()
        }
    }

    private nonisolated static func sendCommandV() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let vKeyCode: CGKeyCode = 0x09 // 'v'
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true)
        down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        up?.flags = .maskCommand
        down?.post(tap: .cgSessionEventTap)
        up?.post(tap: .cgSessionEventTap)
    }
}

/// Non-activating floating panel that never steals keyboard focus from the user's browser or text box.
private final class OTPFloatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovableByWindowBackground = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct OTPHUDView: View {
    @Bindable var service: OTPAutoFillService

    var body: some View {
        if let payload = service.activePayload {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 38, height: 38)
                    Image(systemName: "key.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(payload.sender)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(payload.code)
                        .font(.system(size: 18, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                    if let note = service.statusNote {
                        Text(note)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                    } else if payload.autoCopied {
                        Text("Copied — press ⌘V or click Auto-Fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 6) {
                        Button("Auto-Fill") {
                            service.autoFillActiveCode()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .help("Paste directly into the currently focused text box")

                        Button {
                            service.copyActiveCode()
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Copy verification code")

                        Button {
                            service.dismissHUD()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
            )
            .onHover { hovering in
                service.setHoveringHUD(hovering)
            }
        }
    }
}
