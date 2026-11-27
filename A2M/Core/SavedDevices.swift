import Foundation
import Observation

/// Phones and tablets A2M has connected to before, remembered so they can be shown by their proper
/// name while offline, reconnected, or removed. Keyed by the device's hardware serial, so one entry
/// covers both its Wi‑Fi and USB connections.
@MainActor
@Observable
final class SavedDevices {
    static let shared = SavedDevices()

    struct Entry: Codable, Identifiable, Equatable {
        let id: String
        var name: String
        var isTablet: Bool
        var isFoldable: Bool
        var isEmulator: Bool
        var lastSeen: Date
        var lastConnection: String // "wifi" or "usb"
        /// adb serials this device has used, so an offline link can be matched to it after a relaunch.
        var serials: [String]? = nil

        var symbol: String { isFoldable ? "rectangle.portrait.split.2x1" : isTablet ? "ipad.landscape" : "smartphone" }
    }

    private(set) var entries: [String: Entry] = [:]
    /// Devices the user removed. Not saved or auto-reconnected again until they mirror or re-add them.
    private(set) var forgotten: Set<String> = []
    private let key = "A2M.SavedDevices"
    private let forgottenKey = "A2M.ForgottenDevices"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = decoded
        }
        forgotten = Set(UserDefaults.standard.stringArray(forKey: forgottenKey) ?? [])
    }

    func isForgotten(_ id: String) -> Bool { forgotten.contains(id) }

    /// The user is using the device again (mirroring it, or adding it): remember it normally.
    func unforget(_ id: String) {
        guard forgotten.remove(id) != nil else { return }
        UserDefaults.standard.set(Array(forgotten).sorted(), forKey: forgottenKey)
    }

    /// The saved device an adb serial belongs to, if any (used while a link is offline).
    func id(forSerial serial: String) -> String? {
        entries.values.first { $0.serials?.contains(serial) == true }?.id
    }

    /// Records a connected device (called as devices come and go). Only identified devices are kept,
    /// so entries never duplicate.
    func record(_ device: AndroidDevice) {
        guard device.state == .device, device.hardwareSerial != nil, device.manufacturer != nil,
              !forgotten.contains(device.id) else { return }
        let serials = Array(Set((entries[device.id]?.serials ?? []) + device.links.map(\.serial))).sorted()
        let entry = Entry(id: device.id, name: device.displayName, isTablet: device.isTablet,
                          isFoldable: device.isFoldable, isEmulator: device.isEmulator,
                          lastSeen: Date(), lastConnection: device.isWireless ? "wifi" : "usb", serials: serials)
        if let old = entries[device.id], old.name == entry.name, old.isFoldable == entry.isFoldable,
           old.lastConnection == entry.lastConnection, old.serials == entry.serials,
           Date().timeIntervalSince(old.lastSeen) < 60 {
            return // nothing worth saving yet
        }
        entries[device.id] = entry
        save()
    }

    func entry(for id: String) -> Entry? { entries[id] }

    /// Forgets a device completely: its record, Wi‑Fi details, window position and per-device settings.
    func remove(_ id: String) async {
        let serials = entries[id]?.serials ?? []
        entries[id] = nil
        forgotten.insert(id)
        UserDefaults.standard.set(Array(forgotten).sorted(), forKey: forgottenKey)
        save()
        for prefix in ["MirrorFrame.", "ScreenChoice.", "FoldHintShown."] {
            UserDefaults.standard.removeObject(forKey: prefix + id)
        }
        Foldable.markForced(id, false)
        DevicePictures.shared.removePicture(id)
        await WirelessManager.shared.removeDevice(id, extraSerials: serials)
        DeviceStore.shared.hideOfflineLinks(of: id, extraSerials: serials)
        await DeviceStore.shared.refresh()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: key) }
    }
}
