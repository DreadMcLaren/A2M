import Foundation
import IOKit
import Observation

/// Recognises an Android phone or tablet the moment it's plugged in — before USB debugging is on —
/// from what every USB device reports to macOS (vendor/product IDs and name). This lets setup show
/// brand-specific instructions without asking the user which phone they have.
@MainActor
@Observable
final class USBPhoneDetector {
    static let shared = USBPhoneDetector()

    struct Phone: Identifiable, Equatable {
        let id: UInt64          // USB location; stable while plugged in
        let vendorID: Int
        let productID: Int
        let productName: String
        let brand: String       // "Samsung", "Google", …
        let maker: PhoneMaker
        let hasADB: Bool        // USB debugging is already on
        /// The USB serial number; for phones this is the same as the adb serial.
        var serialNumber: String = ""

        /// "Pixel 8 Pro" when the phone reports a real model name, otherwise the brand ("Samsung").
        var displayName: String {
            let lower = productName.lowercased()
            // Model codes like "RMX3771" or "SM-S928B" mean nothing to people; use the brand instead.
            let isModelCode = !productName.contains(" ")
                && productName.range(of: #"^[A-Z]{1,5}-?[A-Z0-9]*\d{3,}[A-Z0-9]*$"#, options: .regularExpression) != nil
            let generic = productName.isEmpty || lower.contains("android") || lower.contains("mtp")
                || lower.contains("composite") || lower == brand.lowercased() || lower.contains("_") || isModelCode
            return generic ? brand : productName
        }
    }

    private(set) var phones: [Phone] = []

    @ObservationIgnored private var port: IONotificationPortRef?
    @ObservationIgnored private var iterators: [io_iterator_t] = []

    private init() {}

    /// Starts watching USB plug/unplug events.
    func start() {
        guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(port, type, IOServiceMatching("IOUSBHostDevice"), { refcon, iterator in
                USBPhoneDetector.drain(iterator)
                guard let refcon else { return }
                let detector = Unmanaged<USBPhoneDetector>.fromOpaque(refcon).takeUnretainedValue()
                MainActor.assumeIsolated {
                    // A new device's interfaces (and an unplugged one's removal) settle a moment after
                    // the event; deciding then avoids briefly mistaking a mouse or headset for a phone.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { detector.rescan() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { detector.rescan() }
                }
            }, context, &iterator)
            if result == KERN_SUCCESS {
                Self.drain(iterator) // arms the notification
                iterators.append(iterator)
            }
        }
        rescan()
    }

    #if DEBUG
    /// Development only: pretend these phones are plugged in (for previews and tests).
    func simulate(_ phones: [Phone]) { self.phones = phones }
    #endif

    func rescan() {
        let found = Self.scan()
        if found != phones { phones = found }
    }

    /// Plugged-in phones that adb can't see yet (USB debugging is off). A phone's USB serial number
    /// is also its adb serial, so each one is matched exactly, even with several phones plugged in.
    func phonesNeedingDebugging(adbDevices: [AndroidDevice]) -> [Phone] {
        let adbSerials = Set(adbDevices.flatMap { $0.links.map(\.serial) })
        let anyCabled = adbDevices.contains { d in d.links.contains { $0.kind == .usb } }
        return phones.filter { phone in
            phone.serialNumber.isEmpty ? !anyCabled : !adbSerials.contains(phone.serialNumber)
        }
    }

    nonisolated private static func drain(_ iterator: io_iterator_t) {
        while case let object = IOIteratorNext(iterator), object != 0 { IOObjectRelease(object) }
    }

    // MARK: - Scanning

    nonisolated static func scan() -> [Phone] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var phones: [Phone] = []
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            guard let vendor = intProperty(device, "idVendor"), let product = intProperty(device, "idProduct") else { continue }
            let name = stringProperty(device, "USB Product Name") ?? stringProperty(device, "kUSBProductString") ?? ""
            let vendorName = stringProperty(device, "USB Vendor Name") ?? stringProperty(device, "kUSBVendorString") ?? ""
            let interfaces = interfaceTriples(device)
            let serial = stringProperty(device, "USB Serial Number") ?? stringProperty(device, "kUSBSerialNumberString") ?? ""
            // Location is unique per port; without it, combine the model with the serial number so two
            // identical phones never share an identity.
            let location = intProperty(device, "locationID").map { UInt64($0) }
                ?? (UInt64(vendor) << 48 | UInt64(product) << 32 | UInt64(truncatingIfNeeded: serial.hashValue) & 0xFFFF_FFFF)
            if var phone = classify(id: location, vendor: vendor, product: product, name: name,
                                    vendorName: vendorName, interfaces: interfaces) {
                phone.serialNumber = serial
                phones.append(phone)
            }
        }
        return phones
    }

    /// Decides whether a USB device is an Android phone/tablet and which brand it is.
    /// `interfaces` are (class, subclass, protocol) triples.
    nonisolated static func classify(id: UInt64, vendor: Int, product: Int, name: String, vendorName: String,
                                     interfaces: [(Int, Int, Int)]) -> Phone? {
        let hasADB = interfaces.contains { $0.0 == 0xFF && $0.1 == 0x42 && $0.2 == 0x01 }
        // MTP/PTP (file transfer / photos) — how phones appear with debugging off.
        let hasMediaTransfer = interfaces.contains { $0.0 == 0x06 } || name.uppercased().contains("MTP")
        let looksAndroid = hasADB || hasMediaTransfer || name.lowercased().contains("android")
        // Mice/keyboards, audio, storage, hubs, cameras and printers are never phones — even from phone brands
        // (Xiaomi mouse receivers, Motorola earbuds, Samsung drives…).
        let accessoryClasses: Set<Int> = [0x01, 0x03, 0x07, 0x08, 0x09, 0x0E, 0x10, 0xE0]
        if !hasADB, !interfaces.isEmpty, interfaces.allSatisfy({ accessoryClasses.contains($0.0) }) { return nil }

        let brand: String
        let maker: PhoneMaker
        switch vendor {
        case 0x18D1: // Google (also used by many Android devices in debugging mode)
            let isPixel = name.lowercased().contains("pixel")
            brand = isPixel ? "Google Pixel" : (vendorName.isEmpty || vendorName.lowercased() == "google" ? "Android device" : vendorName.capitalized)
            maker = isPixel ? .pixel : PhoneMaker.guess(vendorName) ?? .other
        case 0x04E8: // Samsung Electronics — phones use product IDs 0x68xx; drives and monitors don't
            guard (0x6800...0x68FF).contains(product) || looksAndroid else { return nil }
            brand = "Samsung Galaxy"; maker = .samsung
        case 0x2717: brand = "Xiaomi"; maker = .xiaomi
        case 0x2A70: brand = "OnePlus"; maker = .oneplus
        case 0x22D9: brand = vendorName.lowercased().contains("realme") ? "realme" : "OPPO"; maker = .oneplus
        case 0x22B8: brand = "Motorola"; maker = .motorola
        case 0x2D95: brand = "vivo"; maker = .other
        case 0x2E04: brand = "Nokia"; maker = .other
        case 0x0FCE: brand = "Sony"; maker = .other
        case 0x339B: brand = "Honor"; maker = .other
        // Vendors that also make modems, VR headsets or peripherals: only with Android interfaces.
        case 0x12D1: guard looksAndroid else { return nil }; brand = "Huawei"; maker = .other
        case 0x19D2: guard looksAndroid else { return nil }; brand = "ZTE"; maker = .other
        case 0x0BB4: guard looksAndroid else { return nil }; brand = "HTC"; maker = .other
        case 0x17EF: guard looksAndroid else { return nil }; brand = "Lenovo"; maker = .motorola
        case 0x0B05: guard looksAndroid else { return nil }; brand = "ASUS"; maker = .other
        case 0x1004: guard looksAndroid else { return nil }; brand = "LG"; maker = .other
        default:
            // Any other brand still exposes the standard ADB interface once debugging is on.
            guard hasADB else { return nil }
            brand = vendorName.isEmpty ? "Android device" : vendorName.capitalized
            maker = PhoneMaker.guess(vendorName) ?? .other
        }
        return Phone(id: id, vendorID: vendor, productID: product, productName: name,
                     brand: brand, maker: maker, hasADB: hasADB)
    }

    nonisolated private static func interfaceTriples(_ device: io_object_t) -> [(Int, Int, Int)] {
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(children) }
        var result: [(Int, Int, Int)] = []
        while case let child = IOIteratorNext(children), child != 0 {
            if let cls = intProperty(child, "bInterfaceClass") {
                result.append((cls, intProperty(child, "bInterfaceSubClass") ?? 0, intProperty(child, "bInterfaceProtocol") ?? 0))
            }
            IOObjectRelease(child)
        }
        return result
    }

    nonisolated private static func intProperty(_ entry: io_object_t, _ key: String) -> Int? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    }

    nonisolated private static func stringProperty(_ entry: io_object_t, _ key: String) -> String? {
        let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
        return value?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
