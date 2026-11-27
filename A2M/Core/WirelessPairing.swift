import AppKit
import CoreImage.CIFilterBuiltins
import Foundation
import Observation

/// QR-code and code-based Wireless debugging pairing (Android 11+), plus direct connect.
@Observable
final class WirelessPairing {
    enum Status: Equatable {
        case idle
        case waiting
        case working(String)
        case success(String)
        case failure(String)
    }

    private(set) var status: Status = .idle
    let qrImage: NSImage

    @ObservationIgnored private let serviceName: String
    @ObservationIgnored private let password: String
    @ObservationIgnored private var task: Task<Void, Never>?

    init() {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        serviceName = "a2m-" + String((0..<8).map { _ in alphabet.randomElement()! })
        password = String((0..<10).map { _ in alphabet.randomElement()! })
        qrImage = Self.makeQR("WIFI:T:ADB;S:\(serviceName);P:\(password);;")
    }

    deinit { task?.cancel() }

    private struct Service { let name: String; let type: String; let address: String }

    private static func mdnsServices() async -> [Service] {
        guard let r = try? await ADB.run(["mdns", "services"], timeout: 5), r.ok else { return [] }
        return r.stdout.split(separator: "\n").compactMap { line in
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard parts.count >= 3, parts[1].hasPrefix("_adb") else { return nil }
            return Service(name: parts[0], type: parts[1], address: parts[parts.count - 1])
        }
    }

    // MARK: QR flow

    func startQRListening() {
        task?.cancel()
        status = .waiting
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let services = await Self.mdnsServices()
                if let s = services.first(where: { $0.name == self.serviceName && $0.type.contains("pairing") }) {
                    await self.pair(address: s.address, code: self.password)
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    // MARK: Code flow

    func pairWithCode(address: String, code: String) {
        task?.cancel()
        task = Task { @MainActor [weak self] in
            await self?.pair(address: address.trimmingCharacters(in: .whitespaces),
                             code: code.trimmingCharacters(in: .whitespaces))
        }
    }

    func connect(address: String) {
        task?.cancel()
        var addr = address.trimmingCharacters(in: .whitespaces)
        if !addr.contains(":") { addr += ":5555" }
        status = .working("Connecting to \(addr)…")
        task = Task { @MainActor [weak self] in
            let r = try? await ADB.run(["connect", addr], timeout: 15)
            let out = r?.combined ?? ""
            if out.contains("connected to") && !out.contains("failed") {
                self?.status = .success("Connected to \(addr)")
            } else {
                self?.status = .failure(out.isEmpty ? "Could not connect to \(addr)." : out)
            }
        }
    }

    @MainActor
    private func pair(address: String, code: String) async {
        status = .working("Pairing with \(address)…")
        let r = try? await ADB.run(["pair", address, code], timeout: 20)
        let out = r?.combined ?? ""
        guard out.lowercased().contains("successfully paired") else {
            status = .failure(out.isEmpty ? "Pairing failed. Check the code and try again." : out)
            return
        }
        status = .working("Paired! Connecting…")
        let host = address.split(separator: ":").first.map(String.init) ?? address
        // adb reports the device's identity ("guid=adb-XXXX"); its auto-connected serial starts with it.
        var guid: String?
        if let r = out.range(of: #"guid=([^\]\s]+)"#, options: .regularExpression) {
            guid = String(out[r].dropFirst(5))
        }
        // After pairing the device advertises a connect service; adb often auto-connects, but help it along.
        for _ in 0..<15 {
            if Task.isCancelled { return }
            if let s = await Self.mdnsServices().first(where: { $0.type.contains("connect") && $0.address.hasPrefix(host + ":") }) {
                _ = try? await ADB.run(["connect", s.address], timeout: 10)
            }
            if let devices = try? await ADB.run(["devices"], timeout: 5),
               devices.stdout.split(separator: "\n").contains(where: { line in
                   (line.contains(host + ":") || (guid.map { line.contains($0) } ?? false)) && line.hasSuffix("device")
               }) {
                status = .success("Your device is connected over Wi‑Fi.")
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
        status = .success("Paired. If the device doesn't appear, use Connect with the IP shown in Wireless debugging.")
    }

    private static func makeQR(_ text: String) -> NSImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let cg = CIContext().createCGImage(output, from: output.extent) else {
            return NSImage()
        }
        return NSImage(cgImage: cg, size: NSSize(width: output.extent.width / 2, height: output.extent.height / 2))
    }
}
