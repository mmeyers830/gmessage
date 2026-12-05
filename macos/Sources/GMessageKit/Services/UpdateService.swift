import AppKit
import CryptoKit
import Foundation
import Observation

public struct GitHubRelease: Decodable, Sendable {
    public struct Asset: Decodable, Sendable {
        public let name: String
        public let browserDownloadURL: URL
        public let size: Int64

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
        }
    }

    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlURL: URL
    public let prerelease: Bool
    public let draft: Bool
    public let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case prerelease
        case draft
        case assets
    }

    public var cleanVersion: String {
        tagName.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
    }
}

public struct AvailableUpdate: Sendable, Equatable {
    public let version: String
    public let title: String
    public let releaseNotes: String
    public let releasePageURL: URL
    public let downloadURL: URL
    public let assetName: String
    public let assetSize: Int64
    public let checksumURL: URL?
}

@MainActor
@Observable
public final class UpdateService {
    public static let shared = UpdateService()

    public static let githubRepo = "mmeyers830/gmessage"

    public enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(AvailableUpdate)
        case downloading(progress: Double)
        case verifying
        case installing
        case error(String)
    }

    public var status: Status = .idle
    public var showUpdateSheet: Bool = false
    public var lastCheckedAt: Date?

    public var automaticallyCheckForUpdates: Bool {
        didSet {
            UserDefaults.standard.set(automaticallyCheckForUpdates, forKey: "gmessage.autoCheckUpdates")
        }
    }

    @ObservationIgnored public var onBeforeRelaunch: (() -> Void)?
    @ObservationIgnored private var backgroundTimerTask: Task<Void, Never>?

    public var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    private var skippedVersion: String? {
        get { UserDefaults.standard.string(forKey: "gmessage.skippedUpdateVersion") }
        set { UserDefaults.standard.set(newValue, forKey: "gmessage.skippedUpdateVersion") }
    }

    private init() {
        let ud = UserDefaults.standard
        self.automaticallyCheckForUpdates = ud.object(forKey: "gmessage.autoCheckUpdates") as? Bool ?? true
        if let ts = ud.object(forKey: "gmessage.lastUpdateCheck") as? TimeInterval, ts > 0 {
            self.lastCheckedAt = Date(timeIntervalSince1970: ts)
        }
    }

    public func startAutomaticChecks() {
        backgroundTimerTask?.cancel()
        backgroundTimerTask = Task { [weak self] in
            // Gentle startup delay so launch stays snappy
            try? await Task.sleep(for: .seconds(6))
            while !Task.isCancelled {
                guard let self else { return }
                if self.automaticallyCheckForUpdates {
                    let shouldCheck: Bool
                    if let last = self.lastCheckedAt {
                        shouldCheck = Date().timeIntervalSince(last) >= 6 * 3600
                    } else {
                        shouldCheck = true
                    }
                    if shouldCheck {
                        await self.checkForUpdates(userInitiated: false)
                    }
                }
                try? await Task.sleep(for: .seconds(12 * 3600))
            }
        }
    }

    public func checkForUpdates(userInitiated: Bool) async {
        if case .downloading = status { return }
        if case .installing = status { return }

        status = .checking
        if userInitiated {
            showUpdateSheet = true
        }

        do {
            let url = URL(string: "https://api.github.com/repos/\(Self.githubRepo)/releases/latest")!
            var req = URLRequest(url: url)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("GMessage/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 15

            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw UpdateError.network("Invalid response from GitHub")
            }
            if http.statusCode == 404 {
                recordCheckTime()
                status = .upToDate
                return
            }
            guard (200...299).contains(http.statusCode) else {
                throw UpdateError.network("GitHub returned HTTP \(http.statusCode)")
            }

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            recordCheckTime()

            guard !release.draft, !release.prerelease else {
                status = .upToDate
                return
            }

            let remoteVersion = release.cleanVersion
            guard Self.isNewer(remote: remoteVersion, than: currentVersion) else {
                status = .upToDate
                return
            }

            if !userInitiated, skippedVersion == remoteVersion {
                status = .idle
                return
            }

            guard let asset = Self.selectBestAsset(from: release.assets) else {
                throw UpdateError.noCompatibleAsset
            }
            let checksumAsset = release.assets.first(where: {
                $0.name.lowercased().contains("sha256") || $0.name.lowercased().hasSuffix(".sha256")
            })

            let update = AvailableUpdate(
                version: remoteVersion,
                title: (release.name?.isEmpty == false ? release.name! : "GMessage \(remoteVersion)"),
                releaseNotes: release.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                releasePageURL: release.htmlURL,
                downloadURL: asset.browserDownloadURL,
                assetName: asset.name,
                assetSize: asset.size,
                checksumURL: checksumAsset?.browserDownloadURL
            )
            status = .available(update)
            showUpdateSheet = true
        } catch {
            if userInitiated {
                status = .error(error.localizedDescription)
            } else {
                status = .idle
            }
        }
    }

    public func skipUpdate(_ update: AvailableUpdate) {
        skippedVersion = update.version
        status = .idle
        showUpdateSheet = false
    }

    public func downloadAndInstall(_ update: AvailableUpdate) async {
        // Ensure we are running from an installed .app bundle we can replace
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app" else {
            NSWorkspace.shared.open(update.releasePageURL)
            status = .error("Opened release page — automatic install requires running from GMessage.app.")
            return
        }

        let parentDir = appURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            NSWorkspace.shared.open(update.releasePageURL)
            status = .error("Cannot write to \(parentDir.path). Opened release page for manual download.")
            return
        }

        status = .downloading(progress: 0.02)

        do {
            // 1. Download zip archive with progress
            let zipData = try await downloadWithProgress(from: update.downloadURL, expectedBytes: update.assetSize)

            // 2. Verify SHA-256 if checksum manifest is published
            status = .verifying
            if let checksumURL = update.checksumURL {
                let (sumData, sumResp) = try await URLSession.shared.data(from: checksumURL)
                if let http = sumResp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let sumText = String(data: sumData, encoding: .utf8),
                   let expectedHash = Self.parseSHA256(from: sumText, forAsset: update.assetName) {
                    let actualHash = Self.sha256Hex(zipData)
                    guard actualHash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                        throw UpdateError.checksumMismatch
                    }
                }
            }

            // 3. Extract archive to a clean staging directory
            status = .installing
            let fm = FileManager.default
            let stagingDir = fm.temporaryDirectory.appendingPathComponent("GMessageUpdate-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            let zipFile = stagingDir.appendingPathComponent(update.assetName)
            try zipData.write(to: zipFile, options: .atomic)

            let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

            try runTool("/usr/bin/ditto", args: ["-x", "-k", zipFile.path, extractDir.path])

            // Locate GMessage.app in extracted directory
            guard let newAppURL = findAppBundle(in: extractDir) else {
                throw UpdateError.extractionFailed("GMessage.app not found inside update archive.")
            }

            // Verify code signature integrity on the extracted bundle
            try runTool("/usr/bin/codesign", args: ["--verify", "--deep", "--strict", newAppURL.path])

            // 4. Write detached atomic swap + relaunch script
            let pid = ProcessInfo.processInfo.processIdentifier
            let scriptURL = stagingDir.appendingPathComponent("apply-update.sh")
            let script = """
            #!/bin/sh
            set -e
            OLD_PID="\(pid)"
            TARGET="\(shellEscape(appURL.path))"
            NEW_APP="\(shellEscape(newAppURL.path))"
            STAGING="\(shellEscape(stagingDir.path))"
            BACKUP="${TARGET}.previous"

            # Wait up to 15s for the current app process to exit cleanly
            i=0
            while kill -0 "$OLD_PID" 2>/dev/null && [ $i -lt 75 ]; do
                sleep 0.2
                i=$((i + 1))
            done

            rm -rf "$BACKUP"
            if [ -e "$TARGET" ]; then
                mv "$TARGET" "$BACKUP"
            fi
            if mv "$NEW_APP" "$TARGET"; then
                rm -rf "$BACKUP"
            else
                if [ -e "$BACKUP" ]; then
                    mv "$BACKUP" "$TARGET"
                fi
                exit 1
            fi

            /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
            /usr/bin/open -n "$TARGET"
            rm -rf "$STAGING"
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            // Stop embedded helper cleanly before quitting
            onBeforeRelaunch?()

            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
            launcher.arguments = ["-c", "nohup \"\(scriptURL.path)\" >/dev/null 2>&1 &"]
            try launcher.run()

            // Quit current app so the updater swaps and relaunches immediately
            NSApp.terminate(nil)
        } catch {
            status = .error(error.localizedDescription)
        }
    }

    // MARK: - Helpers

    private func recordCheckTime() {
        let now = Date()
        lastCheckedAt = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: "gmessage.lastUpdateCheck")
    }

    private func downloadWithProgress(from url: URL, expectedBytes: Int64) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue("GMessage/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw UpdateError.network("Failed to download update archive")
        }
        let total = max(expectedBytes, resp.expectedContentLength)
        var result = Data()
        if total > 0 {
            result.reserveCapacity(Int(min(total, 200_000_000)))
        }
        var buffer = [UInt8]()
        buffer.reserveCapacity(65536)
        var lastReported = 0.0

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 65536 {
                result.append(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                if total > 0 {
                    let frac = min(0.99, Double(result.count) / Double(total))
                    if frac - lastReported >= 0.02 {
                        lastReported = frac
                        status = .downloading(progress: frac)
                    }
                }
            }
        }
        if !buffer.isEmpty {
            result.append(contentsOf: buffer)
        }
        status = .downloading(progress: 1.0)
        return result
    }

    private func findAppBundle(in dir: URL) -> URL? {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            if let direct = items.first(where: { $0.pathExtension == "app" }) {
                return direct
            }
            for item in items {
                if let nested = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil),
                   let app = nested.first(where: { $0.pathExtension == "app" }) {
                    return app
                }
            }
        }
        return nil
    }

    private func runTool(_ path: String, args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw UpdateError.extractionFailed(errText.isEmpty ? "\(path) exited with \(proc.terminationStatus)" : errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func shellEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\"", with: "\\\"")
    }

    // MARK: - Pure Static Helpers (Unit Tested)

    public nonisolated static func isNewer(remote: String, than current: String) -> Bool {
        let rParts = parseVersionParts(remote)
        let cParts = parseVersionParts(current)
        let count = max(rParts.count, cParts.count)
        for i in 0..<count {
            let rv = i < rParts.count ? rParts[i] : 0
            let cv = i < cParts.count ? cParts[i] : 0
            if rv != cv {
                return rv > cv
            }
        }
        return false
    }

    private nonisolated static func parseVersionParts(_ v: String) -> [Int] {
        let cleaned = v.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
            .split(separator: "-").first.map(String.init) ?? ""
        return cleaned.split(separator: ".").map { Int($0) ?? 0 }
    }

    public nonisolated static func selectBestAsset(from assets: [GitHubRelease.Asset]) -> GitHubRelease.Asset? {
        let zips = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        #if arch(arm64)
        let archToken = "arm64"
        #else
        let archToken = "x86_64"
        #endif
        if let universal = zips.first(where: { $0.name.lowercased().contains("universal") }) {
            return universal
        }
        if let archMatch = zips.first(where: { $0.name.lowercased().contains(archToken) }) {
            return archMatch
        }
        return zips.first
    }

    public nonisolated static func parseSHA256(from manifest: String, forAsset assetName: String) -> String? {
        for rawLine in manifest.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }
            let hash = parts[0]
            let file = parts[1].replacingOccurrences(of: "*", with: "")
            if file == assetName || file.hasSuffix("/" + assetName) {
                return hash
            }
        }
        return nil
    }

    public nonisolated static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

public enum UpdateError: LocalizedError {
    case network(String)
    case noCompatibleAsset
    case checksumMismatch
    case extractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .network(let msg): return msg
        case .noCompatibleAsset: return "No compatible macOS download found for this release."
        case .checksumMismatch: return "Downloaded update failed SHA-256 checksum verification."
        case .extractionFailed(let msg): return "Update install failed: \(msg)"
        }
    }
}
