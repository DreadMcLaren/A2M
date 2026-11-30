import AppKit

/// The desktop A2M can open on a phone, in a window of its own beside the phone's own mirror.
///
/// A2M asks the mirroring server to create a virtual screen on the phone and mirrors that. Samsung
/// phones with One UI 8 or later open the full DeX desktop on any new screen. Other phones (Android 10+)
/// get a second screen; with Android's developer setting for desktop mode on external screens (which A2M
/// switches on only with the user's OK, and puts back afterwards) recent versions show a desktop there too.
enum DesktopKind: Equatable {
    case dex
    case experimental

    var title: String { self == .dex ? "Samsung DeX" : "Desktop Mode" }
    /// Menu item for opening it.
    var openTitle: String { self == .dex ? "Open Samsung DeX" : "Open Desktop Mode (Experimental)" }
    var symbol: String { self == .dex ? "desktopcomputer" : "macwindow.on.rectangle" }
}

enum DesktopMode {
    /// The virtual screen's size and density, from the Mac screen the window will open on: about 85% of
    /// it at the screen's own sharpness (1 Android dp = 1 Mac point), so the desktop looks like a Mac app
    /// at 1:1. Capped at 2560 pixels wide, which phone video encoders handle; sizes are multiples of 16.
    struct Geometry: Equatable {
        let width: Int
        let height: Int
        let dpi: Int
        /// The window's video area at 1:1, in points.
        let points: CGSize
    }

    static func geometry(for screen: NSScreen?) -> Geometry {
        let visible = screen?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let backing = max(1, screen?.backingScaleFactor ?? 2)
        // Points the desktop gets: most of the screen, leaving room for the window's title strip.
        var dp = CGSize(width: (visible.width * 0.85).rounded(), height: (visible.height * 0.85 - 34).rounded())
        // The screen's own scale keeps it pixel-sharp; the size gives way to the encoder's limit instead.
        let scale = backing
        dp.width = min(max(dp.width, 1024), 2560 / scale)
        dp.height = min(max(dp.height, 640), 1600 / scale)
        func multipleOf16(_ v: CGFloat) -> Int { max(16, Int((v / 16).rounded()) * 16) }
        let width = multipleOf16(dp.width * scale)
        let height = multipleOf16(dp.height * scale)
        let dpi = Int((160 * scale).rounded())
        return Geometry(width: width, height: height, dpi: dpi,
                        points: CGSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale))
    }

    // MARK: - The experimental developer setting

    private static func consentKey(_ deviceID: String) -> String { "DesktopModeConsent." + deviceID }

    static func hasConsent(_ deviceID: String) -> Bool { UserDefaults.standard.bool(forKey: consentKey(deviceID)) }

    /// Asks once per phone before A2M switches on the developer setting the experimental desktop needs.
    @MainActor
    static func askConsent(deviceID: String, deviceName: String) -> Bool {
        if hasConsent(deviceID) { return true }
        let alert = NSAlert()
        alert.messageText = "Open Desktop Mode on \(deviceName)?"
        alert.informativeText = """
            Desktop Mode opens a second screen of \(deviceName) in its own window, so you can run apps side by side.

            To show Android's desktop there, A2M turns on the phone's developer setting "desktop mode on external \
            displays" while the window is open, and puts it back when you close it. Whether a full desktop appears \
            depends on the phone and its Android version — this is experimental. On phones without it you get a \
            plain second screen.
            """
        alert.addButton(withTitle: "Open Desktop Mode")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        UserDefaults.standard.set(true, forKey: consentKey(deviceID))
        return true
    }
}
