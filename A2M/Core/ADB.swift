import Foundation

enum ADBError: LocalizedError {
    case notFound
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "Android Platform Tools aren't installed. Open Setup Assistant from the A2M menu to install them."
        case .failed(let message):
            return message
        }
    }
}

/// Collects a child process's output from two reader threads safely.
private final class OutputBox {
    private let lock = NSLock()
    private var out = Data(), err = Data()
    func setOut(_ d: Data) { lock.withLock { out = d } }
    func setErr(_ d: Data) { lock.withLock { err = d } }
    func snapshot() -> (Data, Data) { lock.withLock { (out, err) } }
}

/// Thin async wrapper around the `adb` command-line tool.
enum ADB {
    /// Where adb lives. Prefers an adb the user already has (Homebrew, Android Studio) so A2M shares its
    /// server instead of fighting it; otherwise the copy A2M's setup assistant installed.
    static var path: String? {
        pathLock.lock(); defer { pathLock.unlock() }
        if let cachedPath, FileManager.default.isExecutableFile(atPath: cachedPath) { return cachedPath }
        cachedPath = resolvePath()
        return cachedPath
    }

    private static let pathLock = NSLock()
    private static var cachedPath: String?

    /// Call after installing or removing tools so the next lookup searches again.
    static func refreshPath() {
        pathLock.lock(); cachedPath = nil; pathLock.unlock()
    }

    private static func resolvePath() -> String? {
        let env = ProcessInfo.processInfo.environment
        let candidates: [String?] = [
            UserDefaults.standard.string(forKey: "customADBPath"),
            Bundle.main.path(forAuxiliaryExecutable: "adb"),
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            env["ANDROID_HOME"].map { $0 + "/platform-tools/adb" },
            env["ANDROID_SDK_ROOT"].map { $0 + "/platform-tools/adb" },
            PlatformToolsInstaller.managedADB.path,
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isAvailable: Bool { path != nil }

    /// True when A2M is using the copy it installed itself.
    static var usingManagedCopy: Bool { path == PlatformToolsInstaller.managedADB.path }

    struct Result {
        let status: Int32
        let data: Data
        let stderr: String
        var stdout: String { String(decoding: data, as: UTF8.self) }
        var ok: Bool { status == 0 }
        var combined: String { (stdout + "\n" + stderr).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Runs `adb [-s serial] args...` and waits for it to finish.
    @discardableResult
    static func run(_ args: [String], serial: String? = nil, timeout: TimeInterval = 30) async throws -> Result {
        guard let path else { throw ADBError.notFound }
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = (serial.map { ["-s", $0] } ?? []) + args
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    cont.resume(throwing: error)
                    return
                }
                let collected = OutputBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { collected.setOut(out.fileHandleForReading.readDataToEndOfFile()); group.leave() }
                group.enter()
                DispatchQueue.global().async { collected.setErr(err.fileHandleForReading.readDataToEndOfFile()); group.leave() }
                let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                process.waitUntilExit()
                killer.cancel()
                // A forked grandchild (e.g. a freshly started adb server) could keep the pipes open; don't hang on it.
                _ = group.wait(timeout: .now() + 3)
                let (outData, errData) = collected.snapshot()
                cont.resume(returning: Result(status: process.terminationStatus,
                                              data: outData,
                                              stderr: String(decoding: errData, as: UTF8.self)))
            }
        }
    }

    /// Fire-and-forget command (used during teardown, where we can't await).
    static func detached(_ args: [String], serial: String? = nil) {
        guard let path else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = (serial.map { ["-s", $0] } ?? []) + args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try? process.run()
    }

    /// Starts a long-running adb process, streaming its output line by line.
    static func spawn(_ args: [String], serial: String?, onLine: @escaping (String) -> Void) throws -> (Process, Pipe) {
        guard let path else { throw ADBError.notFound }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = (serial.map { ["-s", $0] } ?? []) + args
        let output = Pipe()
        let input = Pipe() // keep stdin open for the lifetime of the process
        process.standardOutput = output
        process.standardError = output
        process.standardInput = input
        var buffer = ""
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            buffer += String(decoding: data, as: UTF8.self)
            while let range = buffer.range(of: "\n") {
                let line = String(buffer[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                buffer.removeSubrange(..<range.upperBound)
                if !line.isEmpty { onLine(line) }
            }
        }
        try process.run()
        return (process, input)
    }

    /// Port of the local adb server (honours ANDROID_ADB_SERVER_PORT like adb itself).
    static var serverPort: UInt16 {
        ProcessInfo.processInfo.environment["ANDROID_ADB_SERVER_PORT"].flatMap(UInt16.init) ?? 5037
    }

    static func startServer() {
        detached(["start-server"])
    }
}
