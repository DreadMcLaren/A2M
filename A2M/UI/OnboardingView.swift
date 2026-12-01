import AppKit
import SwiftUI

/// Shows the setup assistant until setup is finished (or whenever the Android tools go missing),
/// then the device list.
struct RootView: View {
    @Environment(DeviceStore.self) private var store
    @AppStorage(Pref.onboardingComplete) private var onboardingComplete = false
    /// Set when another part of the app sends the user straight to a step (e.g. "Show Me How").
    @AppStorage("onboardingStartStep") private var startStep = ""

    var body: some View {
        Group {
            if !onboardingComplete || !store.adbAvailable {
                OnboardingView(startAtTools: onboardingComplete,
                               initialStep: startStep == "connect" && store.adbAvailable ? .connect : nil) {
                    startStep = ""
                    onboardingComplete = true
                }
                    .transition(.opacity)
            } else {
                DeviceListView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: onboardingComplete)
    }
}

// MARK: - Assistant

enum OnboardingStep: Int, CaseIterable, Identifiable {
    case welcome, tools, connect, finish

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .welcome: return "Welcome"
        case .tools: return "Android Tools"
        case .connect: return "Connect"
        case .finish: return "All Set"
        }
    }

    var symbol: String {
        switch self {
        case .welcome: return "hand.wave"
        case .tools: return "shippingbox"
        case .connect: return "wifi"
        case .finish: return "checkmark.seal"
        }
    }
}

struct OnboardingView: View {
    let startAtTools: Bool
    let onFinish: () -> Void

    @Environment(DeviceStore.self) private var store
    @State private var step: OnboardingStep = .welcome
    @State private var installer = PlatformToolsInstaller()
    @State private var forward = true
    @AppStorage(Pref.connection) private var connection = ConnectionPreference.wireless.rawValue

    init(startAtTools: Bool, initialStep: OnboardingStep? = nil, onFinish: @escaping () -> Void) {
        self.startAtTools = startAtTools
        self.onFinish = onFinish
        _step = State(initialValue: initialStep ?? (startAtTools ? .tools : .welcome))
    }

    private var toolsReady: Bool {
        if case .done = installer.state { return true }
        return store.adbAvailable
    }
    private var readyDevice: AndroidDevice? {
        let ready = store.devices.filter { $0.state == .device }
        return ready.first { $0.hasWiFi } ?? ready.first
    }

    /// A device connected the way the user chose. With Wi‑Fi chosen, a cabled phone also counts
    /// once switching it to Wi‑Fi isn't possible (it can keep using the cable).
    private var connectedForChosenMode: AndroidDevice? {
        let ready = store.devices.filter { $0.state == .device }
        if connection == ConnectionPreference.usb.rawValue { return ready.first }
        if let wifi = ready.first(where: { $0.hasWiFi }) { return wifi }
        return ready.first { d in
            if d.isEmulator { return true }
            if case .failed = WirelessManager.shared.setup[d.id] { return true }
            return false
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider().opacity(0.4)
            VStack(spacing: 0) {
                ZStack {
                    content
                        .id(step)
                        .transition(.asymmetric(
                            insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                footer
            }
        }
        .frame(minWidth: 820, minHeight: 600)
        .background(BackdropView())
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AppGlyph(size: 34)
                VStack(alignment: .leading, spacing: 0) {
                    Text("A2M").font(.system(size: 16, weight: .bold, design: .rounded))
                    Text("Setup Assistant").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 44)
            .padding(.bottom, 28)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(OnboardingStep.allCases) { s in
                    StepRow(step: s, state: rowState(s))
                }
            }
            Spacer()
            Text("Takes about 2 minutes")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 20)
        }
        .padding(.horizontal, 20)
        .frame(width: 230)
        .background(.ultraThinMaterial.opacity(0.5))
    }

    private func rowState(_ s: OnboardingStep) -> StepRow.RowState {
        if s == step { return .current }
        return s.rawValue < step.rawValue ? .done : .upcoming
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome: WelcomeStep()
        case .tools: ToolsStep(installer: installer)
        case .connect: ConnectStep()
        case .finish: FinishStep(device: readyDevice)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if step != .welcome && step != .finish {
                Button("Back") { go(to: OnboardingStep(rawValue: step.rawValue - 1)!) }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .disabled(installer.isBusy)
            }
            Spacer()
            if step == .connect && connectedForChosenMode == nil {
                Button("Skip for Now") { go(to: .finish) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 6)
            }
            primaryButton
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 18)
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch step {
        case .welcome:
            continueButton("Get Started", enabled: true) { go(to: .tools) }
        case .tools:
            continueButton("Continue", enabled: toolsReady && !installer.isBusy) { go(to: .connect) }
        case .connect:
            continueButton("Continue", enabled: connectedForChosenMode != nil) { go(to: .finish) }
        case .finish:
            if let device = readyDevice {
                Button("Done") { onFinish() }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                continueButton("Start Mirroring", enabled: true) {
                    onFinish()
                    MirrorManager.shared.open(device)
                }
            } else {
                continueButton("Done", enabled: true) { onFinish() }
            }
        }
    }

    private func continueButton(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(minWidth: 110)
        }
        .buttonStyle(.glassProminent)
        .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .disabled(!enabled)
    }

    private func go(to next: OnboardingStep) {
        forward = next.rawValue > step.rawValue
        withAnimation(.spring(duration: 0.45, bounce: 0.12)) { step = next }
    }
}

private struct StepRow: View {
    enum RowState { case done, current, upcoming }
    let step: OnboardingStep
    let state: RowState

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(state == .upcoming ? Color.secondary.opacity(0.15) : Color(red: 0.1, green: 0.72, blue: 0.5))
                    .frame(width: 24, height: 24)
                if state == .done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                } else {
                    Text("\(step.rawValue + 1)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(state == .current ? .white : .secondary)
                }
            }
            Text(step.title)
                .font(.system(size: 13, weight: state == .current ? .semibold : .regular))
                .foregroundStyle(state == .upcoming ? .secondary : .primary)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(state == .current ? Color.primary.opacity(0.07) : .clear)
        )
        .animation(.easeOut(duration: 0.2), value: state)
    }
}

/// Shared layout for each step: icon, title, subtitle, content.
/// Lays content out at a comfortable reading width and scales it to the space available: up (bigger
/// text, steps and QR code) when there's room, down when the window is short — so setup screens fill
/// the window at any size, and never scroll or get cut off.
struct FitToHeight<Content: View>: View {
    var minScale: CGFloat = 0.6
    var maxScale: CGFloat = 1.6
    /// The width the content is designed at; wider spaces show it larger rather than stretched.
    var designWidth: CGFloat = 840
    @ViewBuilder var content: Content
    @State private var naturalHeight: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let layoutWidth = min(geo.size.width, designWidth)
            let widthScale = geo.size.width / max(layoutWidth, 1)
            let heightScale = naturalHeight > 0 ? geo.size.height / naturalHeight : 1
            let scale = min(maxScale, max(minScale, min(widthScale, heightScale)))
            content
                .frame(width: layoutWidth)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { naturalHeight = $0 }
                .scaleEffect(scale, anchor: .top)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                .animation(.easeOut(duration: 0.2), value: scale)
        }
    }
}

private struct StepPage<Content: View>: View {
    let symbol: String
    let title: String
    let subtitle: String
    @ViewBuilder var content: Content

    var body: some View {
        FitToHeight {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: symbol)
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color(red: 0.1, green: 0.72, blue: 0.5))
                        .frame(height: 32)
                    Text(title)
                        .font(.system(size: 28, weight: .bold))
                    Text(subtitle)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 40)
            .padding(.top, 34)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Step 1: Welcome

private struct WelcomeStep: View {
    var body: some View {
        StepPage(symbol: "rectangle.on.rectangle.angled",
                 title: "Your Android, on your Mac",
                 subtitle: "A2M shows your phone or tablet in a window you can use with your mouse, trackpad and keyboard. Let's get everything ready.") {
            VStack(alignment: .leading, spacing: 16) {
                FeatureRow(symbol: "play.rectangle", title: "See and hear it",
                           text: "Smooth, low-latency screen mirroring with sound.")
                FeatureRow(symbol: "cursorarrow.click.2", title: "Use it",
                           text: "Click, scroll, pinch and type — right-click goes back.")
                FeatureRow(symbol: "doc.on.clipboard", title: "Share between devices",
                           text: "Shared clipboard, drag-and-drop files, install apps.")
                FeatureRow(symbol: "lock.shield", title: "Private by design",
                           text: "Everything stays between your Mac and your phone. Nothing goes to the cloud.")
            }
            .padding(20)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))

            Text("You'll need: an Android phone or tablet (Android 5 or later) on the same Wi‑Fi as this Mac. A USB cable helps with older phones, or if you prefer a wired connection.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct FeatureRow: View {
    let symbol: String
    let title: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundStyle(Color(red: 0.1, green: 0.72, blue: 0.5))
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Step 2: Android tools

private struct ToolsStep: View {
    var installer: PlatformToolsInstaller
    @Environment(DeviceStore.self) private var store
    @State private var detectedVersion: String?
    @State private var pathRevision = 0

    var body: some View {
        StepPage(symbol: "shippingbox",
                 title: "Install Android Platform Tools",
                 subtitle: "A2M talks to your phone through Google's official Android Platform Tools. A2M installs them for you inside its own folder — nothing else on your Mac changes.") {
            Group {
                switch installer.state {
                case .downloading(let received, let total):
                    progressCard(title: "Downloading from Google…",
                                 detail: total > 0 ? "\(mb(received)) of \(mb(total))" : mb(received),
                                 fraction: total > 0 ? Double(received) / Double(total) : nil,
                                 cancellable: true)
                case .installing(let message):
                    progressCard(title: message, detail: nil, fraction: nil, cancellable: false)
                case .failed(let message):
                    failedCard(message)
                case .done:
                    readyCard
                case .idle:
                    if store.adbAvailable {
                        readyCard
                    } else {
                        installCard
                    }
                }
            }
            .animation(.spring(duration: 0.35), value: installer.state)
            .animation(.spring(duration: 0.35), value: store.adbAvailable)
        }
        .task(id: "\(store.adbAvailable)-\(pathRevision)-\(installer.state == .idle)") { await loadVersion() }
        .onChange(of: installer.state) { _, new in
            if case .done = new {
                Task { await DeviceStore.shared.refresh() }
            }
        }
    }

    private var installCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(Color(red: 0.1, green: 0.72, blue: 0.5))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Android Platform Tools").font(.headline)
                    Text("From Google · about 17 MB · verified before use").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Download & Install") { Task { await installer.install() } }
                    .buttonStyle(.glassProminent)
                    .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                    .controlSize(.large)
            }
            Divider().opacity(0.5)
            HStack(spacing: 4) {
                Text("By installing, you agree to the")
                Link("Android SDK terms", destination: PlatformToolsInstaller.termsURL)
                Text("·")
                Button("Use my own adb…") { chooseCustomADB() }
                    .buttonStyle(.link)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private var readyCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 34))
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: pathRevision)
            VStack(alignment: .leading, spacing: 3) {
                Text("Android Platform Tools are ready").font(.headline)
                Text(detailLine).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private var detailLine: String {
        let version = detectedVersion.map { "Version \($0)" } ?? "Installed"
        if ADB.usingManagedCopy { return "\(version) · installed by A2M" }
        return "\(version) · using \(ADB.path ?? "adb")"
    }

    private func progressCard(title: String, detail: String?, fraction: Double?, cancellable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if let detail { Text(detail).font(.callout.monospacedDigit()).foregroundStyle(.secondary) }
            }
            if let fraction {
                ProgressView(value: fraction).progressViewStyle(.linear)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if cancellable {
                Button("Cancel") { installer.cancel() }
                    .buttonStyle(.link)
                    .font(.callout)
            }
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private func failedCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 24))
                    .symbolRenderingMode(.multicolor)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Installation didn't finish").font(.headline)
                    Text(message).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Button("Try Again") { Task { await installer.install() } }
                    .buttonStyle(.glassProminent)
                    .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                Button("Use my own adb…") { chooseCustomADB() }
                    .buttonStyle(.glass)
            }
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private func mb(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func loadVersion() async {
        guard let path = ADB.path else { detectedVersion = nil; return }
        detectedVersion = await Task.detached { try? PlatformToolsInstaller.adbVersion(URL(fileURLWithPath: path)) }.value
    }

    private func chooseCustomADB() {
        let panel = NSOpenPanel()
        panel.message = "Choose an existing adb program (for example inside Android Studio's platform-tools folder)."
        panel.prompt = "Use This adb"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard (try? PlatformToolsInstaller.adbVersion(url)) != nil else {
            let alert = NSAlert()
            alert.messageText = "That isn't a working adb"
            alert.informativeText = "Choose the file named “adb” inside a platform-tools folder."
            alert.runModal()
            return
        }
        UserDefaults.standard.set(url.path, forKey: "customADBPath")
        ADB.refreshPath()
        ADB.startServer()
        pathRevision += 1
        Task { await DeviceStore.shared.refresh() }
    }
}

// MARK: - Step 3: Connect (adaptive; detects the phone, no brand picking)

/// Where Android's settings live for each family of phones. Picked automatically from the USB
/// device or the connected phone — the user never has to choose.
enum PhoneMaker: String, CaseIterable, Identifiable {
    case pixel, samsung, xiaomi, oneplus, motorola, other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pixel: return "Google Pixel"
        case .samsung: return "Samsung Galaxy"
        case .xiaomi: return "Xiaomi, Redmi or POCO"
        case .oneplus: return "OnePlus, OPPO or realme"
        case .motorola: return "Motorola"
        case .other: return "Another brand"
        }
    }

    /// Short name for headings ("Set up your Pixel").
    var shortName: String {
        switch self {
        case .pixel: return "Pixel"
        case .samsung: return "Galaxy"
        case .xiaomi: return "Xiaomi"
        case .oneplus: return "phone"
        case .motorola: return "Motorola"
        case .other: return "phone"
        }
    }

    var wirelessDebuggingPath: String {
        switch self {
        case .other: return "Settings and search for **Wireless debugging**"
        default: return developerOptionsPath.replacingOccurrences(of: " (at the very bottom)", with: "") + " › **Wireless debugging**"
        }
    }

    var buildNumberPath: String {
        switch self {
        case .pixel: return "Settings › About phone › **Build number**"
        case .samsung: return "Settings › About phone › Software information › **Build number**"
        case .xiaomi: return "Settings › About phone › **OS version** (or **MIUI version**)"
        case .oneplus: return "Settings › About device › Version › **Build number**"
        case .motorola: return "Settings › About phone › **Build number**"
        case .other: return "Settings and search for **Build number**"
        }
    }

    var developerOptionsPath: String {
        switch self {
        case .pixel, .motorola: return "Settings › System › **Developer options**"
        case .samsung: return "Settings › **Developer options** (at the very bottom)"
        case .xiaomi: return "Settings › Additional settings › **Developer options**"
        case .oneplus: return "Settings › System settings › **Developer options**"
        case .other: return "Settings and search for **USB debugging**"
        }
    }

    /// Extra switch some makers need before a computer may control the phone.
    var extraStep: String? {
        switch self {
        case .xiaomi: return "Also turn on **USB debugging (Security settings)** in the same menu so A2M can control the phone. It needs a signed-in Mi account."
        case .oneplus: return "On OPPO and realme phones, also turn on **Disable permission monitoring** in the same menu."
        default: return nil
        }
    }

    /// From a manufacturer or vendor name.
    static func guess(_ manufacturer: String?) -> PhoneMaker? {
        guard let m = manufacturer?.lowercased() else { return nil }
        if m.contains("google") { return .pixel }
        if m.contains("samsung") { return .samsung }
        if m.contains("xiaomi") || m.contains("redmi") || m.contains("poco") { return .xiaomi }
        if m.contains("oneplus") || m.contains("oppo") || m.contains("realme") { return .oneplus }
        if m.contains("motorola") || m.contains("lenovo") { return .motorola }
        return nil
    }
}

private struct InstructionStep: View {
    let number: Int
    let title: String
    let markdown: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(number)")
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color(red: 0.1, green: 0.72, blue: 0.5).opacity(0.18)))
                .foregroundStyle(Color(red: 0.1, green: 0.72, blue: 0.5))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 15, weight: .semibold))
                markdownText(markdown)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Renders inline **bold** from runtime strings (interpolated LocalizedStringKeys don't parse markdown).
func markdownText(_ s: String) -> Text {
    if let attributed = try? AttributedString(markdown: s) { return Text(attributed) }
    return Text(s)
}

/// The guided "connect a phone" flow, used by the setup assistant and the Add Device sheet.
struct ConnectStep: View {
    /// Devices to ignore (already connected when the Add Device sheet opened), so it guides a new one.
    var ignoredDeviceIDs: Set<String> = []

    @Environment(DeviceStore.self) private var store
    @AppStorage(Pref.connection) private var connection = ConnectionPreference.wireless.rawValue
    @State private var pairing = WirelessPairing()
    @State private var showPairingCode = false
    @State private var pulse = false
    /// The brand the user picked when no phone was detected ("" = not picked yet).
    @AppStorage("onboardingPhoneMaker") private var chosenMakerRaw = ""

    private var detector: USBPhoneDetector { USBPhoneDetector.shared }
    private var chosenMaker: PhoneMaker? { PhoneMaker(rawValue: chosenMakerRaw) }
    private var wirelessMode: Bool { connection == ConnectionPreference.wireless.rawValue }
    private var devices: [AndroidDevice] { store.devices.filter { !ignoredDeviceIDs.contains($0.id) } }
    private var ready: [AndroidDevice] { devices.filter { $0.state == .device } }
    private var waitingForAllow: AndroidDevice? { devices.first { $0.state == .unauthorized } }
    private var settling: AndroidDevice? { devices.first { [.authorizing, .connecting].contains($0.state) } }
    private var accent: Color { Color(red: 0.1, green: 0.72, blue: 0.5) }

    /// A phone on the cable that adb can't see yet — USB debugging is still off.
    private var phoneNeedingDebugging: USBPhoneDetector.Phone? {
        detector.phonesNeedingDebugging(adbDevices: store.devices).first
    }

    /// The name to use for the phone in messages.
    private var phoneName: String { detector.phones.first?.displayName ?? "your phone" }

    var body: some View {
        StepPage(symbol: wirelessMode ? "wifi" : "cable.connector",
                 title: "Connect your phone",
                 subtitle: wirelessMode
                    ? "Connect over Wi‑Fi so you never need a cable. Your phone and Mac must be on the same network."
                    : "Connect with a USB cable. A2M recognises your phone and shows you exactly what to do.") {
            Picker("", selection: $connection) {
                Text("Wireless (recommended)").tag(ConnectionPreference.wireless.rawValue)
                Text("USB cable").tag(ConnectionPreference.usb.rawValue)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)
            .onChange(of: connection) { _, _ in DeviceStore.shared.preferenceChanged() }

            content
                .animation(.spring(duration: 0.4), value: devices.map { "\($0.id)\($0.state)\($0.links.count)" })
                .animation(.spring(duration: 0.4), value: detector.phones)
                .animation(.spring(duration: 0.3), value: connection)
        }
        .onAppear {
            detector.start()
            updateListening()
        }
        .onDisappear { pairing.stop() }
        .onChange(of: connection) { _, _ in updateListening() }
        .onChange(of: ready.map(\.id)) { _, _ in updateListening() }
        .onChange(of: waitingForAllow?.id) { _, _ in updateListening() }
        .onChange(of: detector.phones) { _, phones in
            // A recognised phone decides the brand; remember it in case it's unplugged again.
            if let maker = phones.first?.maker { chosenMakerRaw = maker.rawValue }
            updateListening()
        }
        .onChange(of: chosenMakerRaw) { _, _ in updateListening() }
        .sheet(isPresented: $showPairingCode) { PairingView(initialMode: .code) }
    }

    /// Listen for QR pairing only while the QR code is on screen.
    private func updateListening() {
        let showingQR = wirelessMode && ready.isEmpty && waitingForAllow == nil && phoneNeedingDebugging == nil
            && chosenMaker != nil
        if showingQR {
            pairing.ensureQRListening()
        } else {
            pairing.stop()
        }
    }

    // MARK: State machine

    @ViewBuilder
    private var content: some View {
        if wirelessMode, let device = ready.first(where: { $0.hasWiFi }) {
            statusLayout(symbol: "checkmark.circle.fill", color: .green,
                         title: "\(device.displayName) is connected over Wi‑Fi",
                         text: device.hasCable ? "You can unplug the cable now." : "No cable needed.")
        } else if wirelessMode, let device = ready.first(where: { $0.hasCable }) {
            cabledToWiFi(device)
        } else if !wirelessMode, let device = ready.first {
            statusLayout(symbol: "checkmark.circle.fill", color: .green,
                         title: "\(device.displayName) is connected",
                         text: [device.androidVersion.map { "Android \($0)" }, device.connectionLabel]
                            .compactMap { $0 }.joined(separator: " · "))
        } else if waitingForAllow != nil {
            statusLayout(symbol: "hand.tap.fill", color: .orange,
                         title: "Tap Allow on \(phoneName)",
                         text: "Unlock it and tap **Allow** on “Allow USB debugging?”. Tick **Always allow from this computer** so you won't be asked again.")
        } else if let phone = phoneNeedingDebugging {
            foundPhone(phone)
        } else if settling != nil {
            progressLayout(title: "Connecting…", text: "Hang on a moment.")
        } else if let maker = chosenMaker {
            if wirelessMode { wirelessGuide(maker) } else { usbGuide(maker) }
        } else {
            brandPicker
        }
    }

    /// Plugged in, recognised, but USB debugging is off: show exactly where to tap on this brand.
    private func foundPhone(_ phone: USBPhoneDetector.Phone) -> some View {
        let maker = phone.maker
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 0.24, green: 0.86, blue: 0.52), Color(red: 0.05, green: 0.6, blue: 0.55)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "smartphone")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.white)
                }
                .frame(width: 46, height: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Found your \(phone.displayName)")
                        .font(.title3.weight(.semibold))
                    Text(phone.hasADB
                         ? "USB debugging is on — connecting now."
                         : "A few quick switches on the phone and you're connected:")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Divider().opacity(0.5)
            InstructionStep(number: 1, title: "Unlock Developer options",
                            markdown: "Open \(maker.buildNumberPath) and tap it **7 times**. Enter your PIN if asked.")
            InstructionStep(number: 2, title: "Turn on USB debugging",
                            markdown: "Open \(maker.developerOptionsPath) and switch on **USB debugging**.")
            if let extra = maker.extraStep {
                InstructionStep(number: 3, title: "One more switch", markdown: extra)
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(phone.hasADB ? "Almost there…" : "Waiting for USB debugging…")
                        .foregroundStyle(.secondary)
                    if phone.hasADB {
                        Text("Taking a while? Unplug the phone and plug it back in.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                if wirelessMode {
                    Label("Then A2M switches it to Wi‑Fi", systemImage: "wifi")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    // MARK: Wireless

    /// Nothing detected: ask which phone it is (or just plug it in and A2M recognises it).
    private var brandPicker: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Which phone or tablet do you have?").font(.headline)
                    Text("Or just plug it in with a USB cable — A2M recognises it automatically.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Looking…").font(.caption).foregroundStyle(.secondary)
                }
                .help("A2M is watching for a phone to be plugged in")
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(PhoneMaker.allCases) { maker in
                    BrandTile(maker: maker) { chosenMakerRaw = maker.rawValue }
                }
            }
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    /// Heading for a brand-specific guide, with a way to pick again.
    private func guideHeader(_ maker: PhoneMaker, detected: Bool) -> some View {
        HStack(spacing: 8) {
            Text("Set up your \(maker.shortName)").font(.system(size: 16, weight: .semibold))
            Text("· \(maker.title)").font(.system(size: 14)).foregroundStyle(.secondary)
            Spacer()
            if !detected {
                Button("Change") { chosenMakerRaw = "" }
                    .buttonStyle(.link)
                    .font(.system(size: 14))
            }
        }
    }

    /// Wi‑Fi: the exact switches for this brand beside the QR code to scan.
    @ViewBuilder
    private func wirelessGuide(_ maker: PhoneMaker) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            guideHeader(maker, detected: false)
            HStack(alignment: .top, spacing: 22) {
                VStack(alignment: .leading, spacing: 14) {
                    InstructionStep(number: 1, title: "Unlock Developer options",
                                    markdown: "Open \(maker.buildNumberPath) and tap it **7 times**. Enter your PIN if asked.")
                    InstructionStep(number: 2, title: "Turn on Wireless debugging",
                                    markdown: "Open \(maker.wirelessDebuggingPath), switch it on and allow your Wi‑Fi network.")
                    if let extra = maker.extraStep {
                        InstructionStep(number: 3, title: "One more switch", markdown: extra)
                    }
                    InstructionStep(number: maker.extraStep == nil ? 3 : 4, title: "Scan to pair",
                                    markdown: "Tap **Pair device with QR code** and scan the code.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 10) {
                    Image(nsImage: pairing.qrImage)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 176, height: 176)
                        .padding(11)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white))
                    pairingStatus
                        .font(.callout)
                        .frame(maxWidth: 200)
                    Button("Use a pairing code") { showPairingCode = true }
                        .buttonStyle(.link)
                        .font(.callout)
                }
                .frame(width: 210)
            }
            Divider().opacity(0.5)
            Label("Older phone, or no Wireless debugging? Plug it in once — A2M switches it to Wi‑Fi for you.",
                  systemImage: "cable.connector")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    /// USB: the exact switch for this brand, then plug in.
    @ViewBuilder
    private func usbGuide(_ maker: PhoneMaker) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            guideHeader(maker, detected: false)
            InstructionStep(number: 1, title: "Unlock Developer options",
                            markdown: "Open \(maker.buildNumberPath) and tap it **7 times**. Enter your PIN if asked.")
            InstructionStep(number: 2, title: "Turn on USB debugging",
                            markdown: "Open \(maker.developerOptionsPath) and switch on **USB debugging**.")
            if let extra = maker.extraStep {
                InstructionStep(number: 3, title: "One more switch", markdown: extra)
            }
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .stroke(Color.green.opacity(0.3), lineWidth: 2)
                        .frame(width: 30, height: 30)
                        .scaleEffect(pulse ? 1.35 : 0.9)
                        .opacity(pulse ? 0 : 1)
                    Image(systemName: "cable.connector").foregroundStyle(accent)
                }
                .frame(width: 26)
                .onAppear {
                    withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { pulse = true }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(maker.extraStep == nil ? 3 : 4). Plug in your \(maker.shortName)").font(.headline)
                    Text("Use a USB cable and unlock the phone.").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))

        DisclosureGroup("Phone not recognised?") {
            VStack(alignment: .leading, spacing: 8) {
                TroubleshootRow(text: "Use a cable that carries data — some charging-only cables don't. Try another cable or USB port.")
                TroubleshootRow(text: "Unlock the phone. If it asks what the USB connection is for, choose **File transfer**.")
                TroubleshootRow(text: "Using a USB hub or dock? Try plugging straight into the Mac.")
                TroubleshootRow(text: "Never saw the “Allow USB debugging?” prompt? In Developer options tap **Revoke USB debugging authorizations**, then unplug and plug in again.")
            }
            .padding(.top, 8)
        }
        .font(.callout)
    }

    /// On the cable while Wi‑Fi is preferred: the automatic switch to Wi‑Fi.
    @ViewBuilder
    private func cabledToWiFi(_ device: AndroidDevice) -> some View {
        switch WirelessManager.shared.setup[device.id] {
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 12) {
                statusLayout(symbol: "wifi.exclamationmark", color: .orange,
                             title: "Couldn't switch \(device.displayName) to Wi‑Fi",
                             text: reason)
                HStack {
                    if WirelessManager.isLocalNetworkBlock(reason) {
                        Button("Open Local Network Settings") { NSWorkspace.shared.open(WirelessManager.localNetworkSettingsURL) }
                            .buttonStyle(.glass)
                    }
                    Button("Try Again") { Task { await WirelessManager.shared.retry(device) } }
                        .buttonStyle(.glassProminent)
                        .tint(accent)
                    Text("Or keep using the cable — you can set up Wi‑Fi later from the device list.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        case .working(let message):
            progressLayout(title: "Switching \(device.displayName) to Wi‑Fi…", text: message)
        case .ready, .none:
            if device.isEmulator {
                statusLayout(symbol: "checkmark.circle.fill", color: .green,
                             title: "\(device.displayName) is connected",
                             text: "Emulators connect through this Mac, so no Wi‑Fi is needed.")
            } else if device.hardwareSerial == nil {
                // A2M starts the switch by itself as soon as it has identified the phone.
                progressLayout(title: "\(device.displayName) is connected by cable", text: "Getting ready to switch it to Wi‑Fi…")
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    statusLayout(symbol: "cable.connector", color: accent,
                                 title: "\(device.displayName) is connected by cable",
                                 text: "Switch it to Wi‑Fi so you can unplug it. Your phone must be on the same Wi‑Fi as this Mac.")
                    Button("Switch to Wi‑Fi") { Task { await WirelessManager.shared.retry(device) } }
                        .buttonStyle(.glassProminent)
                        .tint(accent)
                }
            }
        }
    }

    @ViewBuilder
    private var pairingStatus: some View {
        HStack(spacing: 6) {
            switch pairing.status {
            case .idle, .waiting:
                ProgressView().controlSize(.small)
                Text("Waiting for your phone…").foregroundStyle(.secondary)
            case .working(let message):
                ProgressView().controlSize(.small)
                Text(message).foregroundStyle(.secondary)
            case .success(let message):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(message).foregroundStyle(.secondary)
            case .failure(let message):
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                Text(message).foregroundStyle(.secondary).lineLimit(2)
                Button("Retry") { pairing.startQRListening() }.buttonStyle(.link)
            case .needsPort(let host):
                PairedPortEntry(pairing: pairing, host: host)
            }
        }
        .font(.callout)
    }

    // MARK: Shared pieces

    private func progressLayout(title: String, text: String) -> some View {
        HStack(spacing: 18) {
            ProgressView().controlSize(.large).frame(width: 70)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private func statusLayout(symbol: String, color: Color, title: String, text: String) -> some View {
        HStack(spacing: 18) {
            Image(systemName: symbol)
                .font(.system(size: 34))
                .foregroundStyle(color)
                .symbolEffect(.bounce, value: title)
                .frame(width: 70)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                markdownText(text).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(20)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

private struct BrandTile: View {
    let maker: PhoneMaker
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: maker == .other ? "questionmark.circle" : "smartphone")
                    .font(.system(size: 17))
                    .foregroundStyle(Color(red: 0.1, green: 0.72, blue: 0.5))
                    .frame(width: 22)
                Text(maker.title)
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.1 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(hovering ? 0.18 : 0.08))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .accessibilityLabel(Text(maker.title))
    }
}

private struct TroubleshootRow: View {
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "circle.fill").font(.system(size: 4)).foregroundStyle(.secondary)
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Step 5: Finish

private struct FinishStep: View {
    let device: AndroidDevice?

    var body: some View {
        StepPage(symbol: "checkmark.seal.fill",
                 title: device == nil ? "A2M is installed" : "You're all set",
                 subtitle: device == nil
                    ? "Plug in your phone whenever you're ready — it'll appear in the device list."
                    : "\(device!.displayName) is ready to mirror. Here are a few things worth knowing:") {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                TipTile(symbol: "cursorarrow.click.2", title: "Right-click", text: "Goes back")
                TipTile(symbol: "command", title: "⌘1  ⌘2", text: "Home and recent apps")
                TipTile(symbol: "doc.on.clipboard", title: "⌘C  ⌘V", text: "Clipboard is shared")
                TipTile(symbol: "tray.and.arrow.down", title: "Drag & drop", text: "Send files, install APKs")
                TipTile(symbol: "camera.viewfinder", title: "⌘S", text: "Screenshot to Desktop")
                TipTile(symbol: "wifi", title: "Wi‑Fi or cable", text: "Choose in Settings › Connection")
            }
        }
    }
}

private struct TipTile: View {
    let symbol: String
    let title: String
    let text: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundStyle(Color(red: 0.1, green: 0.72, blue: 0.5))
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.semibold))
                Text(text).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }
}
