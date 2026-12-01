import SwiftUI

struct PairingView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case qr = "QR Code", code = "Pairing Code", connect = "IP Address"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var pairing = WirelessPairing()
    @State private var mode: Mode
    /// The address A2M filled in from the network, so a newer one replaces it but a typed one is kept.
    @State private var autoFilled = ""

    init(initialMode: Mode = .qr) {
        _mode = State(initialValue: initialMode)
    }
    @State private var pairAddress = ""
    @State private var pairCode = ""
    @State private var connectAddress = ""

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 4) {
                Text("Pair over Wi‑Fi")
                    .font(.title2.weight(.bold))
                Text("Your Mac and Android device must be on the same network. Requires Android 11 or later.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Picker("", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)

            Group {
                switch mode {
                case .qr: qrPane
                case .code: codePane
                case .connect: connectPane
                }
            }
            .frame(maxWidth: .infinity, minHeight: 300)

            statusRow

            HStack {
                Spacer()
                Button(isSuccess ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(isSuccess ? .defaultAction : .cancelAction)
                    .buttonStyle(.glass)
                    .controlSize(.large)
            }
        }
        .padding(26)
        .frame(width: 480)
        .onAppear { start(mode) }
        .onDisappear { pairing.stop() }
        .onChange(of: mode) { _, new in start(new) }
        .onChange(of: pairing.foundPairingAddress) { _, found in
            // Fill in the phone's address once it's found (and a newer one if its pairing screen was
            // reopened) — unless the user typed their own.
            if let found, pairAddress.isEmpty || pairAddress == autoFilled {
                pairAddress = found
                autoFilled = found
            }
        }
        .animation(.spring(duration: 0.3), value: mode)
        .animation(.spring(duration: 0.3), value: pairing.status)
    }

    private func start(_ mode: Mode) {
        pairing.stop()
        switch mode {
        case .qr: pairing.startQRListening()
        case .code: pairing.startCodeDiscovery()
        case .connect: break
        }
    }

    private var isSuccess: Bool {
        if case .success = pairing.status { return true }
        return false
    }

    private var qrPane: some View {
        HStack(alignment: .center, spacing: 22) {
            Image(nsImage: pairing.qrImage)
                .interpolation(.none)
                .resizable()
                .frame(width: 180, height: 180)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
            VStack(alignment: .leading, spacing: 12) {
                SetupStep(number: 1, text: "Open **Settings › Developer options › Wireless debugging**.")
                SetupStep(number: 2, text: "Tap **Pair device with QR code**.")
                SetupStep(number: 3, text: "Scan this code. A2M connects automatically.")
            }
        }
    }

    private var codePane: some View {
        VStack(alignment: .leading, spacing: 14) {
            SetupStep(number: 1, text: "In **Wireless debugging**, tap **Pair device with pairing code**.")
            SetupStep(number: 2, text: pairing.foundPairingAddress == nil
                      ? "Enter the IP address & port and the six-digit code shown on the device."
                      : "Found it on your network — enter the six-digit code shown on the device.")
            Form {
                TextField("IP address & port", text: $pairAddress, prompt: Text("192.168.1.20:37099"))
                TextField("Pairing code", text: $pairCode, prompt: Text("123456"))
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: 120)
            HStack {
                Spacer()
                Button("Pair") { pairing.pairWithCode(address: pairAddress, code: pairCode) }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!pairAddress.contains(":") || pairCode.filter(\.isNumber).count < 6)
            }
        }
    }

    private var connectPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            SetupStep(number: 1, text: "For an already-paired device, use the **IP address & port** shown at the top of **Wireless debugging**.")
            SetupStep(number: 2, text: "Phones switched to Wi‑Fi over a cable (older Android) use port **5555**.")
            Form {
                TextField("IP address & port", text: $connectAddress, prompt: Text("192.168.1.20:5555"))
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: 70)
            HStack {
                Spacer()
                Button("Connect") { pairing.connect(address: connectAddress) }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(connectAddress.isEmpty)
            }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        HStack(spacing: 8) {
            switch pairing.status {
            case .idle:
                EmptyView()
            case .waiting:
                ProgressView().controlSize(.small)
                Text("Waiting for your device to scan the code…")
            case .working(let message):
                ProgressView().controlSize(.small)
                Text(message)
            case .success(let message):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(message)
            case .failure(let message):
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                Text(message).lineLimit(3)
                if mode == .qr {
                    Button("Retry") { pairing.startQRListening() }.buttonStyle(.link)
                }
            case .needsPort(let host):
                PairedPortEntry(pairing: pairing, host: host)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(minHeight: 22)
    }
}

/// After pairing, when the phone's connection port didn't reach this Mac (some networks, and phones saving
/// power, drop the announcements): the port is read off the phone's Wireless debugging screen instead.
struct PairedPortEntry: View {
    let pairing: WirelessPairing
    let host: String
    @State private var port = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("Paired! One more step", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout.weight(.semibold))
            Text("Your network didn't pass on where to connect. Enter the port shown under **IP address & port** in Wireless debugging:")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 3) {
                Text(host + ":").monospacedDigit()
                TextField("port", text: $port)
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .frame(width: 72)
                    .focused($focused)
                    .onSubmit(connect)
            }
            Button("Connect", action: connect)
                .buttonStyle(.glassProminent)
                .tint(Color(red: 0.1, green: 0.72, blue: 0.5))
                .disabled(UInt16(port.trimmingCharacters(in: .whitespaces)) == nil)
            if let problem = pairing.portProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .onAppear { focused = true }
    }

    private func connect() { pairing.connect(host: host, port: port) }
}
