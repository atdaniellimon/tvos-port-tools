<div align="center">

# tvOS Port Tools

**Turn your Apple TV into a full-fledged gaming console.**  
Convert decrypted **iOS** (`.ipa` / `.app`), **ARM macOS**, and **ARM Steam macOS** apps & games to run natively on **tvOS** with full controller, Metal, Audio, and Keychain compatibility.

[![Platform](https://img.shields.io/badge/platform-tvOS%2013%2B-black?style=for-the-badge&logo=apple)](#)
[![Architecture](https://img.shields.io/badge/arch-arm64-blue?style=for-the-badge)](#)
[![Mode](https://img.shields.io/badge/mode-Jailbreak%20%26%20Jailbreakless-purple?style=for-the-badge)](#)

</div>

---

## Showcase

<table>
  <tr>
    <td align="center" width="50%">
      <img src="screenshots/roblox.jpg" alt="Roblox running on Apple TV" width="100%"/><br/>
      <b>Roblox (iOS → tvOS)</b><br/>
      <sub>1080p native UI scaling, Quick Login, GameController & Keychain shims</sub>
    </td>
    <td align="center" width="50%">
      <video src="https://github.com/atdaniellimon/tvos-port-tools/raw/main/screenshots/jsab.mp4" controls width="100%"></video><br/>
      <b>Just Shapes &amp; Beats (ARM Steam macOS → tvOS)</b><br/>
      <sub>Native <code>Rewired_OSX</code> IOKit HID multiplayer, Casual Mode, AirPlay audio &amp; persistent saves</sub><br/><br/>
      <b>Minecraft (iOS → tvOS)</b><br/>
      <sub>Full 3D Metal rendering &amp; controller support</sub><br/><br/>
      <b>Geometry Dash (iOS → tvOS)</b><br/>
      <sub>60fps native gameplay on Apple TV</sub>
    </td>
  </tr>
</table>

---

## Features

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>Interactive TUI &amp; CLI</h3>
      <ul>
        <li><b><code>tui.py</code></b>: Zero-dependency <code>curses</code> TUI for iOS, ARM macOS, and ARM Steam macOS porting + one-click SSH deploy.</li>
        <li><b><code>tvospt.py</code></b>: Scriptable CLI for automated Mach-O patching and shim bundling.</li>
        <li><b>Jailbreak &amp; Jailbreakless</b>: Rootful/Rootless persistent saves (<code>/var/mobile/Documents/...</code>) or sideloadable <code>.ipa</code> output.</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>Compatibility Shims (<code>shims/</code>)</h3>
      <ul>
        <li><b><code>CoreFoundationCompat</code></b>: Keychain fallback (<code>SecItem*</code>), tvOS keyboard &amp; tap-gated <code>becomeFirstResponder</code>, <code>CoreHaptics</code> → <code>GCController.haptics</code>, <code>ASWebAuthenticationSession</code>, and <code>UIPressTypeMenu</code> handling.</li>
        <li><b><code>UIKitCompat</code></b>: <code>UIHoverGestureRecognizer</code>, <code>UINavigationBar</code> appearance no-ops, <code>ASAuthorizationController</code>, <code>NSUndefinedKeyException</code> guard, and <code>1280x720 → 1920x1080 (1.5x)</code> UI scaling.</li>
        <li><b>iOS-Only Stubs</b>: <code>CallKit</code>, <code>CoreTelephonyCompat</code>, <code>PushKitCompat</code>, <code>PhotosUICompat</code>, <code>MetricKit</code>, <code>MessageUI</code>, <code>WidgetKit</code>, <code>PDFKit</code>, <code>SafariServices</code>, <code>QuickLook</code>, <code>libswiftCallKit.dylib</code>, <code>libswiftPhotosUI.dylib</code>, and more.</li>
      </ul>
    </td>
  </tr>
</table>

---

## Quick Start

### Requirements
- **macOS** with Xcode Command Line Tools (`clang`, `install_name_tool`, `otool`, `lipo`)
- **tvOS SDK** (via Xcode or `TVOS_SDK` environment variable)
- **Apple TV** (Jailbroken with SSH, `ldid`, `uicache` — or sideload `.ipa` in Jailbreakless mode)

### Launch the TUI
```bash
python3 tui.py
```

### CLI Usage
```bash
# Convert an iOS IPA (Jailbreakless .ipa)
python3 tvospt.py /path/to/App.ipa -o ./out/App.ipa

# Convert an ARM Steam macOS game (Jailbreak with persistent saves)
python3 tvospt.py /path/to/Game.app -o ./out/Game.app --steam-compat --steam-save-dir /var/mobile/Documents/GameSaves
```
