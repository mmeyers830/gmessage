import Foundation
import Security

public struct CoreEndpoint: Sendable {
    public let baseURL: URL
    public let token: String
}

public final class CoreProcessManager: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var isStopping = false
    private var endpoint: CoreEndpoint?
    private let token: String
    private let dataDir: String?
    public var onUnexpectedExit: (@Sendable (Int32) -> Void)?

    public init(dataDir: String? = nil) {
        self.token = Self.generateToken()
        self.dataDir = dataDir
    }

    public func start() async throws -> CoreEndpoint {
        if let existing = currentEndpoint() {
            return existing
        }
        guard let binaryURL = Self.locateCoreBinary() else {
            throw NSError(
                domain: "GMessage.CoreProcess",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not find gmessage-core helper binary. Run `make build` first."]
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = binaryURL
            var args = ["--port", "0", "--token", token, "--watch-stdin"]
            if let dir = dataDir {
                args.append(contentsOf: ["--data-dir", dir])
            }
            proc.arguments = args

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            proc.standardInput = stdinPipe
            proc.standardOutput = stdoutPipe
            proc.standardError = stderrPipe

            final class LineReaderState: @unchecked Sendable {
                let lock = NSLock()
                var resumed = false
                var buffer = Data()
            }
            let readerState = LineReaderState()
            @discardableResult
            @Sendable func finish(_ result: Result<CoreEndpoint, Error>) -> Bool {
                readerState.lock.lock()
                defer { readerState.lock.unlock() }
                guard !readerState.resumed else { return false }
                readerState.resumed = true
                continuation.resume(with: result)
                return true
            }

            stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                readerState.lock.lock()
                readerState.buffer.append(chunk)
                var lines: [Data] = []
                while let newlineRange = readerState.buffer.firstRange(of: Data([0x0A])) {
                    lines.append(readerState.buffer.subdata(in: 0..<newlineRange.lowerBound))
                    readerState.buffer.removeSubrange(0..<newlineRange.upperBound)
                }
                readerState.lock.unlock()
                for lineData in lines {
                    if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                       let ready = obj["ready"] as? Bool, ready,
                       let addr = obj["addr"] as? String,
                       let url = URL(string: "http://\(addr)"),
                       let self {
                        let ep = CoreEndpoint(baseURL: url, token: self.token)
                        self.lock.lock()
                        let isCurrent = (self.process === proc)
                        if isCurrent {
                            self.endpoint = ep
                        }
                        self.lock.unlock()
                        stdoutPipe.fileHandleForReading.readabilityHandler = nil
                        if isCurrent {
                            finish(.success(ep))
                        }
                    }
                }
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                if let line = String(data: data, encoding: .utf8) {
                    NSLog("[gmessage-core] %@", line.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }

            proc.terminationHandler = { [weak self] terminated in
                guard let self else { return }
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                self.lock.lock()
                guard self.process === terminated else {
                    self.lock.unlock()
                    return
                }
                let stopping = self.isStopping
                let hadStarted = self.endpoint != nil
                let exitCallback = self.onUnexpectedExit
                self.process = nil
                self.stdinPipe = nil
                self.endpoint = nil
                self.lock.unlock()

                if !stopping {
                    finish(.failure(NSError(
                        domain: "GMessage.CoreProcess",
                        code: Int(terminated.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: "gmessage-core exited unexpectedly (status \(terminated.terminationStatus))"]
                    )))
                    if hadStarted {
                        exitCallback?(terminated.terminationStatus)
                    }
                }
            }

            // Register active process and clear isStopping BEFORE proc.run() so early exits can't race
            lock.lock()
            self.process = proc
            self.stdinPipe = stdinPipe
            self.isStopping = false
            lock.unlock()

            do {
                try proc.run()
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                lock.lock()
                if self.process === proc {
                    self.process = nil
                    self.stdinPipe = nil
                    self.endpoint = nil
                }
                lock.unlock()
                finish(.failure(error))
                return
            }

            // Timeout guard: if core never reports ready, terminate it to prevent orphan leaks
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak self] in
                let didTimeout = finish(.failure(NSError(
                    domain: "GMessage.CoreProcess",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for gmessage-core to start"]
                )))
                guard didTimeout else { return }
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                if let self {
                    self.lock.lock()
                    if self.process === proc {
                        self.process = nil
                        self.stdinPipe = nil
                        self.endpoint = nil
                    }
                    self.lock.unlock()
                }
                try? stdinPipe.fileHandleForWriting.close()
                if proc.isRunning {
                    proc.terminate()
                }
            }
        }
    }

    public func stop() {
        lock.lock()
        isStopping = true
        let proc = process
        let pipe = stdinPipe
        process = nil
        stdinPipe = nil
        endpoint = nil
        lock.unlock()
        try? pipe?.fileHandleForWriting.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    public func currentEndpoint() -> CoreEndpoint? {
        lock.lock()
        defer { lock.unlock() }
        return endpoint
    }

    public static func locateCoreBinary() -> URL? {
        let fm = FileManager.default
        if let envPath = ProcessInfo.processInfo.environment["GMESSAGE_CORE_PATH"],
           fm.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }

        // 1. Inside .app bundle: Contents/Helpers/gmessage-core
        let bundleURL = Bundle.main.bundleURL
        let helperURL = bundleURL
            .appendingPathComponent("Contents")
            .appendingPathComponent("Helpers")
            .appendingPathComponent("gmessage-core")
        if fm.isExecutableFile(atPath: helperURL.path) {
            return helperURL
        }

        // 2. Sibling to executable
        if let execURL = Bundle.main.executableURL {
            let sibling = execURL.deletingLastPathComponent().appendingPathComponent("gmessage-core")
            if fm.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }

        // 3. Development workspace paths relative to current working directory
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        let devCandidates = [
            cwd.appendingPathComponent("build/gmessage-core"),
            cwd.deletingLastPathComponent().appendingPathComponent("build/gmessage-core")
        ]
        for candidate in devCandidates where fm.isExecutableFile(atPath: candidate.path) {
            return candidate
        }

        return nil
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
