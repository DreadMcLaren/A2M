import AppKit
import SwiftUI

/// Settings › About: what A2M is, a way to support it, and open-source credits.
struct AboutSettingsView: View {
    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("A2M")
                            .font(.title2.weight(.semibold))
                        Text("Version \(Self.version)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("Mirror and control your Android phone or tablet from your Mac.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                VStack(spacing: 12) {
                    Text("A2M is free. If it's useful to you, a coffee helps keep it going.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    BuyMeACoffeeButton()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            } header: {
                Text("Support A2M")
            }

            Section {
                Text("A2M uses the open-source scrcpy server (Apache License 2.0) by Genymobile to capture the device screen, and the Cookie typeface by Ania Kruk (SIL Open Font License).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let notices = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt") {
                    Button("Third-Party Notices…") { NSWorkspace.shared.open(notices) }
                        .buttonStyle(.link)
                        .font(.footnote)
                }
            } header: {
                Text("Acknowledgements")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(height: 450) // room for every row plus headroom, since this tab doesn't scroll
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }
}

/// The "Buy me a coffee" button, drawn natively in Buy Me a Coffee's style (yellow, black outline,
/// white cup). Opens the support page in the browser.
struct BuyMeACoffeeButton: View {
    static let url = URL(string: "https://www.buymeacoffee.com/dreadmclaren")!

    @Environment(\.openURL) private var openURL
    @State private var hovering = false

    var body: some View {
        Button {
            openURL(Self.url)
        } label: {
            HStack(spacing: 8) {
                ZStack { // white cup with a black outline
                    Image(systemName: "cup.and.saucer.fill").foregroundStyle(.white)
                    Image(systemName: "cup.and.saucer").foregroundStyle(.black)
                }
                .font(.system(size: 17, weight: .medium))
                Text("Buy me a coffee")
                    .font(Self.labelFont)
                    .foregroundStyle(.black)
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.yellow))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.black, lineWidth: 1))
            .shadow(color: .black.opacity(hovering ? 0.25 : 0.12), radius: hovering ? 5 : 2, y: hovering ? 3 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(CoffeePressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help("Opens buymeacoffee.com/dreadmclaren in your browser")
        .accessibilityLabel("Buy me a coffee")
        .accessibilityHint("Opens the Buy Me a Coffee page in your browser")
    }

    private static let yellow = Color(red: 1, green: 0xDD / 255.0, blue: 0) // #FFDD00

    /// Buy Me a Coffee's Cookie typeface (bundled, SIL Open Font License), or the closest built-in
    /// script if it ever can't be loaded.
    private static var labelFont: Font {
        if cookieAvailable { return .custom("Cookie-Regular", size: 27) }
        return .custom("Snell Roundhand", size: 22).weight(.bold)
    }

    /// Registers the bundled Cookie font for this app only (once), and reports whether it's usable.
    private static let cookieAvailable: Bool = {
        if NSFont(name: "Cookie-Regular", size: 12) != nil { return true }
        guard let url = Bundle.main.url(forResource: "Cookie-Regular", withExtension: "ttf") else { return false }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        return NSFont(name: "Cookie-Regular", size: 12) != nil
    }()
}

private struct CoffeePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
