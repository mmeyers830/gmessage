import SwiftUI

public struct UpdateSheetView: View {
    @Bindable public var updater: UpdateService

    public init(updater: UpdateService) {
        self.updater = updater
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.system(size: 16, weight: .semibold))
                    Text("Current version: v\(updater.currentVersion)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            contentBody

            HStack {
                footerButtons
            }
        }
        .padding(20)
        .frame(width: 430)
    }

    private var headerTitle: String {
        switch updater.status {
        case .checking:
            return "Checking for Updates…"
        case .upToDate:
            return "You're Up to Date"
        case .available(let u):
            return "Update Available — v\(u.version)"
        case .downloading:
            return "Downloading Update…"
        case .verifying:
            return "Verifying Update…"
        case .installing:
            return "Installing Update…"
        case .error:
            return "Update Check Failed"
        case .idle:
            return "Software Update"
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch updater.status {
        case .checking:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Checking GitHub Releases for a newer version of GMessage…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 12)

        case .upToDate, .idle:
            Text("GMessage v\(updater.currentVersion) is currently the newest version available.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)

        case .available(let update):
            VStack(alignment: .leading, spacing: 8) {
                Text("A new version of GMessage is ready to install. Your paired Google session and message history will stay intact.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)

                let blocks = UpdateService.formattedReleaseNotes(from: update.releaseNotes)
                if !blocks.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                                switch block {
                                case .heading(let text):
                                    Text(text)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .padding(.top, 2)
                                case .bullet(let text):
                                    HStack(alignment: .top, spacing: 6) {
                                        Text("•")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.secondary)
                                        markdownInlineText(text)
                                            .font(.system(size: 12))
                                    }
                                case .paragraph(let text):
                                    markdownInlineText(text)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                    }
                    .frame(maxHeight: 160)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
                }

                HStack {
                    if update.assetSize > 0 {
                        Text("Download size: \(ByteCountFormatter.string(fromByteCount: update.assetSize, countStyle: .file))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Link("Release Notes on GitHub", destination: update.releasePageURL)
                        .font(.system(size: 11))
                }
            }

        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: progress, total: 1.0)
                Text("Downloading… \(Int(progress * 100))%")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)

        case .verifying:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Verifying SHA-256 checksum…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)

        case .installing:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Installing and relaunching GMessage…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)

        case .error(let msg):
            Text(msg)
                .font(.system(size: 12.5))
                .foregroundStyle(.red)
                .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var footerButtons: some View {
        switch updater.status {
        case .available(let update):
            Button("Skip This Version") {
                updater.skipUpdate(update)
            }
            Spacer()
            Button("Later") {
                updater.showUpdateSheet = false
            }
            .keyboardShortcut(.cancelAction)
            Button("Install & Relaunch") {
                Task { await updater.downloadAndInstall(update) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)

        case .downloading, .verifying, .installing:
            Spacer()
            Button("Hide") {
                updater.showUpdateSheet = false
            }

        case .error:
            Button("Open Releases Page") {
                if let url = URL(string: "https://github.com/\(UpdateService.githubRepo)/releases") {
                    NSWorkspace.shared.open(url)
                }
            }
            Spacer()
            Button("Close") {
                updater.showUpdateSheet = false
            }
            .keyboardShortcut(.cancelAction)
            Button("Try Again") {
                Task { await updater.checkForUpdates(userInitiated: true) }
            }
            .buttonStyle(.borderedProminent)

        default:
            Spacer()
            Button("OK") {
                updater.showUpdateSheet = false
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func markdownInlineText(_ raw: String) -> Text {
        if let attr = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(attr)
        }
        return Text(raw)
    }
}
