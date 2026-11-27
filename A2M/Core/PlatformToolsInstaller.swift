import Foundation
import Observation
import Security

/// Downloads Google's official Android Platform Tools (adb) into A2M's own folder, verifies that the
/// binary is signed by Google, and makes it available to the app — no Homebrew or Android Studio needed.
@Observable
final class PlatformToolsInstaller: @unchecked Sendable { // state is only mutated on the main queue
    enum State: Equatable {
        case idle
        case downloading(received: Int64, total: Int64)
        case installing(String)
        case done(version: String)
        case failed(String)
    }

    private(set) var state: State = .idle

    static let officialURL = URL(string: "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip")!
    static let termsURL = URL(string: "https://developer.android.com/studio/terms")!
    /// Google LLC's Apple Developer ID team.
    static let googleTeamID = "EQHXZ8M8AV"

    /// ~/Library/Application Support/A2M
    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("A2M", isDirectory: true)
    }

    static var installDirectory: URL { supportDirectory.appendingPathComponent("platform-tools", isDirectory: true) }
    static var managedADB: URL { installDirectory.appendingPathComponent("adb") }

    @ObservationIgnored private var task: URLSessionDownloadTask?

    var isBusy: Bool {
        switch state {
        case .downloading, .installing: return true
        default: return false
        }
    }

    // MARK: - Install

    @MainActor
    func install() async {
        guard !isBusy else { return }
        state = .downloading(received: 0, total: 0)
        do {
            let zip = try await download()
            defer { try? FileManager.default.removeItem(at: zip) }
            state = .installing("Installing and verifying Google's signature…")
            let version = try await Task.detached(priority: .userInitiated) {
                try Self.installFromZip(zip)
            }.value
            ADB.refreshPath()
            ADB.startServer()
            state = .done(version: version)
        } catch is CancellationError {
            state = .idle
        } catch {
            state = .failed(Self.describe(error))
        }
    }

    func cancel() {
        task?.cancel()
    }

    @MainActor
    private func download() async throws -> URL {
        var source = Self.officialURL
        #if DEBUG
        // Development-only hook: point the installer at a local copy of the zip.
        if let override = UserDefaults.standard.string(forKey: "PlatformToolsURL").flatMap(URL.init(string:)) { source = override }
        #endif
        return try await withCheckedThrowingContinuation { cont in
            let delegate = DownloadDelegate()
            delegate.onProgress = { [weak self] received, total in
                DispatchQueue.main.async {
                    guard let self, case .downloading = self.state else { return }
                    self.state = .downloading(received: received, total: max(total, 0))
                }
            }
            delegate.onComplete = { result in cont.resume(with: result) }
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: source)
            self.task = task
            task.resume()
            session.finishTasksAndInvalidate() // releases the delegate once the download ends
        }
    }

    /// Reports exact byte counts as they arrive and hands back the finished file.
    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        var onProgress: ((Int64, Int64) -> Void)?
        var onComplete: ((Result<URL, Error>) -> Void)?
        private var finished = false
        private let lock = NSLock()

        private func finish(_ result: Result<URL, Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            lock.unlock()
            onComplete?(result)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                finish(.failure(InstallError.server(http.statusCode)))
                return
            }
            // The temporary file is deleted when this method returns; keep our own copy.
            let kept = FileManager.default.temporaryDirectory.appendingPathComponent("a2m-platform-tools-\(UUID().uuidString).zip")
            do {
                try FileManager.default.moveItem(at: location, to: kept)
                finish(.success(kept))
            } catch {
                finish(.failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let error else { return }
            let ns = error as NSError
            finish(.failure(ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled ? CancellationError() : error))
        }
    }

    enum InstallError: LocalizedError {
        case server(Int), corrupt, notSigned, wontRun(String)

        var errorDescription: String? {
            switch self {
            case .server(let code): return "Google's download server returned an error (\(code)). Please try again in a moment."
            case .corrupt: return "The download was incomplete or damaged. Please try again."
            case .notSigned: return "The downloaded tools aren't signed by Google, so A2M didn't install them."
            case .wontRun(let detail): return "The tools were installed but didn't start: \(detail)"
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "Your Mac seems to be offline. Connect to the internet and try again."
            case NSURLErrorTimedOut:
                return "The download timed out. Check your connection and try again."
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
                return "Couldn't reach Google's download server. Check your connection, VPN or firewall and try again."
            default:
                break
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// Unzips into a staging folder, verifies, then swaps it into place atomically. Returns adb's version.
    private static func installFromZip(_ zip: URL) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        // Clear out anything a previously interrupted install left behind.
        for leftover in (try? fm.contentsOfDirectory(at: supportDirectory, includingPropertiesForKeys: nil)) ?? []
        where leftover.lastPathComponent.hasPrefix("staging-") {
            try? fm.removeItem(at: leftover)
        }
        let staging = supportDirectory.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        do {
            try runTool("/usr/bin/ditto", ["-x", "-k", zip.path, staging.path])
        } catch {
            throw InstallError.corrupt
        }
        let unpacked = staging.appendingPathComponent("platform-tools", isDirectory: true)
        let adb = unpacked.appendingPathComponent("adb")
        guard fm.isExecutableFile(atPath: adb.path) else { throw InstallError.corrupt }

        // Only ever run tools that Google signed.
        guard isSignedByGoogle(adb) else { throw InstallError.notSigned }
        _ = try? runTool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", unpacked.path])

        let version = try adbVersion(adb)

        if fm.fileExists(atPath: installDirectory.path) {
            _ = try fm.replaceItemAt(installDirectory, withItemAt: unpacked)
        } else {
            try fm.moveItem(at: unpacked, to: installDirectory)
        }
        return version
    }

    /// Checks the code signature is valid and issued to Google LLC's Developer ID.
    static func isSignedByGoogle(_ url: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(googleTeamID)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess
    }

    static func adbVersion(_ adb: URL) throws -> String {
        let out = try runTool(adb.path, ["version"])
        // "Android Debug Bridge version 1.0.41\nVersion 37.0.1-15733141\n…"
        let lines = out.split(separator: "\n").map(String.init)
        if let v = lines.first(where: { $0.hasPrefix("Version ") }) {
            return String(v.dropFirst("Version ".count)).components(separatedBy: "-").first ?? v
        }
        guard let first = lines.first, first.contains("Android Debug Bridge") else {
            throw InstallError.wontRun(out.isEmpty ? "no response" : out)
        }
        return first.replacingOccurrences(of: "Android Debug Bridge version ", with: "")
    }

    @discardableResult
    private static func runTool(_ path: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else {
            throw InstallError.wontRun(out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out
    }
}
