import Foundation

/// Android settings A2M changes on the phone while mirroring — and always puts back.
///
/// The phone's own value is saved on the Mac before anything changes (persisted, so a crash, a dropped
/// link or a phone restart can't lose it), and put back when mirroring ends — only if A2M's value is
/// still in place, so a change made on the phone meanwhile is kept. A2M's own value is never mistaken for
/// the phone's: if the phone already has it (left over from an earlier session), nothing is saved over
/// the real original. If the Mac can't reach the phone when mirroring ends, the phone's safety net
/// (TouchHelper cleanup) or the next connection puts it back.
enum DeviceSetting: String, CaseIterable {
    /// The screen-off timeout: long while mirroring, so the phone doesn't lock mid-session.
    case screenOffTimeout
    /// Android's "Show taps" (only when that option is on in A2M's settings).
    case showTouches
    /// The developer setting that shows Android's desktop on extra screens (experimental Desktop Mode,
    /// only with the user's OK).
    case forceDesktopMode

    var key: String {
        switch self {
        case .screenOffTimeout: return "screen_off_timeout"
        case .showTouches: return "show_touches"
        case .forceDesktopMode: return "force_desktop_mode_on_external_displays"
        }
    }

    /// Android's settings table it lives in.
    var namespace: String { self == .forceDesktopMode ? "global" : "system" }

    /// The value A2M sets while mirroring.
    var mirroringValue: String {
        switch self {
        case .screenOffTimeout: return "86400000" // 24 hours
        case .showTouches, .forceDesktopMode: return "1"
        }
    }

    /// Only plain values are ever saved or sent to a shell: a number, or "null" (not set).
    fileprivate func isValid(_ value: String) -> Bool {
        if value == "null" { return true }
        switch self {
        case .screenOffTimeout: return value.range(of: #"^[0-9]{1,12}$"#, options: .regularExpression) != nil
        case .showTouches, .forceDesktopMode: return value == "0" || value == "1"
        }
    }
}

enum DeviceSettings {
    private static let savedKey = "A2M.SavedDeviceSettings" // [deviceID: [setting key: original value or "null"]]
    private static let lock = NSLock()
    /// Bumped by every apply/restore, so a slow restore check can't undo a newer session's work.
    nonisolated(unsafe) private static var epochs: [String: Int] = [:]
    /// When a restore was last sent: a new session waits for it to land before setting things up, so a
    /// late restore can't undo the new session's values (closing and reopening a window quickly).
    nonisolated(unsafe) private static var lastRestore: [String: Date] = [:]
    static let restoreSettleTime: TimeInterval = 1.5
    /// The epoch of the device's latest restore.
    nonisolated(unsafe) private static var restoreEpochs: [String: Int] = [:]

    private static func withSaved<T>(_ body: (inout [String: [String: String]]) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        var saved = UserDefaults.standard.dictionary(forKey: savedKey) as? [String: [String: String]] ?? [:]
        let before = saved
        let result = body(&saved)
        if saved != before { UserDefaults.standard.set(saved, forKey: savedKey) }
        return result
    }

    /// Bumps the device's epoch; with `ifCurrent`, only if nothing else has since it was read (else nil).
    private static func bumpEpoch(_ deviceID: String, ifCurrent expected: Int? = nil) -> Int? {
        lock.lock(); defer { lock.unlock() }
        if let expected, (epochs[deviceID] ?? 0) != expected { return nil }
        let next = (epochs[deviceID] ?? 0) + 1
        epochs[deviceID] = next
        return next
    }

    static func currentEpoch(_ deviceID: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return epochs[deviceID] ?? 0
    }

    static func hasSaved(_ deviceID: String) -> Bool { withSaved { !($0[deviceID]?.isEmpty ?? true) } }

    /// Sets A2M's mirroring value for each setting, saving the phone's own value first. With `ifEpoch`
    /// (from currentEpoch), it does nothing if another apply or restore has run since: e.g. a window closing
    /// beside another one, just before that one closes too and puts everything back.
    static func apply(_ settings: [DeviceSetting], serial: String, deviceID: String, ifEpoch: Int? = nil) async {
        if let sent = lock.withLock({ lastRestore[deviceID] }) {
            let wait = restoreSettleTime - Date().timeIntervalSince(sent)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        }
        // A restore still being checked now leaves the saved values alone.
        guard let myEpoch = bumpEpoch(deviceID, ifCurrent: ifEpoch) else { return }
        // Settings saved earlier but not wanted this time (e.g. Show taps was switched off in A2M's settings
        // while the phone still had it on): put those back now, rather than when mirroring ends.
        let unwanted = withSaved { saved in
            (saved[deviceID] ?? [:]).keys.compactMap { key in DeviceSetting.allCases.first { $0.key == key } }
        }.filter { !settings.contains($0) }
        if !unwanted.isEmpty, currentEpoch(deviceID) == myEpoch, let script = restoreScript(deviceID: deviceID, only: unwanted),
           (try? await ADB.run(["shell", script + "; true"], serial: serial, timeout: 8))?.ok == true {
            withSaved { saved in
                var mine = saved[deviceID] ?? [:]
                for setting in unwanted { mine[setting.key] = nil }
                saved[deviceID] = mine.isEmpty ? nil : mine
            }
        }
        guard !settings.isEmpty else { return }
        let read = settings.map { "echo \"\($0.key)=$(settings get \($0.namespace) \($0.key))\"" }.joined(separator: "; ")
        guard let r = try? await ADB.run(["shell", read], serial: serial, timeout: 8), r.ok else { return }
        var current: [String: String] = [:]
        for line in r.stdout.split(separator: "\n") {
            let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "=", maxSplits: 1)
            if parts.count == 2 { current[String(parts[0])] = String(parts[1]) }
        }
        var toSet: [DeviceSetting] = []
        let upToDate = withSaved { saved -> Bool in
            // A restore (the last window closed) or a newer apply ran while this one read the phone: it's
            // out of date, and what it read may be that restore's result. Leave it to the newer one.
            guard epochs[deviceID] == myEpoch else { return false }
            var mine = saved[deviceID] ?? [:]
            for setting in settings {
                guard let now = current[setting.key], setting.isValid(now) else { continue } // unreadable: leave it alone
                if now == setting.mirroringValue {
                    // Already A2M's value: either saved earlier (keep that original), or left over with no
                    // record — never save A2M's own value as the phone's.
                    continue
                }
                // Not A2M's value, so it's the phone's own (even if an older record says otherwise, e.g. it
                // was changed on the phone since): saved before changing anything.
                mine[setting.key] = now
                toSet.append(setting)
            }
            saved[deviceID] = mine.isEmpty ? nil : mine
            return true
        }
        guard upToDate, !toSet.isEmpty else { return }
        let put = toSet.map { "settings put \($0.namespace) \($0.key) \($0.mirroringValue)" }.joined(separator: "; ")
        _ = try? await ADB.run(["shell", put], serial: serial, timeout: 8)
        // A restore that went out while this was being set could land first: put these back after all.
        if lock.withLock({ (restoreEpochs[deviceID] ?? 0) > myEpoch }), let script = restoreScript(deviceID: deviceID, only: toSet) {
            _ = try? await ADB.run(["shell", script + "; true"], serial: serial, timeout: 8)
        }
    }

    /// The shell steps that put the phone's own values back (each only if A2M's value is still in place),
    /// or nil when there's nothing to put back. Also handed to the phone as a safety net.
    static func restoreScript(deviceID: String, only: [DeviceSetting] = DeviceSetting.allCases) -> String? {
        guard let mine = withSaved({ $0[deviceID] }), !mine.isEmpty else { return nil }
        let steps: [String] = only.compactMap { setting in
            guard let original = mine[setting.key], setting.isValid(original) else { return nil }
            let ns = setting.namespace
            let putBack = original == "null" ? "settings delete \(ns) \(setting.key)"
                                             : "settings put \(ns) \(setting.key) \(original)"
            return "[ \"$(settings get \(ns) \(setting.key))\" = \(setting.mirroringValue) ] && \(putBack)"
        }
        return steps.isEmpty ? nil : steps.joined(separator: "; ")
    }

    /// Puts the phone's own values back. Sent straight away (so it also works while quitting); the saved
    /// values are only cleared once the phone confirms, so if it's unreachable now they're restored the
    /// next time it connects.
    static func restore(serial: String, deviceID: String) {
        guard let mine = withSaved({ $0[deviceID] }), !mine.isEmpty else { return }
        guard let script = restoreScript(deviceID: deviceID) else {
            withSaved { $0[deviceID] = nil } // nothing valid to put back; don't keep it
            return
        }
        guard let epoch = bumpEpoch(deviceID) else { return }
        lock.withLock { lastRestore[deviceID] = Date(); restoreEpochs[deviceID] = epoch }
        ADB.detached(["shell", script + "; true"], serial: serial)
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let read = mine.keys.sorted().map { key in
                "settings get \(DeviceSetting.allCases.first { $0.key == key }?.namespace ?? "system") \(key)"
            }.joined(separator: "; ")
            guard let r = try? await ADB.run(["shell", read], serial: serial, timeout: 8), r.ok,
                  currentEpoch(deviceID) == epoch else { return } // unreachable, or a new session began
            // Done when none of the settings still has A2M's value (put back, or changed on the phone).
            let values = r.stdout.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let stillOurs = zip(mine.keys.sorted(), values).contains { key, value in
                DeviceSetting.allCases.first { $0.key == key }?.mirroringValue == value
            }
            if !stillOurs { withSaved { saved in if saved[deviceID] == mine { saved[deviceID] = nil } } }
        }
    }

    /// The device's identity became known after mirroring started: keep its saved values with it.
    static func moveSaved(from old: String, to new: String) {
        guard old != new else { return }
        withSaved { saved in
            guard let value = saved[old] else { return }
            saved[old] = nil
            if saved[new] == nil { saved[new] = value }
        }
    }
}
