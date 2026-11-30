import Foundation

/// Wire-protocol constants for scrcpy-server (matching the bundled server version).
enum Scrcpy {
    static let serverVersion = "5.0.1"
    /// Copies the server to the phone under a name of its own for one run. The server deletes its own file
    /// as it starts, so with one shared name a quick restart could have the old run delete the copy the new
    /// run had just made, before the new server loaded it (it then aborts). Copies left by runs that never
    /// started are swept up first — judged by when they arrived on the phone (change time): adb keeps the
    /// Mac file's own modification time, so a copy pushed a moment ago can look days old by that.
    static func pushServer(serial: String, runID: UInt32) async throws -> (path: String, result: ADB.Result) {
        guard let url = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil) else {
            throw ADBError.failed("The mirroring server is missing from the app bundle.")
        }
        let path = String(format: "/data/local/tmp/a2m-scrcpy-%08x.jar", runID)
        _ = try? await ADB.run(["shell", "find /data/local/tmp -maxdepth 1 -name 'a2m-scrcpy-*.jar' -cmin +2 -delete 2>/dev/null; true"],
                               serial: serial, timeout: 8)
        let result = try await ADB.run(["push", url.path, path], serial: serial, timeout: 60)
        if result.ok { _ = try? await ADB.run(["shell", "chmod 600 \(path)"], serial: serial, timeout: 8) } // for the shell user only
        return (path, result)
    }

    enum CodecID: UInt32 {
        case h264 = 0x6832_3634
        case h265 = 0x6832_3635
        case av1 = 0x0061_7631
        case opus = 0x6F70_7573
        case aac = 0x0061_6163
        case flac = 0x666C_6163
        case raw = 0x0072_6177
    }

    static let streamDisabled: UInt32 = 0
    static let streamError: UInt32 = 1

    static let flagSession: UInt64 = 1 << 63
    static let flagConfig: UInt64 = 1 << 62
    static let flagKeyFrame: UInt64 = 1 << 61
    static let ptsMask: UInt64 = (1 << 61) - 1

    static let pointerMouse = UInt64.max
    static let pointerFinger = UInt64(bitPattern: -2)
    /// Second finger used to emulate pinch gestures.
    static let pointerVirtualFinger = UInt64(bitPattern: -3)
}

enum AndroidKeyAction: UInt8 { case down = 0, up = 1 }
enum AndroidMotionAction: UInt8 { case down = 0, up = 1, move = 2, cancel = 3, hoverMove = 7 }

/// Android mouse buttons (MotionEvent.BUTTON_*), for the desktop window's real mouse pointer.
enum AndroidButton {
    static let primary: UInt32 = 1 << 0
    static let secondary: UInt32 = 1 << 1
    static let tertiary: UInt32 = 1 << 2
    static let back: UInt32 = 1 << 3
    static let forward: UInt32 = 1 << 4
}

enum AndroidKey {
    static let home: UInt32 = 3
    static let back: UInt32 = 4
    static let dpadUp: UInt32 = 19
    static let dpadDown: UInt32 = 20
    static let dpadLeft: UInt32 = 21
    static let dpadRight: UInt32 = 22
    static let volumeUp: UInt32 = 24
    static let volumeDown: UInt32 = 25
    static let power: UInt32 = 26
    /// Wakes the device if asleep; does nothing if it's already awake (unlike POWER, which toggles).
    static let wakeup: UInt32 = 224
    static let a: UInt32 = 29
    static let tab: UInt32 = 61
    static let space: UInt32 = 62
    static let enter: UInt32 = 66
    static let del: UInt32 = 67
    static let menu: UInt32 = 82
    static let pageUp: UInt32 = 92
    static let pageDown: UInt32 = 93
    static let escape: UInt32 = 111
    static let forwardDel: UInt32 = 112
    static let moveHome: UInt32 = 122
    static let moveEnd: UInt32 = 123
    static let volumeMute: UInt32 = 164
    static let appSwitch: UInt32 = 187
    static let digit0: UInt32 = 7

    /// Keycode for a lowercase ASCII letter or digit, if any.
    static func forCharacter(_ c: Character) -> UInt32? {
        guard let ascii = c.lowercased().unicodeScalars.first?.value else { return nil }
        if (97...122).contains(ascii) { return a + (ascii - 97) }
        if (48...57).contains(ascii) { return digit0 + (ascii - 48) }
        return nil
    }
}

enum AndroidMeta {
    static let shift: UInt32 = 0x01 | 0x40
    static let alt: UInt32 = 0x02 | 0x10
    static let ctrl: UInt32 = 0x1000 | 0x2000
    static let meta: UInt32 = 0x10000 | 0x20000
}

enum ControlMessage {
    case keycode(action: AndroidKeyAction, keycode: UInt32, repeatCount: UInt32, meta: UInt32)
    case text(String)
    case touch(action: AndroidMotionAction, pointer: UInt64, x: Int32, y: Int32, width: UInt16, height: UInt16, pressure: Float, actionButton: UInt32, buttons: UInt32)
    case scroll(x: Int32, y: Int32, width: UInt16, height: UInt16, h: Float, v: Float, buttons: UInt32)
    case backOrScreenOn(AndroidKeyAction)
    case expandNotifications
    case expandSettings
    case collapsePanels
    case getClipboard(copyKey: UInt8) // 0 none, 1 copy, 2 cut
    case setClipboard(sequence: UInt64, paste: Bool, text: String)
    case setDisplayPower(Bool)
    case rotateDevice
    case resetVideo
    case scanFile(String)

    func serialize() -> Data {
        var d = Data()
        switch self {
        case let .keycode(action, keycode, repeatCount, meta):
            d.append(0)
            d.append(action.rawValue)
            d.appendBE(keycode)
            d.appendBE(repeatCount)
            d.appendBE(meta)
        case let .text(text):
            let bytes = Self.utf8(text, max: 300)
            d.append(1)
            d.appendBE(UInt32(bytes.count))
            d.append(bytes)
        case let .touch(action, pointer, x, y, w, h, pressure, actionButton, buttons):
            d.append(2)
            d.append(action.rawValue)
            d.appendBE(pointer)
            d.appendBE(UInt32(bitPattern: x))
            d.appendBE(UInt32(bitPattern: y))
            d.appendBE(w)
            d.appendBE(h)
            d.appendBE(Self.u16fp(pressure))
            d.appendBE(actionButton)
            d.appendBE(buttons)
        case let .scroll(x, y, w, h, hs, vs, buttons):
            d.append(3)
            d.appendBE(UInt32(bitPattern: x))
            d.appendBE(UInt32(bitPattern: y))
            d.appendBE(w)
            d.appendBE(h)
            d.appendBE(Self.i16fp(hs / 16))
            d.appendBE(Self.i16fp(vs / 16))
            d.appendBE(buttons)
        case let .backOrScreenOn(action):
            d.append(4)
            d.append(action.rawValue)
        case .expandNotifications:
            d.append(5)
        case .expandSettings:
            d.append(6)
        case .collapsePanels:
            d.append(7)
        case let .getClipboard(copyKey):
            d.append(8)
            d.append(copyKey)
        case let .setClipboard(sequence, paste, text):
            let bytes = Self.utf8(text, max: 262_144 - 14)
            d.append(9)
            d.appendBE(sequence)
            d.append(paste ? 1 : 0)
            d.appendBE(UInt32(bytes.count))
            d.append(bytes)
        case let .setDisplayPower(on):
            d.append(10)
            d.append(on ? 1 : 0)
        case .rotateDevice:
            d.append(11)
        case .resetVideo:
            d.append(17)
        case let .scanFile(path):
            let bytes = Self.utf8(path, max: 256)
            d.append(22)
            d.appendBE(UInt32(bytes.count))
            d.append(bytes)
        }
        return d
    }

    private static func u16fp(_ f: Float) -> UInt16 {
        let clamped = max(0, min(1, f))
        let u = UInt32(clamped * 65536)
        return UInt16(min(u, 0xFFFF))
    }

    private static func i16fp(_ f: Float) -> Int16 {
        let clamped = max(-1, min(1, f))
        let i = Int32(clamped * 32768)
        return Int16(max(-0x8000, min(i, 0x7FFF)))
    }

    /// UTF-8 encode, truncated on a character boundary.
    private static func utf8(_ s: String, max: Int) -> Data {
        var out = Data()
        for ch in s {
            let bytes = Data(String(ch).utf8)
            if out.count + bytes.count > max { break }
            out.append(bytes)
        }
        return out
    }
}
