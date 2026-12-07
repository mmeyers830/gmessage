import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

public struct PairingSheetView: View {
    @Bindable public var state: AppState
    @Environment(\.dismiss) private var dismiss

    enum PairingTab: String, CaseIterable, Identifiable {
        case googleSignIn = "Google Sign-In"
        case pasteCookies = "Cookies / cURL"
        case qrCode = "QR (Legacy)"
        var id: String { rawValue }
    }

    @State private var selectedTab: PairingTab = .googleSignIn
    @State private var rawCookieInput: String = ""
    @State private var isWorking: Bool = false
    @State private var errorMessage: String?
    @State private var localPairing: PairingStatus?
    @State private var webViewID = UUID()

    private var activePairing: PairingStatus? {
        state.status.activePairing ?? localPairing
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if let pairing = activePairing, pairing.stage == "awaiting_emoji", let emoji = pairing.emoji {
                emojiVerificationView(emoji: emoji)
            } else {
                VStack(spacing: 14) {
                    Picker("Pairing Method", selection: $selectedTab) {
                        ForEach(PairingTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal, 20)
                    .padding(.top, 14)

                    if let displayedError = errorMessage ?? activePairing?.error, !displayedError.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(displayedError)
                                .font(.caption)
                                .foregroundStyle(.primary)
                            Spacer()
                            if selectedTab == .googleSignIn {
                                Button("Retry") {
                                    self.errorMessage = nil
                                    self.localPairing = nil
                                    self.webViewID = UUID()
                                    if let stage = state.status.activePairing?.stage, stage == "failed" || stage == "cancelled" {
                                        Task { await state.cancelPairing() }
                                    }
                                }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(10)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 20)
                    }

                    Group {
                        switch selectedTab {
                        case .googleSignIn:
                            googleSignInTab
                        case .pasteCookies:
                            pasteCookiesTab
                        case .qrCode:
                            qrCodeTab
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            Divider()
            footer
        }
        .frame(width: 580, height: 560)
        .onChange(of: state.status.activePairing) { _, updated in
            if let p = updated, p.stage == "failed" || p.stage == "cancelled" {
                if let err = p.error, !err.isEmpty {
                    errorMessage = err
                }
                localPairing = nil
                isWorking = false
            } else if updated == nil && state.status.state != .pairing {
                localPairing = nil
                isWorking = false
            }
        }
        .onDisappear {
            let stage = activePairing?.stage
            if stage != "paired" && (isWorking || state.status.state == .pairing || stage != nil) {
                Task { await state.cancelPairing() }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 42, height: 42)
                Image(systemName: "message.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Pair with Google Messages")
                    .font(.headline)
                Text("Sign in with the same Google Account used in Google Messages on your Android phone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    private var googleSignInTab: some View {
        VStack(spacing: 8) {
            if isWorking {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    Text("Contacting your Android phone…")
                        .font(.headline)
                    Text("Make sure Google Messages is signed into the same Google Account under Account menu → Device pairing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GoogleWebLoginView { cookies in
                    startGaia(cookies: cookies)
                }
                .id(webViewID)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                )
                .padding(.horizontal, 20)

                Text("If Google asks you to use a standard browser, switch to the \"Cookies / cURL\" tab above.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            }
        }
    }

    private var pasteCookiesTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("How to pair via your regular browser:")
                    .font(.subheadline.weight(.semibold))
                Text("1. Click \"Open Messages for Web\" below and sign in to your Google Account.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("2. Open Browser DevTools → Network → click any request to messages.google.com → copy the Cookie header (or right-click → Copy as cURL).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("3. Paste below and click Start Emoji Pairing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                if let url = URL(string: "https://accounts.google.com/AccountChooser?continue=https%3A%2F%2Fmessages.google.com%2Fweb%2Fconfig") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Label("Open Google Messages Config in Browser", systemImage: "safari")
            }
            .buttonStyle(.bordered)

            TextEditor(text: $rawCookieInput)
                .font(.system(size: 11.5, design: .monospaced))
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                )

            HStack {
                Spacer()
                Button {
                    startGaia(rawCookies: rawCookieInput)
                } label: {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Start Emoji Pairing")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(rawCookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isWorking)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private var qrCodeTab: some View {
        VStack(spacing: 14) {
            Text("Note: Google retired QR code pairing in the US and several regions. Use Google Sign-In above if QR pairing fails.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)

            if let qr = activePairing?.qrData, let img = makeQRImage(from: qr) {
                Image(nsImage: img)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 210, height: 210)
                    .padding(14)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
                    .shadow(radius: 4)
                Text("Scan in Google Messages → Device pairing → Switch to QR pairing")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button("Generate QR Code") {
                    startQR()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emojiVerificationView(emoji: String) -> some View {
        VStack(spacing: 18) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 136, height: 136)
                Text(emoji)
                    .font(.system(size: 74))
            }

            Text("Tap this emoji on your Android phone")
                .font(.title2.weight(.semibold))

            Text("Open Google Messages on your phone. A verification prompt will appear — tap the matching emoji above to finish pairing.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)

            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for phone confirmation…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button("Cancel Pairing") {
                Task {
                    await state.cancelPairing()
                    localPairing = nil
                    isWorking = false
                }
            }
            .buttonStyle(.bordered)
            Spacer()
        }
        .padding(24)
    }

    private var footer: some View {
        HStack {
            Spacer()

            Button("Close") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func startGaia(rawCookies: String? = nil, cookies: [String: String]? = nil) {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                let st = try await state.startGaiaPairing(rawCookies: rawCookies, cookies: cookies)
                localPairing = st
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func startQR() {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                let st = try await state.startQRPairing()
                localPairing = st
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func makeQRImage(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }
}
