import Foundation

/// Rotating the phone from the Mac. With auto-rotate on, a requested rotation is undone at once by the
/// phone's sensor, so A2M holds the new rotation instead. The phone's own auto-rotate and rotation are
/// saved first (persisted, so a crash can't lose them) and put back when mirroring ends.
enum RotationLock {
    private static let savedKey = "A2M.SavedRotation" // [deviceID: "<accelerometer_rotation>,<user_rotation>"]
    private static let lock = NSLock()

    private static func withSaved<T>(_ body: (inout [String: String]) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        var saved = UserDefaults.standard.dictionary(forKey: savedKey) as? [String: String] ?? [:]
        let before = saved
        let result = body(&saved)
        if saved != before { UserDefaults.standard.set(saved, forKey: savedKey) }
        return result
    }

    static func hasSaved(_ deviceID: String) -> Bool { withSaved { $0[deviceID] != nil } }

    /// Bumped by every rotate/restore, so a slow restore check can't undo a newer rotation's saved state.
    nonisolated(unsafe) private static var epochs: [String: Int] = [:]

    private static func bumpEpoch(_ deviceID: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let next = (epochs[deviceID] ?? 0) + 1
        epochs[deviceID] = next
        return next
    }

    private static func currentEpoch(_ deviceID: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return epochs[deviceID] ?? 0
    }

    /// "1,0" / "null,null": the only shapes ever saved or sent to a shell.
    private static func parse(_ value: String) -> (accel: String, user: String)? {
        let parts = value.split(separator: ",").map(String.init)
        guard parts.count == 2,
              ["0", "1", "null"].contains(parts[0]),
              ["0", "1", "2", "3", "null"].contains(parts[1]) else { return nil }
        return (parts[0], parts[1])
    }

    private static let readCommand =
        "echo \"$(settings get system accelerometer_rotation),$(settings get system user_rotation)\""

    /// Turns the screen a quarter turn (portrait ↔ landscape) and holds it there.
    /// Returns false if the phone didn't accept it.
    static func toggle(serial: String, deviceID: String) async -> Bool {
        _ = bumpEpoch(deviceID) // any restore still being checked now leaves the saved value alone
        if !hasSaved(deviceID) {
            guard let r = try? await ADB.run(["shell", readCommand], serial: serial, timeout: 5), r.ok else { return false }
            let current = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard parse(current) != nil else { return false }
            withSaved { saved in if saved[deviceID] == nil { saved[deviceID] = current } } // saved before changing anything
        }
        // Same rule as Android's own rotate: 0↔1, 2→1, 3→0 (portrait ↔ landscape for the current panel).
        // The current rotation comes from the input system's view of the main display (always up to date),
        // falling back to the window manager's.
        let script = "r=$(dumpsys input 2>/dev/null | grep -m1 'Viewport INTERNAL: displayId=0,' | grep -oE 'orientation=[0-3]' | cut -d= -f2); "
            + "[ -z \"$r\" ] && r=$(dumpsys window displays 2>/dev/null | grep -m1 -oE 'mDisplayRotation=ROTATION_[0-9]+' "
            + "| sed 's/.*_//; s/^90$/1/; s/^180$/2/; s/^270$/3/'); "
            + "n=$(( (${r:-0} & 1) ^ 1 )); "
            + "wm user-rotation lock $n >/dev/null 2>&1 "
            + "|| { settings put system accelerometer_rotation 0; settings put system user_rotation $n; }; "
            + "echo \"rotated=$n\""
        guard let r = try? await ADB.run(["shell", script], serial: serial, timeout: 8) else { return false }
        return r.stdout.contains("rotated=")
    }

    /// Puts the phone's own rotation settings back — unless auto-rotate was changed on the phone meanwhile,
    /// which is kept. Sent straight away (so it also works while quitting); the saved value is only
    /// cleared once the phone confirms, so if it's unreachable now it's restored the next time it connects.
    /// The shell step that puts the phone's own rotation settings back (unless auto-rotate was switched on
    /// again meanwhile), or nil when there's nothing to put back. Also handed to the phone as a safety net.
    static func cleanupScript(deviceID: String) -> String? {
        guard let original = withSaved({ $0[deviceID] }), let (accel, user) = parse(original) else { return nil }
        // Through the window manager (it keeps its own state in step); plain settings if that's missing.
        let rotation = user == "null" ? "0" : user
        var putBack: String
        if accel == "0" {
            putBack = "{ wm user-rotation lock \(rotation) >/dev/null 2>&1 || settings put system user_rotation \(rotation); }"
        } else {
            // Auto-rotate back on, then the remembered rotation (unused while auto-rotate is on). Locking and
            // freeing back to back can race inside Android, so the hold is released directly.
            putBack = "{ wm user-rotation free >/dev/null 2>&1 || settings put system accelerometer_rotation 1; }"
                + "; settings put system user_rotation \(rotation)"
        }
        if user == "null" { putBack += "; settings delete system user_rotation >/dev/null" }
        if accel == "null" { putBack += "; settings delete system accelerometer_rotation >/dev/null" }
        // A2M's hold is auto-rotate off; if it's on again, the user changed it — leave it.
        return "if [ \"$(settings get system accelerometer_rotation)\" = 0 ]; then \(putBack); fi"
    }

    static func restore(serial: String, deviceID: String) {
        guard let original = withSaved({ $0[deviceID] }) else { return }
        guard let script = cleanupScript(deviceID: deviceID) else {
            withSaved { $0[deviceID] = nil } // never expected; don't keep or send it
            return
        }
        let epoch = bumpEpoch(deviceID)
        ADB.detached(["shell", script], serial: serial) // straight away, so it also works while quitting
        // Confirm, and retry a couple of times if Android lagged behind. Each retry first checks nothing
        // newer happened (a rotate from a reopened window), so it can never undo that.
        Task {
            for attempt in 0..<3 {
                try? await Task.sleep(for: .seconds(1.2))
                guard currentEpoch(deviceID) == epoch,
                      let r = try? await ADB.run(["shell", readCommand], serial: serial, timeout: 8), r.ok,
                      currentEpoch(deviceID) == epoch else { return } // unreachable or rotated again: keep it saved
                let now = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if now == original || !now.hasPrefix("0,") { // restored, or the user changed it themselves
                    withSaved { saved in if saved[deviceID] == original { saved[deviceID] = nil } }
                    return
                }
                if attempt < 2 { _ = try? await ADB.run(["shell", script], serial: serial, timeout: 8) }
            }
        }
    }

    /// The device's identity became known after mirroring started: keep its saved settings with it.
    static func moveSaved(from old: String, to new: String) {
        guard old != new else { return }
        withSaved { saved in
            guard let value = saved[old] else { return }
            saved[old] = nil
            if saved[new] == nil { saved[new] = value }
        }
    }
}
