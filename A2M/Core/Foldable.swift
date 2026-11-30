import Foundation

/// Which physical screen of a foldable to mirror.
enum ScreenChoice: String, CaseIterable, Identifiable {
    case automatic, outer, inner

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Follow Device"
        case .outer: return "Outer Screen"
        case .inner: return "Inner Screen"
        }
    }

    /// Compact label for the title bar.
    var shortTitle: String {
        switch self {
        case .automatic: return "Auto"
        case .outer: return "Outer"
        case .inner: return "Inner"
        }
    }

    var symbol: String {
        switch self {
        case .automatic: return "square.split.2x1"
        case .outer: return "rectangle.portrait"
        case .inner: return "rectangle.split.2x1"
        }
    }
}

/// Fold postures a device supports, as reported by Android's device-state service (Android 12L+).
struct FoldInfo: Equatable {
    struct State: Equatable {
        let id: Int
        let name: String
    }

    let states: [State]
    let outer: State
    let inner: State

    /// Which physical screen a device state shows on (nil if unknown).
    func panel(for id: Int) -> ScreenChoice? {
        if id == outer.id { return .outer }
        if id == inner.id { return .inner }
        guard let name = states.first(where: { $0.id == id })?.name else { return nil }
        if name.contains("OUTER") || name.contains("CLOSE") || name.contains("TENT") || name.contains("REAR")
            || (name.contains("FOLD") && !name.contains("UNFOLD") && !name.contains("HALF")) { return .outer }
        if name.contains("INNER") || name.contains("OPEN") || name.contains("UNFOLD") || name.contains("FLAT")
            || name.contains("EXPAND") || name.contains("HALF") { return .inner }
        return nil
    }
}

/// Foldables (Galaxy Z Fold/Flip, Pixel Fold, Oppo Find N, Honor Magic V, …) expose one logical display
/// that Android maps to whichever panel is active. Folding swaps panels and the mirror stream follows
/// on its own. To pick a panel regardless of how the device is physically held, A2M asks the
/// device-state service for the "closed" (outer screen) or "opened" (inner screen) posture.
enum Foldable {
    static func detect(serial: String) async -> FoldInfo? {
        guard let r = try? await ADB.run(["shell", "cmd device_state print-states 2>/dev/null"], serial: serial, timeout: 10),
              r.ok else { return nil }
        return parse(r.stdout)
    }

    static func parse(_ output: String) -> FoldInfo? {
        let pattern = #"identifier=(\d+),\s*name='([^']*)'"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = output as NSString
        let states: [FoldInfo.State] = regex.matches(in: output, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let id = Int(ns.substring(with: m.range(at: 1))) else { return nil }
            return FoldInfo.State(id: id, name: ns.substring(with: m.range(at: 2)).uppercased())
        }
        // Names vary by maker: CLOSED/FOLDED for the outer screen, OPENED/UNFOLDED/FLAT for the inner one.
        let special = ["HALF", "REAR", "CONCURRENT", "TENT", "DUAL"]
        func isSpecial(_ s: FoldInfo.State) -> Bool { special.contains { s.name.contains($0) } }
        let outer = states.first { s in
            !isSpecial(s) && (s.name.contains("CLOSE") || (s.name.contains("FOLD") && !s.name.contains("UNFOLD")))
        }
        let inner = states.first { s in
            !isSpecial(s) && (s.name.contains("OPEN") || s.name.contains("UNFOLD") || s.name.contains("FLAT")
                              || s.name.contains("EXPAND"))
        }
        guard let outer, let inner, outer != inner else { return nil }
        return FoldInfo(states: states, outer: outer, inner: inner)
    }

    /// Live posture: what the hinge physically reports (`base`), what's shown (`committed`),
    /// and whether a forced screen is in effect.
    struct Status: Equatable {
        let committed: Int?
        let base: Int?
        let overrideActive: Bool
    }

    static func status(serial: String) async -> Status? {
        guard let r = try? await ADB.run(["shell", "dumpsys device_state"], serial: serial, timeout: 10), r.ok else {
            return nil
        }
        return parseStatus(r.stdout)
    }

    static func parseStatus(_ text: String) -> Status? {
        func id(after key: String) -> Int? {
            guard let range = text.range(of: key + #"[^\n]*?identifier=(\d+)"#, options: .regularExpression) else { return nil }
            let digits = text[range].reversed().prefix { $0.isNumber }.reversed()
            return Int(String(digits))
        }
        let base = id(after: "mBaseState=")
        let committed = id(after: "mCommittedState=")
        guard base != nil || committed != nil else { return nil }
        let overrideActive = text.range(of: "Override Request active: true") != nil
            || text.range(of: #"mOverrideState=Optional\[DeviceState"#, options: .regularExpression) != nil
        return Status(committed: committed, base: base, overrideActive: overrideActive)
    }

    // Serials we've put on a forced screen, persisted so a crash can't leave a phone stuck that way.
    private static let forcedKey = "A2M.ForcedFoldSerials"

    static func isMarkedForced(_ deviceID: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: forcedKey) ?? []).contains(deviceID)
    }

    static func markForced(_ deviceID: String, _ forced: Bool) {
        var set = Set(UserDefaults.standard.stringArray(forKey: forcedKey) ?? [])
        if forced { set.insert(deviceID) } else { set.remove(deviceID) }
        UserDefaults.standard.set(Array(set).sorted(), forKey: forcedKey)
    }

    /// Applies a screen choice. Returns an error message on failure.
    static func apply(_ choice: ScreenChoice, info: FoldInfo, serial: String, deviceID: String) async -> String? {
        let arg: String
        switch choice {
        case .automatic: arg = "reset"
        case .outer: arg = String(info.outer.id)
        case .inner: arg = String(info.inner.id)
        }
        guard let r = try? await ADB.run(["shell", "cmd device_state state \(arg)"], serial: serial, timeout: 10) else {
            return "The device didn't respond."
        }
        let out = r.combined.lowercased()
        if !r.ok || out.contains("error") || out.contains("exception") || out.contains("denial") {
            return "This device doesn't allow switching screens from a computer."
        }
        markForced(deviceID, choice != .automatic)
        return nil
    }

    /// Hands posture control back to the hinge. Fire-and-forget so it also works while quitting.
    static func release(serial: String, deviceID: String) {
        markForced(deviceID, false)
        ADB.detached(["shell", "cmd device_state state reset"], serial: serial)
    }

    // MARK: - Staying unlocked across screen switches

    // Android's "Continue using apps on fold" setting. Switching to the outer screen looks like a fold
    // to the phone, so with "sleep on fold" it would lock every time. While mirroring, A2M sets it to
    // stay awake; the phone's own value is saved first (persisted, so a crash can't lose it) and put back
    // when mirroring ends.
    private static let foldLockSetting = "fold_lock_behavior_setting"
    private static let stayAwakeOnFold = "stay_awake_on_fold_key"
    private static let savedFoldLockKey = "A2M.SavedFoldLockBehavior" // [deviceID: original value or "null"]

    // Read-modify-write of the saved values happens from several threads; this keeps it atomic.
    private static let foldLockLock = NSLock()
    /// Bumped by every keep-awake/restore, so a slow restore check can't undo a newer session's work.
    nonisolated(unsafe) private static var foldLockEpoch: [String: Int] = [:]
    /// When a fold-lock restore was last sent (see DeviceSettings.lastRestore).
    nonisolated(unsafe) private static var lastFoldLockRestore: [String: Date] = [:]

    private static func withSavedFoldLock<T>(_ body: (inout [String: String]) -> T) -> T {
        foldLockLock.lock(); defer { foldLockLock.unlock() }
        var saved = UserDefaults.standard.dictionary(forKey: savedFoldLockKey) as? [String: String] ?? [:]
        let before = saved
        let result = body(&saved)
        if saved != before { UserDefaults.standard.set(saved, forKey: savedFoldLockKey) }
        return result
    }

    private static func bumpFoldLockEpoch(_ deviceID: String) -> Int {
        foldLockLock.lock(); defer { foldLockLock.unlock() }
        let next = (foldLockEpoch[deviceID] ?? 0) + 1
        foldLockEpoch[deviceID] = next
        return next
    }

    private static func currentFoldLockEpoch(_ deviceID: String) -> Int {
        foldLockLock.lock(); defer { foldLockLock.unlock() }
        return foldLockEpoch[deviceID] ?? 0
    }

    /// Setting values are plain identifiers ("sleep_on_fold_key"); anything else is never sent to a shell.
    private static func isPlainValue(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9_.-]{1,64}$"#, options: .regularExpression) != nil
    }

    static func hasSavedFoldLock(_ deviceID: String) -> Bool { withSavedFoldLock { $0[deviceID] != nil } }

    /// Keeps the phone awake and unlocked when the outer screen is chosen while mirroring.
    static func keepAwakeOnFold(serial: String, deviceID: String) async {
        // Let a restore sent moments ago (window closed and reopened quickly) land first, so it can't
        // undo this session's setting afterwards.
        if let sent = foldLockLock.withLock({ lastFoldLockRestore[deviceID] }) {
            let wait = DeviceSettings.restoreSettleTime - Date().timeIntervalSince(sent)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        }
        _ = bumpFoldLockEpoch(deviceID) // any restore still being checked now leaves the saved value alone
        let get = "settings get system \(foldLockSetting)"
        var savedNow = false
        if !hasSavedFoldLock(deviceID) { // otherwise a value saved earlier (e.g. before a crash) is still the phone's own
            guard let r = try? await ADB.run(["shell", get], serial: serial, timeout: 5), r.ok else { return }
            let current = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isPlainValue(current), current != stayAwakeOnFold else { return } // already stays awake
            // Saved before changing anything.
            savedNow = withSavedFoldLock { saved in
                guard saved[deviceID] == nil else { return false }
                saved[deviceID] = current
                return true
            }
        }
        let put = try? await ADB.run(["shell", "settings put system \(foldLockSetting) \(stayAwakeOnFold); \(get)"],
                                     serial: serial, timeout: 5)
        if savedNow, put?.stdout.contains(stayAwakeOnFold) != true {
            withSavedFoldLock { $0[deviceID] = nil } // this phone didn't take the change: nothing to put back
        }
    }

    /// Puts the phone's own fold-lock setting back — unless it was changed on the phone meanwhile, which
    /// is kept. Sent straight away (so it also works while quitting); the saved value is only cleared once
    /// the phone confirms, so if it's unreachable now it's restored the next time it connects.
    static func restoreFoldLock(serial: String, deviceID: String) {
        guard let original = withSavedFoldLock({ $0[deviceID] }) else { return }
        guard let script = foldLockCleanupScript(deviceID: deviceID) else {
            withSavedFoldLock { $0[deviceID] = nil } // never expected; don't keep or send it
            return
        }
        let epoch = bumpFoldLockEpoch(deviceID)
        let key = foldLockSetting
        foldLockLock.withLock { lastFoldLockRestore[deviceID] = Date() }
        ADB.detached(["shell", script], serial: serial)
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard let r = try? await ADB.run(["shell", "settings get system \(key)"], serial: serial, timeout: 8), r.ok,
                  r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) != stayAwakeOnFold,
                  currentFoldLockEpoch(deviceID) == epoch else { return }
            withSavedFoldLock { saved in
                if saved[deviceID] == original { saved[deviceID] = nil }
            }
        }
    }

    /// The shell step that puts the phone's own fold-lock setting back (only if A2M's value is still in
    /// place), or nil when there's nothing to put back. Also handed to the phone as a safety net.
    static func foldLockCleanupScript(deviceID: String) -> String? {
        guard let original = withSavedFoldLock({ $0[deviceID] }), isPlainValue(original) else { return nil }
        let key = foldLockSetting
        let putBack = original == "null" ? "settings delete system \(key)" : "settings put system \(key) \(original)"
        return "[ \"$(settings get system \(key))\" = \(stayAwakeOnFold) ] && \(putBack)"
    }

    /// Gives posture control back to the hinge, if A2M forced a screen.
    static func forcedScreenCleanupScript(deviceID: String) -> String? {
        isMarkedForced(deviceID) ? "cmd device_state state reset" : nil
    }

    /// The device's identity became known after mirroring started: keep its saved setting with it.
    static func moveSavedFoldLock(from old: String, to new: String) {
        guard old != new else { return }
        withSavedFoldLock { saved in
            guard let value = saved[old] else { return }
            saved[old] = nil
            if saved[new] == nil { saved[new] = value } // an older saved value is the phone's real one
        }
    }
}

/// A capturable logical display (main screen, an external monitor, DeX, a rear/cover display mode…).
struct DisplayInfo: Equatable, Identifiable {
    let id: Int
    let width: Int
    let height: Int

    var label: String {
        id == 0 ? "Main Display (\(width)×\(height))" : "Display \(id) (\(width)×\(height))"
    }

    /// Asks scrcpy-server to list the displays it can capture (from a copy of its own, see pushServer).
    static func list(serial: String) async -> [DisplayInfo] {
        let runID = UInt32.random(in: 1..<0x7FFF_FFFF)
        guard let (path, push) = try? await Scrcpy.pushServer(serial: serial, runID: runID), push.ok else { return [] }
        let cmd = "CLASSPATH=\(path) app_process / com.genymobile.scrcpy.Server \(Scrcpy.serverVersion) "
            + String(format: "scid=%08x", runID) + " log_level=info list_displays=true; rm -f \(path)"
        guard let r = try? await ADB.run(["shell", cmd], serial: serial, timeout: 15) else { return [] }
        let text = r.stdout + "\n" + r.stderr
        guard let regex = try? NSRegularExpression(pattern: #"--display-id=(\d+)\s+\((\d+)x(\d+)\)"#) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let id = Int(ns.substring(with: m.range(at: 1))),
                  let w = Int(ns.substring(with: m.range(at: 2))),
                  let h = Int(ns.substring(with: m.range(at: 3))) else { return nil }
            return DisplayInfo(id: id, width: w, height: h)
        }
    }
}
