<p align="center">
  <img src="docs/images/icon.png" width="128" alt="A2M app icon">
</p>

<h1 align="center">A2M</h1>

<p align="center">
  Mirror and control your Android phone or tablet from your Mac, over Wi‑Fi or USB.<br>
  Like iPhone Mirroring, for Android. Free and open source.
</p>

<p align="center">
  <a href="../../releases/latest"><b>⬇︎ Download the latest release</b></a>
  &nbsp;·&nbsp; macOS 26+ &nbsp;·&nbsp; Apple Silicon &amp; Intel
</p>

<p align="center">
  <img src="docs/images/devices.png" width="800" alt="The A2M window listing a phone and a tablet">
</p>

<table align="center">
  <tr>
    <td align="center"><img src="docs/images/mirror-phone.png" height="420" alt="A phone mirrored in a Mac window"></td>
    <td align="center"><img src="docs/images/mirror-tablet.png" height="420" alt="A tablet mirrored in a Mac window"></td>
  </tr>
  <tr>
    <td align="center">Phone</td>
    <td align="center">Tablet</td>
  </tr>
</table>

<p align="center">
  <img src="docs/images/add-device.png" width="640" alt="Add Device: step-by-step setup with a QR code to pair over Wi‑Fi">
  <br><em>Adding a device: brand-specific steps and a QR code to pair over Wi‑Fi</em>
</p>

## About

A native macOS app (SwiftUI + AppKit) that mirrors and controls an Android phone or tablet, the way iPhone Mirroring does for iPhones.

## Features
- Low-latency, hardware-decoded video (H.264 or H.265 via VideoToolbox), up to 120 fps
- Device audio played on the Mac (Android 11+), in sync with the picture: both are timed from the phone's own timestamps. Over Wi‑Fi the picture waits for the sound when it needs to; over USB the picture stays real time
- Click to tap, drag to swipe, trackpad scroll and pinch-to-zoom, type on the Mac keyboard (accents and emoji included)
- Smooth scrolling over Wi‑Fi: trackpad swipes and mouse-wheel scrolling are replayed on the phone at the spacing you made them, so they don't stutter when Wi‑Fi delivers them in clumps, and each notch of a clicky mouse wheel glides instead of jumping
- Right-click = Back, middle-click = Home; menu shortcuts ⌘B / ⌘1 / ⌘2 / ⌘N / ⌘↑↓ / ⌘R / ⌘S / ⌘O
- Shared clipboard both ways; ⌘C/⌘X/⌘V work inside Android apps
- Drop APKs to install them; drop other files to save them to Downloads
- Screenshots (saved to the Desktop and copied to the clipboard), rotate, turn the device screen off while mirroring (whichever window mirrors it; a locked phone keeps its screen until it's unlocked by hand), keep the window on top
- Optionally lock the device when its last window closes or the connection is lost
- **Wireless by default, USB whenever you like** (Settings › Connection):
  - Pair over Wi‑Fi with a QR code (Android 11+), or just plug the phone in once — A2M switches it to Wi‑Fi automatically (Wireless debugging on Android 11+, adb-over-TCP on older phones)
  - Reliable pairing: A2M finds the phone with both macOS Bonjour and adb, fills in the pairing-code address for you, retries network hiccups, and explains failures in plain words. If macOS's Local Network privacy is blocking adb's background service (for example after updating A2M), A2M detects it and fixes it itself
  - Wireless debugging picks a new port every time it restarts; A2M finds the new one by itself (from the phone's announcement, or by looking for it directly on the phone's address when the network doesn't pass announcements on), so a saved phone reconnects without being set up again
  - A phone on both cable and Wi‑Fi appears once and uses your preferred link; pick the other from the ⋯ menu
  - Remembered phones reconnect over Wi‑Fi automatically; if Wi‑Fi drops mid-session, mirroring continues over the cable
  - Separate quality settings for Wi‑Fi and USB
- Foldables (Galaxy Z Fold/Flip, Pixel Fold, Oppo Find N, Honor Magic V…): the window reshapes live as you fold and unfold, and a title-bar picker (⌥⌘O / ⌥⌘I / ⌥⌘F) mirrors the outer screen, the inner screen, or follows the hinge. The choice is remembered per device; it's handed back to the hinge as soon as you physically fold or unfold the phone, when you stop mirroring, or on the next launch if A2M ever quits unexpectedly
- **Samsung DeX and Desktop Mode in their own window** (⌥⌘E, or the ⋯ menu), for phones and tablets: A2M creates a virtual screen on the device, sized for your Mac at 1:1, and mirrors it. Samsung phones and tablets on One UI 8+ run DeX there, in its tablet-style layout (Android allows DeX's multiple desktops only on a real monitor). Other Android 10+ devices get a second screen, which recent Android versions can show as a desktop through a developer setting that A2M switches on only with your OK and puts back afterwards (experimental). Older Galaxy devices are told where DeX runs instead (on the tablet's own screen, or with a monitor).
  - The desktop takes the phone window's place, and the phone window comes back when you close it, without locking the phone or asking for its passcode in between. To keep both open, turn on Settings › General › “Keep the phone window open with Samsung DeX or Desktop Mode”
  - A real mouse (your Mac's pointer, hover, right-click menus, middle and back/forward buttons, wheel and trackpad scrolling), the Mac keyboard and full screen
  - Closing it moves apps that are still open to the phone. While the phone is locked the desktop stays covered until it's unlocked
- Phones with more than one display (external monitor, DeX) get a Display picker
- Several devices at once, each in its own window; each window remembers its size and position
- Reconnects on its own when an unplugged or dropped device comes back; devices appear the moment they're plugged in
- Clipboard sync skips anything password managers mark as concealed

## Requirements
- macOS 26+ (Xcode 26+ to build)
- Nothing else: on first launch the **Setup Assistant** installs Google's official Android Platform Tools (adb) into `~/Library/Application Support/A2M`, after checking they're signed by Google. An existing adb from Homebrew or Android Studio is used when it's there.
- The assistant then connects the phone. Plug it in and A2M recognises the brand and model automatically (even before USB debugging is on) and shows exactly where to tap; with nothing plugged in it asks which phone you have, then shows that brand's steps for Wi‑Fi (QR pairing) or USB. Rerun it any time from **A2M › Setup Assistant…**

## Install
1. Download the latest `A2M-<version>.dmg` from the [Releases](../../releases) page, open it and drag **A2M** to **Applications**.
2. A2M is free and open source and isn't notarized by Apple, so the first time you open it macOS says it can't check it. Click **Done**. Then open **System Settings › Privacy & Security**, scroll down to the message about A2M and click **Open Anyway**, then confirm. You only need to do this once.

   Or, in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/A2M.app
   ```

## Build
```bash
brew install xcodegen   # only needed to regenerate the project
xcodegen generate
xcodebuild -project A2M.xcodeproj -scheme A2M -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build build
open build/Build/Products/Release/A2M.app
```
`A2M -mirror <serial>` opens a mirror window directly.

The Release build is universal (Apple Silicon + Intel) with Hardened Runtime enabled, ready for Developer ID signing and notarization.

### Making a release
```bash
scripts/package.sh
```
This builds A2M brand new from a pristine copy of the source, in a temporary folder, with no build output, old packages or editor files. Paths from your Mac are rewritten and debug symbols stripped, and the script refuses to package if your username or home folder appears anywhere in the app. It writes `dist/A2M-<version>.dmg` (drag-to-Applications disk image) and `dist/A2M-<version>.zip`, with their SHA-256 checksums. The app is ad-hoc signed, which needs no Apple Developer account. Set the version with `MARKETING_VERSION` in `project.yml`. Attach both files to a GitHub release, for example with the GitHub CLI:
```bash
gh release create v2.0 dist/A2M-2.0.dmg dist/A2M-2.0.zip --title "A2M 2.0" --generate-notes
```

`A2M/Resources/a2m-input.jar` is A2M's own touch helper, built from `Helper/src` with `Helper/build.sh` (needs a JDK, such as Android Studio's bundled one, plus the Android SDK's build-tools and a platform). Rebuild it only after changing the helper.

## How it works
A2M pushes the open-source [scrcpy](https://github.com/Genymobile/scrcpy) server (v5.0.1, Apache 2.0, in `A2M/Resources`) to the device and runs it over an `adb forward` tunnel. It then speaks scrcpy's wire protocol itself: it receives the video/audio streams and sends input as control messages. The scrcpy desktop client is not used.

Touches and mouse-wheel scrolling go through a small helper of A2M's own (`Helper/`), run on the device the same way. Each touch carries the time it was made on the Mac, and the helper replays it at that spacing, a small measured delay later. Over Wi‑Fi input can arrive in clumps, and this keeps scrolling smooth and flings at the gesture's real speed. If the helper can't start, input goes through scrcpy instead. The helper also keeps a safety net on the device: if the Mac goes away without saying goodbye (a dropped link, a crash), it puts back the settings A2M changed (screen timeout, Show taps, rotation, fold behaviour) by itself.

Sound and picture are played on one schedule from the device's own capture timestamps (`AVSync`). For diagnosing playback, A2M writes a short timing summary to the macOS log every couple of seconds while mirroring (numbers only):
```bash
log show --last 5m --predicate 'subsystem == "com.a2m.mirror" AND category == "playback"'
```

## License
A2M is released under the MIT License (see `LICENSE`). Bundled third-party components keep their own licenses: the scrcpy server (Apache License 2.0) and the Cookie font (SIL Open Font License 1.1). See `A2M/Resources/ThirdPartyNotices.txt`.
