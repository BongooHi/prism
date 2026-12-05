<p align="center">
  <img src="docs/icon.png" width="96" alt="Prism">
</p>

<h1 align="center">Prism</h1>

<p align="center">Apple Music–inspired Liquid Glass for Spotify on iOS.</p>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-26%2B%20%7C%2016.1%2B-000000?style=for-the-badge&logo=ios&logoColor=white" alt="iOS 26+ | 16.1+">
  <img src="https://img.shields.io/badge/Spotify-9.1.86-1ED760?style=for-the-badge&logo=spotify&logoColor=white" alt="Spotify 9.1.86">
  <img src="https://img.shields.io/badge/Objective--C-3A95E3?style=for-the-badge&logo=apple&logoColor=white" alt="Objective-C">
  <img src="https://img.shields.io/badge/GitHub_Actions-2671E5?style=for-the-badge&logo=githubactions&logoColor=white" alt="GitHub Actions">
  <img src="https://img.shields.io/badge/License-GPL_v3-blue?style=for-the-badge" alt="GPL-3.0">
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#build-it">Build it</a> ·
  <a href="#signing">Signing</a> ·
  <a href="docs/tweaks.md">Hack on it</a> ·
  <a href="#credits--license">Credits &amp; License</a>
</p>

**Prism** is an independent, open-source GPL-3.0 evolution of [spoti.pw](https://github.com/skopevoj/spoti.pw) (based on v0.21.1) — a no-jailbreak Theos tweak that rebuilds Spotify for iOS with Apple's Liquid Glass design language, injected into your own decrypted IPA and signed with your own certificate.

Built and tested on **Spotify 9.1.86** — use that version's decrypted IPA. Because the tweak hooks Spotify's internal classes, other Spotify versions may fail or misbehave.

| Capability | Minimum iOS |
|---|---|
| **Liquid Glass Redesign** | **iOS 26+** |
| **Live Activity & Dynamic Island** | **iOS 17+** |
| **Legacy Native Look & Shared Features** | **iOS 16.1+** |

The Liquid Glass redesign relies on system `UIGlassEffect` (iOS 26+). Below iOS 26, the **Redesigned UI** master switch is automatically gated and Prism runs in Legacy Native mode with all shared enhancements active. You can revert to stock/legacy Spotify UI at any time from **Prism Settings → Appearance** without losing any saved settings.

---

## Features

- **Apple Music–Inspired Liquid Glass UI** — Floating glass tab bar, search bar, now playing bar, full-bleed dissolving album/playlist/artist headers with a unified pinned `⋯` control, decluttered Home/Search/Library, OLED pitch-black canvas, and custom accent color.
- **Continue Playing Queue & Live Activity** — Lock Screen and Dynamic Island Live Activity featuring live synced lyrics, a tappable **Continue Playing / Up Next** queue, full playback controls (shuffle, repeat, skip), and an integrated sleep timer.
- **Spicy Lyrics Renderer & Dual-Mode Sing** — Fluid 120 Hz word-by-word karaoke renderer with instrumental break breathing dots, **Dual-Mode Sing** duet voice alignment (leading/trailing sides + backing vocals), inline pronunciation & translation toggles, Genius line meanings, and a prioritized multi-source fallback chain (**BiniLyrics**, **Musixmatch**, **Unison**, **NetEase**, **LRCLIB**).
- **Multi-Band Music Haptics & Native Audio Effects** — Real-time Core Haptics drum & bass analyzer (`Everything`, `Beat`, `Bass` modes + adjustable strength), UIKit Control Haptics, Speed & Pitch controls, and a native DSP audio engine (EQ, Crossfeed, Reverb, Dynamics, Convolver, DDC, Liveprog).
- **Battery & Thermal Guardrails** — Every `CADisplayLink`, `NSTimer`, `dispatch_source` timer, and fluid animation strictly pauses on `UIApplicationDidEnterBackgroundNotification` or when Now Playing / Lyrics sheets dismiss. Includes **Auto Low-Power Throttle** (reacts to iOS Low Power Mode, thermal state, or a configurable battery percentage slider) and two-tier **`NSCache` + `Library/Caches`** caching so repeat lyrics/artwork views make zero redundant network calls.
- **5 Layered Liquid Glass App Icons** — Keeps the stock Spotify icon by default on install, with **Prism Classic**, **Glass Disc**, **Waveform**, **Clear Minimal**, and **OLED Stealth** registered in `CFBundleAlternateIcons` and switchable live from **Prism Settings → Appearance → App Icon**.
- **Full Backup Exporter & Cross-Tweak Importer** — Export a single portable `prism-backup.json` containing all normalized preferences plus local directory hooks (listening stats DB, custom lyrics in `Documents/Lyrics/`, artist header overrides). Import `.json` or `.plist` backups from **Prism**, **spoti.pw**, **Chroma**, **Taurus**, or **PwEevee** with safe legacy key mapping and type validation.

---

## Build it

No Spotify IPA is distributed. Supply your own decrypted **Spotify 9.1.86** IPA to produce an unsigned `Prism-<version>.ipa` ready for SideStore, Feather, TrollStore, or any certificate signer. Each [GitHub Release](https://github.com/BongooHi/prism/releases) also attaches the compiled `.deb`.

### Build with GitHub Actions

Fork this repo, enable Actions, and run **Build Prism IPA from your own Spotify IPA**. Provide a direct link to your decrypted Spotify 9.1.86 `.ipa` — the URL is masked in logs and the built `Prism.ipa` is returned as a workflow artifact.

### Build on a Mac

Requires Theos in `~/theos` and Xcode with an iPhoneOS 26+ SDK (`xcode-select` it). An SDK in `~/theos/sdks` alone also builds (without the Live Activity extension). Install dependencies:

```bash
brew install make ldid dpkg zsign ideviceinstaller libimobiledevice
uv tool install --with pillow "cyan @ git+https://github.com/asdfzxcvbn/pyzule-rw"
```

Place your decrypted Spotify 9.1.86 `.ipa` in `ipa/`, then run:

```bash
make release    # out/Prism-<version>.ipa, unsigned and ready to sign
make install    # signed with .signing.env and installed over USB
```

`make install` reads `SIGN_P12`, `SIGN_PROFILE`, and `SIGN_P12_PASSWORD` from `.signing.env` (copy `.signing.env.example` to configure). The first build extracts Spotify's remote-config flag table automatically (`make flags` regenerates it).

---

## Signing

Sign with a bundle ID matching your provisioning profile's App ID. If they differ, the app will still run, but tapping the Lock Screen now playing card won't open Spotify (Prism detects this automatically and shows the exact App ID to use). In Feather, copy the App ID into **Identifier** and keep **PPQ protection** off; AltStore, SideStore, and Sideloadly handle this automatically.

---

## Credits & License

**Prism** is licensed under the **GNU General Public License v3.0** ([LICENSE](LICENSE)).

- **Upstream Origin**: Prism is an independent GPL-3.0 evolution of [**spoti.pw**](https://github.com/skopevoj/spoti.pw), originally created by **Vojtěch Škopek**. Full GPL-3.0 copyright and upstream attribution are preserved in [LICENSE](LICENSE) and in-app under **Prism Settings → About Prism → Licenses**.
- **Tooling & Libraries**: Built with [Theos](https://theos.dev), injected via [cyan](https://github.com/asdfzxcvbn/pyzule-rw), inspected with [FLEX](https://github.com/FLEXTool/FLEX) (AutoFLEX in `vendor/`), audio DSP built on [libbs2b](https://github.com/alexmarsev/libbs2b) (MIT) and Cockos [WDL EEL2](https://github.com/justinfrankel/WDL) (zlib), and lyrics interception inspired by [EeveeSpotify Reincarnated](https://github.com/SideloadLabs/EeveeSpotifyReincarnated).

Not affiliated with Spotify or Apple.
