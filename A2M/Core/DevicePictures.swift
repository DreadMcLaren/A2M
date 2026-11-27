import AppKit
import CryptoKit
import Observation
import UniformTypeIdentifiers

/// Pictures the user chose for their devices, shown in place of the generic icon in the device list.
/// Stored locally (resized PNGs in Application Support); nothing is downloaded.
@MainActor
@Observable
final class DevicePictures {
    static let shared = DevicePictures()

    struct Picture {
        let image: NSImage
        /// Has a transparent background (a product render or cut-out): shown whole. Photos fill the tile.
        let isCutout: Bool
    }

    /// Bumped on every change so views showing pictures refresh.
    private(set) var revision = 0
    @ObservationIgnored private var cache: [String: Picture?] = [:]

    private static let maxPixels: CGFloat = 512 // plenty for a 50‑pt tile at 2×, and for future larger use

    private init() {}

    private var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("A2M/DevicePictures", isDirectory: true)
    }

    /// Device IDs can contain any characters, so files are named by a hash of the ID.
    private func fileURL(for deviceID: String) -> URL {
        let hash = SHA256.hash(data: Data(deviceID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(String(hash.prefix(32)) + ".png")
    }

    func picture(for deviceID: String) -> Picture? {
        _ = revision // observe changes
        if let cached = cache[deviceID] { return cached }
        let url = fileURL(for: deviceID)
        var loaded: Picture?
        if let image = NSImage(contentsOf: url), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            loaded = Picture(image: image, isCutout: Self.hasTransparentEdges(cg))
        }
        cache[deviceID] = loaded
        return loaded
    }

    func hasPicture(_ deviceID: String) -> Bool { picture(for: deviceID) != nil }

    /// Uses an image file the user picked or dropped. Returns false if it isn't a readable image.
    @discardableResult
    func setPicture(_ deviceID: String, from url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url) else { return false }
        return setPicture(deviceID, image: image)
    }

    @discardableResult
    func setPicture(_ deviceID: String, image: NSImage) -> Bool {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0,
              let resized = Self.resized(cg, maxPixels: Self.maxPixels),
              let png = NSBitmapImageRep(cgImage: resized).representation(using: .png, properties: [:]) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: fileURL(for: deviceID), options: .atomic)
        } catch {
            return false
        }
        cache[deviceID] = Picture(image: NSImage(cgImage: resized, size: .zero), isCutout: Self.hasTransparentEdges(resized))
        revision += 1
        return true
    }

    func removePicture(_ deviceID: String) {
        try? FileManager.default.removeItem(at: fileURL(for: deviceID))
        cache[deviceID] = .some(nil)
        revision += 1
    }

    /// Asks for an image file and uses it for the device.
    func choosePicture(for deviceID: String, deviceName: String) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Use Picture"
        panel.message = "Choose a picture for \(deviceName)."
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                if self?.setPicture(deviceID, from: url) != true { NSSound.beep() }
            }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: handler) } else { panel.begin(completionHandler: handler) }
    }

    // MARK: - Image helpers

    private static func resized(_ image: CGImage, maxPixels: CGFloat) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let scale = min(1, maxPixels / max(w, h))
        let size = CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(origin: .zero, size: size))
        return ctx.makeImage()
    }

    /// True when the picture's corners are see-through (a cut-out device rather than a photo).
    private static func hasTransparentEdges(_ image: CGImage) -> Bool {
        guard image.alphaInfo != .none, image.alphaInfo != .noneSkipLast, image.alphaInfo != .noneSkipFirst else { return false }
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.assumingMemoryBound(to: UInt8.self)
        let corners = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)]
        let clear = corners.filter { px[($0.1 * w + $0.0) * 4 + 3] < 128 }.count
        return clear >= 3
    }
}
