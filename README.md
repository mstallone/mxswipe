# MXSwipe

Trackpad-style Spaces and Mission Control gestures for the Sense Panel on the Logitech MX Master 4.

## What macOS doesn't do

On a trackpad, switching Spaces or opening Mission Control is continuous: the desktop moves with your
fingers, reverses when they do, and commits or springs back when you let go. macOS drives that
animation only from Apple's multi-touch devices. There is no public API for anything else, so mouse
gestures, including the MX Master 4's Sense Panel, can only trigger the equivalent keyboard shortcut,
and the desktop jumps.

## What MXSwipe does

- It reads the Sense Panel directly over Logitech's HID++ protocol and posts the same DockSwipe
  events a trackpad produces, so the desktop follows your thumb through pauses and reversals.
  Logi Options+ isn't needed, and the panel keeps working in password fields and anywhere else
  Secure Input is on.
- A tap on the panel opens Mission Control.
- The horizontal thumb wheel sends the same phased, pixel-precise scroll events as a two-finger
  trackpad swipe, following your natural scrolling setting. Documents scroll sideways and Safari
  swipes between pages, without momentum after you let go. The main wheel is unchanged.
- The menu-bar icon dims when no mouse or paired Mac is active, and the menu shows your mouse and
  its battery. If [Carbon](https://github.com/mstallone/carbon) is also running, the two share one
  icon and menu through [MenuHub](https://github.com/mstallone/menuhub).

| Sense Panel | Action |
|---|---|
| Tap | Mission Control |
| Hold and drag up | Mission Control |
| Hold and drag down | Close Mission Control (when open) |
| Hold and drag left | Next Space |
| Hold and drag right | Previous Space |

As on a trackpad, dragging left brings in the next Space. Small movement from pressing the panel is
ignored, and each drag locks to one axis. Dragging down on the desktop does nothing (it won't open
App Exposé).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/menu-dark.png">
    <img src="assets/menu-light.png" alt="MXSwipe menu with mouse battery, gesture controls, Universal Control, login, and update options" width="440">
  </picture>
</p>

Turning gestures off or quitting hands the panel and thumb wheel back to the mouse. MXSwipe turns
off the panel's haptic click; it comes back the next time the mouse sleeps.

### Using two Macs with Universal Control

Enable Universal Control and turn on MXSwipe gestures on both Macs. Allow Accessibility and Local
Network access when prompted.

1. On the Mac that will receive gestures, choose **Universal Control › Receive Mouse Gestures…** in MXSwipe's menu, then click **Copy Pairing Code**.
2. On the Mac with the Logitech receiver, choose **Universal Control › Send Mouse Gestures…**, enter the code, and click **Pair**.
3. When the submenu shows **Paired Mac connected**, move the pointer onto the receiving Mac and tap or swipe the panel. Gestures work as soon as the pointer crosses, before you click.

MXSwipe saves the pairing code in Keychain and finds the paired Mac over Bonjour. When a press begins
with the pointer on another device, the paired Mac handles the entire gesture, even if you move the
pointer back or if the pointer is on a third Universal Control device. If the paired Mac is offline,
MXSwipe ignores that press. If the receiving Mac has its own MX Master, the first panel pressed
controls the Dock until release. The horizontal thumb wheel scrolls at the pointer on the Mac you're
controlling, using that Mac's natural scrolling setting.

### Permission

Posting gestures and shortcuts needs Accessibility permission. MXSwipe asks on first launch and starts
as soon as the switch is on. If the switch is on but the menu still asks, the stored entry no longer
matches the app's signature: open the menu, hold Option, and choose **Reset Accessibility Permission**.

### Private calls

- DockSwipe is the private event the Dock reads from a trackpad: a pair of CGEvents with private
  fields on macOS 26, and a CGEvent wrapping a private IOKit `HIDEvent` (resolved at runtime) on
  macOS 27, based on [Mac Mouse Fix](https://github.com/noah-nuebling/mac-mouse-fix)
  ([license](https://github.com/noah-nuebling/mac-mouse-fix/blob/master/License)). Because Apple
  changes the layout across major macOS versions, MXSwipe caps private DockSwipe calls to versions
  it has been tested on and falls back to the Control-arrow shortcuts from **Keyboard Shortcuts ›
  Mission Control** on anything newer or if the private API is missing.
- Taps and the fallback send Control-arrow with `AXUIElementPostKeyboardEvent`, since system
  shortcuts ignore normal app key events. MXSwipe checks the Dock's Accessibility tree to see if
  Mission Control is open.
- Opening Mission Control pulls full-screen displays back to their desktop, and clicking a window on
  another display leaves them there. When you open Mission Control from the panel, MXSwipe restores
  any other full-screen displays with SkyLight's `SLSManagedDisplaySetCurrentSpace`. Opening Mission
  Control any other way keeps macOS's default behavior.

## Install

Download `MXSwipe-<version>-macOS.zip` from the [latest release](https://github.com/mstallone/mxswipe/releases/latest),
unzip, and move MXSwipe.app to /Applications. It is a universal binary, signed with Developer ID,
notarized, and requires macOS 26 or later (tested on 26.5.2 and 27.0). The Mac with the MX Master 4
needs a Logi Bolt receiver. MXSwipe updates itself through [Sparkle](https://sparkle-project.org).

## Building

`./build.sh` builds with SwiftPM, signs with an Apple Development identity so the Accessibility grant
survives rebuilds, installs to /Applications, and launches. It refuses to overwrite a release build
unless you pass `--replace`. `swift test` runs the tests. The hardware probe reads a connected
MX Master 4 without changing it, and is opt-in:

    MXMASTER_RUN_HARDWARE_PROBE=1 swift test --filter SecureInputHardwareProbeTests

The relay probe connects a sender and receiver on one Mac over Bonjour and checks cancellation on disconnect.

    MXSWIPE_RUN_RELAY_PROBE=1 swift test --filter testPeerDisconnectCancelsTheReceivedSwipe

    Sources/MXSwipe/main.swift              app lifecycle, menu section, permission, reconnecting
    Sources/MXSwipe/Session.swift           HID++ session: discovery, configuration, wake recovery
    Sources/MXSwipe/HIDPP.swift             HID++ reports, feature IDs, battery readings
    Sources/MXSwipe/HIDDevice.swift         IOKit access to the receiver's HID++ interface
    Sources/MXSwipe/GestureRecognizer.swift panel motion to one continuous gesture
    Sources/MXSwipe/PanelInput.swift        panel samples, press routing, and gesture output
    Sources/MXSwipe/GesturePairing.swift    saved pairing and TLS configuration
    Sources/MXSwipe/GestureRelay.swift      Bonjour discovery and authenticated panel and wheel transport
    Sources/MXSwipe/DockSwipe.swift         gestures to Dock swipes, shortcut fallback
    Sources/MXSwipe/FullScreenSpaces.swift  keeps full-screen Spaces through a Mission Control click
    Sources/MXSwipe/ThumbWheel.swift        thumb wheel to trackpad-style scrolling
    Sources/SystemEvents/                   Dock events and Accessibility key presses
    Resources/Info.plist                    bundle template; the version is stamped at build time
    Tools/make-icon.swift                   renders AppIcon.icns
    Tools/make-readme-assets.swift          renders the menu images in this README, laid out by MenuHub
    Scripts/build-app.sh                    stages MXSwipe.app from a built binary
    Scripts/sign.sh                         signs the app and Sparkle inside out
    Scripts/build-release.sh                CI: universal build, Developer ID, notarize, staple, zip
    Scripts/generate-appcast.sh             CI: signed Sparkle appcast for the release
    Scripts/SecureInputGestureTest.applescript  manual check of the panel in a password field

## Releasing

The tag is the version. Pushing `vMAJOR.MINOR.PATCH` runs the Release workflow: tests, universal build,
Developer ID signature with hardened runtime and timestamp, notarization, stapling, Gatekeeper check,
then a GitHub Release with the zip, its SHA-256, and a signed Sparkle `appcast.xml`.

    git tag v0.3.0 && git push origin v0.3.0

| Secret | Contents |
|---|---|
| `DEVELOPER_ID_CERTIFICATE_BASE64` | base64 of the Developer ID Application `.p12` |
| `DEVELOPER_ID_CERTIFICATE_PASSWORD` | its export password |
| `APPLE_NOTARY_PRIVATE_KEY_BASE64` | base64 of the App Store Connect API key (`.p8`) |
| `APPLE_NOTARY_KEY_ID` | that key's ID |
| `APPLE_NOTARY_ISSUER_ID` | the App Store Connect issuer ID |
| `SPARKLE_ED_PRIVATE_KEY` | the EdDSA key from Sparkle's `generate_keys` |

The public half of the Sparkle key is `SUPublicEDKey` in `Resources/Info.plist`. Installed copies accept
only updates signed with that key and the same Developer ID team, so keep a backup of both.

MXSwipe is an independent project, not affiliated with Apple or Logitech.

## License

MIT. See [LICENSE](LICENSE).
