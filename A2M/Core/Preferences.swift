import Foundation

enum Pref {
    static let maxSize = "maxSize"
    static let bitRate = "bitRateMbps"
    static let maxFps = "maxFps"
    static let codec = "videoCodec"
    static let audio = "audioEnabled"
    static let stayAwake = "stayAwake"
    static let screenOff = "screenOffWhileMirroring"
    static let powerOffOnClose = "powerOffOnClose"
    static let showTouches = "showTouches"
    static let alwaysOnTop = "alwaysOnTop"
    static let onboardingComplete = "onboardingComplete"
    static let connection = "preferredConnection"
    static let wirelessBitRate = "wirelessBitRateMbps"
    static let smoothPlayback = "smoothPlayback"
    /// Keep the phone/tablet window open beside its Samsung DeX / Desktop Mode window. Off: the desktop
    /// takes its place, and the phone window comes back when the desktop closes.
    static let keepPhoneWithDesktop = "keepPhoneWindowWithDesktop"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            maxSize: 1920,
            bitRate: 12,
            maxFps: 0, // match the device: no frame dropping on 90/120 Hz screens
            codec: "h264",
            audio: true,
            stayAwake: true,
            screenOff: true,
            powerOffOnClose: false,
            showTouches: false,
            alwaysOnTop: false,
            connection: "wireless",
            wirelessBitRate: 8,
            smoothPlayback: true,
            keepPhoneWithDesktop: false,
        ])
    }
}

struct MirrorOptions {
    var maxSize: Int
    var bitRateMbps: Int
    /// 0 = the device's own rate (smoothest: a 120 Hz phone capped at 60 drops frames unevenly).
    var maxFps: Int
    var codec: String
    var audio: Bool
    var stayAwake: Bool
    var screenOff: Bool
    var powerOffOnClose: Bool
    var showTouches: Bool
    var wirelessBitRateMbps: Int
    /// Even out network jitter with a small adaptive delay (see FramePacer).
    var smoothPlayback: Bool

    static var current: MirrorOptions {
        let d = UserDefaults.standard
        return MirrorOptions(
            maxSize: d.integer(forKey: Pref.maxSize),
            bitRateMbps: max(1, d.integer(forKey: Pref.bitRate)),
            maxFps: d.integer(forKey: Pref.maxFps) <= 0 ? 0 : max(15, d.integer(forKey: Pref.maxFps)),
            // Goes into the command that starts the mirroring server on the phone: only known values.
            codec: ["h264", "h265", "av1"].contains(d.string(forKey: Pref.codec) ?? "") ? d.string(forKey: Pref.codec)! : "h264",
            audio: d.bool(forKey: Pref.audio),
            stayAwake: d.bool(forKey: Pref.stayAwake),
            screenOff: d.bool(forKey: Pref.screenOff),
            powerOffOnClose: d.bool(forKey: Pref.powerOffOnClose),
            showTouches: d.bool(forKey: Pref.showTouches),
            wirelessBitRateMbps: max(1, d.integer(forKey: Pref.wirelessBitRate)),
            smoothPlayback: d.bool(forKey: Pref.smoothPlayback))
    }
}
