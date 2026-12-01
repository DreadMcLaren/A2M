import AppKit
import SwiftUI

struct SettingsView: View {
    @AppStorage(Pref.maxSize) private var maxSize = 1920
    @AppStorage(Pref.bitRate) private var bitRate = 12
    @AppStorage(Pref.maxFps) private var maxFps = 0
    @AppStorage(Pref.codec) private var codec = "h264"
    @AppStorage(Pref.audio) private var audio = true
    @AppStorage(Pref.stayAwake) private var stayAwake = true
    @AppStorage(Pref.screenOff) private var screenOff = true
    @AppStorage(Pref.powerOffOnClose) private var powerOffOnClose = false
    @AppStorage(Pref.showTouches) private var showTouches = false
    @AppStorage(Pref.alwaysOnTop) private var alwaysOnTop = false
    @AppStorage(Pref.connection) private var connection = ConnectionPreference.wireless.rawValue
    @AppStorage(Pref.wirelessBitRate) private var wirelessBitRate = 8
    @AppStorage(Pref.smoothPlayback) private var smoothPlayback = true
    @AppStorage(Pref.keepPhoneWithDesktop) private var keepPhoneWithDesktop = false
    @State private var confirmForget = false

    var body: some View {
        // Standard macOS settings tabs, each sized to its content so nothing needs scrolling.
        TabView {
            Tab("General", systemImage: "gearshape") { general }
            Tab("Video & Audio", systemImage: "play.rectangle") { videoAudio }
            Tab("Device", systemImage: "smartphone") { device }
            Tab("Shortcuts", systemImage: "keyboard") { shortcuts }
            Tab("About", systemImage: "info.circle") { AboutSettingsView() }
        }
        .scenePadding()
        .frame(width: 540)
    }

    var general: some View {
        Form {
            Section {
                Picker("Preferred connection", selection: $connection) {
                    Text("Wireless (Wi‑Fi)").tag(ConnectionPreference.wireless.rawValue)
                    Text("USB cable").tag(ConnectionPreference.usb.rawValue)
                }
                .onChange(of: connection) { _, _ in DeviceStore.shared.preferenceChanged() }
                Picker("Wi‑Fi quality", selection: $wirelessBitRate) {
                    Text("Data saver · 4 Mbps").tag(4)
                    Text("Balanced · 8 Mbps").tag(8)
                    Text("High · 12 Mbps").tag(12)
                    Text("Very high · 20 Mbps").tag(20)
                }
                LabeledContent("Remembered Wi‑Fi devices") {
                    Button("Forget All…") { confirmForget = true }
                        .disabled(WirelessManager.shared.known.isEmpty)
                }
            } header: {
                Text("Connection")
            } footer: {
                Text("With Wi‑Fi preferred, a phone you plug in is switched to Wi‑Fi automatically, and A2M reconnects to it whenever it's on the same network. If Wi‑Fi drops while mirroring, A2M continues over the cable when one is plugged in.")
            }
            .confirmationDialog("Forget all wireless devices?", isPresented: $confirmForget) {
                Button("Forget All", role: .destructive) { Task { await WirelessManager.shared.forgetAll() } }
            } message: {
                Text("A2M will disconnect them and stop reconnecting automatically. You can set them up again later.")
            }

            Section("Window") {
                Toggle("Keep mirror windows on top", isOn: $alwaysOnTop)
                    .onChange(of: alwaysOnTop) { _, on in MirrorManager.shared.setAllPinned(on) }
                Toggle(isOn: $keepPhoneWithDesktop) {
                    Text("Keep the phone window open with Samsung DeX or Desktop Mode")
                    Text("Off: the desktop takes the phone window's place, and the phone window comes back when you close the desktop.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(height: 420)
    }

    var videoAudio: some View {
        Form {
            Section {
                Picker("Resolution", selection: $maxSize) {
                    Text("Device native").tag(0)
                    Text("2560 px").tag(2560)
                    Text("1920 px (recommended)").tag(1920)
                    Text("1600 px").tag(1600)
                    Text("1280 px").tag(1280)
                    Text("1024 px").tag(1024)
                }
                Picker("Frame rate", selection: $maxFps) {
                    Text("Match device (smoothest)").tag(0)
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                    Text("90 fps").tag(90)
                    Text("120 fps").tag(120)
                }
                Picker("USB quality", selection: $bitRate) {
                    Text("Data saver · 4 Mbps").tag(4)
                    Text("Balanced · 8 Mbps").tag(8)
                    Text("High · 12 Mbps").tag(12)
                    Text("Very high · 20 Mbps").tag(20)
                    Text("Maximum · 32 Mbps").tag(32)
                }
                Picker("Codec", selection: $codec) {
                    Text("H.264 (most compatible)").tag("h264")
                    Text("H.265 (sharper, newer devices)").tag("h265")
                }
                Toggle("Smooth playback", isOn: $smoothPlayback)
            } header: {
                Text("Video")
            } footer: {
                Text("Smooth playback evens out Wi‑Fi stutter with a short delay that adjusts itself: next to none on a good connection, a little more when the Wi‑Fi hiccups. Turn it off for the lowest possible latency. Changes apply on the next connection.")
            }

            Section {
                Toggle("Play device audio on this Mac", isOn: $audio)
            } header: {
                Text("Audio")
            } footer: {
                Text("Requires Android 11 or later.")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(height: 470)
    }

    var device: some View {
        Form {
            Section {
                Toggle("Turn device screen off while mirroring", isOn: $screenOff)
                Toggle("Keep device awake while mirroring", isOn: $stayAwake)
                Toggle("Show taps on device screen", isOn: $showTouches)
                Toggle(isOn: $powerOffOnClose) {
                    Text("Lock device when closing the window")
                    Text("When its last window closes, or the connection is lost. Switching to Samsung DeX or Desktop Mode doesn't lock it.")
                }
            } header: {
                Text("While mirroring")
            } footer: {
                Text("With the screen off, the phone goes dark while you use it from the Mac, and A2M keeps it dark if it's woken. Its usual settings come back when mirroring ends. Clicking the mirror wakes a sleeping phone so you can unlock it from the Mac.")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(height: 345)
    }

    var shortcuts: some View {
        Form {
            Section {
                LabeledContent("Back", value: "Right-click · ⌘B")
                LabeledContent("Home · Recents", value: "⌘1 · ⌘2")
                LabeledContent("Notifications", value: "⌘N")
                LabeledContent("Volume", value: "⌘↑ · ⌘↓")
                LabeledContent("Rotate", value: "⌘R")
                LabeledContent("Screenshot", value: "⌘S")
                LabeledContent("Copy · Paste", value: "⌘C · ⌘V (synced clipboard)")
                LabeledContent("Disconnect", value: "⇧⌘D")
            } header: {
                Text("Shortcuts")
            } footer: {
                Text("Shortcuts work while a mirror window is in front. Other keys you type go straight to the device.")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(height: 400)
    }
}
