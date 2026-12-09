<p align="center">
  <a href="https://nullhex-io.github.io/rawtty/">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="assets/rawtty-banner.svg">
      <source media="(prefers-color-scheme: light)" srcset="assets/rawtty-banner-light.svg">
      <img alt="rawtty — 120Hz native mobile terminal & coding-agent console" src="assets/rawtty-banner.svg" width="100%">
    </picture>
  </a>
</p>

<p align="center">
  <a href="https://nullhex-io.github.io/rawtty/"><img src="https://img.shields.io/badge/website-live-22c55e?style=flat-square" alt="Website"></a>
  <a href="https://github.com/nullhex-io/rawtty/actions/workflows/ci-ios.yml"><img src="https://github.com/nullhex-io/rawtty/actions/workflows/ci-ios.yml/badge.svg" alt="CI iOS"></a>
  <a href="https://github.com/nullhex-io/rawtty/actions/workflows/ci-android.yml"><img src="https://github.com/nullhex-io/rawtty/actions/workflows/ci-android.yml/badge.svg" alt="CI Android"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-38bdf8?style=flat-square" alt="Apache-2.0">
  <img src="https://img.shields.io/badge/platforms-iOS%20%7C%20Android-818cf8?style=flat-square" alt="iOS and Android">
</p>

**rawtty** is a dense, zero-chrome native mobile terminal and coding-agent console for `herdr-core`, built in **Flutter + Rust (`russh` + `libghostty-vt`) + Swift + Kotlin**. Designed from day one for foldables (iPhone Duo, Honor Magic V6) as well as standard phones and tablets, it lets you supervise, approve, and steer live Claude Code, Codex, and Antigravity sessions from anywhere at 120Hz.

---

## Highlights

| Area | What rawtty ships |
| --- | --- |
| **120Hz Native VT** | Rust `russh` multiplexed SSH transport, official `libghostty-vt` terminal state machine, 8ms frame coalescing, row-cached Impeller `TextPainter` rendering, Spacebar trackpad cursor drags, 1-tap Enter, floating D-pad/Enter overlay, and Hold `^C`. |
| **High-Space Chat View** | Instant **VT / Chat** toggle per agent session, zero-lag isolated composer (cursor blinks never stall typing), native scrollable table cards (Markdown, Unicode box, and wrapped CLI tables), collapsible tool chips, and clipboard/photo image upload via `terminal.put`. |
| **Foldable & Duo UX** | Resizable and collapsible split-pane sidebar, hinge clearance, pinned top session group, attention-first sorting (`Blocked` > `Working` > `Unread`), and an iPhone Duo thumb quick rail (`Hide/List`, `Next !`, `Last`, `Usage %`, `New +`). |
| **Live Notifications** | iOS Dynamic Island & Lock Screen Live Activity (`ActivityKit`) plus Android 16/17 Promoted Live Updates. Defaults to **Needs Input** with selectable `Needs Input`, `Input & Done`, `All Active`, and `Pinned Only` modes and Lock Screen privacy redaction. |
| **Zero-Knowledge E2E Push** | Host-side X25519 + XChaCha20-Poly1305 encryption (`rawtty-crypto`) through a content-blind relay, decrypted strictly on-device inside a pure-Swift NSE (<5 MB, zero Flutter/Rust linkage) and Android Keystore FCM service. |
| **Personalization & Quotas** | 6 bundled OFL monospace fonts (`JetBrains Mono`, `Fira Code`, `IBM Plex Mono`, `Inconsolata`, `Space Mono`, System Mono), 9 themes, gradient and custom photo backdrops, and live multi-provider AI quota tracking (`rawtty usage --publish`). |

---

## Architecture

```text
┌──────────────────────────────────────────────────────────┐
│  iOS / Android App (Flutter + Impeller)                  │
│  ├─ Row-cached 120Hz VT Canvas & Native Chat View        │
│  ├─ Rust rawtty-core (FFI via flutter_rust_bridge)       │
│  │   ├─ russh multiplexed SSH (Ed25519, host-key pinned) │
│  │   └─ libghostty-vt native C/Zig VT emulator           │
│  ├─ ActivityKit Live Activity / Android Promoted Update  │
│  └─ Isolated Push Decryptor (Pure-Swift NSE / Keystore)  │
└───────────────────────────┬──────────────────────────────┘
                            │ SSH (LAN / Tailscale)
                            ▼
┌──────────────────────────────────────────────────────────┐
│  Developer Host (Linux / macOS)                          │
│  ├─ herdr-core (session mux + Spaces + terminal.put)     │
│  ├─ rawtty pair / devices / revoke / doctor              │
│  ├─ rawtty-notify (systemd user unit -> blind E2E push)  │
│  └─ rawtty usage --publish (live AI quota snapshots)     │
└──────────────────────────────────────────────────────────┘
```

---

## Quick Start

### 1. Build and install the host CLI (`rawtty` + `rawtty-gate`)

```bash
cd rust
cargo build --release -p rawtty-cli
install -m 755 target/release/rawtty target/release/rawtty-gate ~/.local/bin/
```

### 2. Pair your phone via compact QR code

```bash
rawtty pair
```

Scan the half-block QR code directly from **rawtty** on iOS or Android. Pairing exchanges a short-lived bootstrap key over SSH, enrolls a permanent device-bound Ed25519 key (tagged in `~/.ssh/authorized_keys` with forced-command gating via `rawtty-gate`), verifies the 6-digit SAS code, and pins your host's SSH fingerprint.

### 3. Enable background E2E push alerts & live AI quota sync

```bash
# Install and start the systemd user watcher for blocked/done alerts
rawtty notify --install-systemd

# Publish live AI provider usage snapshots to connected mobile clients
rawtty usage --publish

# Inspect enrolled devices, revoke a device, or check host health
rawtty devices
rawtty revoke <device_id>
rawtty doctor
```

---

## Building the Mobile App

### Prerequisites

- Rust stable + `cargo-ndk` (Android) / `aarch64-apple-ios` target (iOS)
- Flutter `3.50.2`
- Zig (pinned version handled automatically by `scripts/build-libghostty-vt.sh`)
- Android SDK + NDK `27.2.12479018` (for Android builds) or Xcode 27+ (for iOS builds)

### Android (arm64-v8a, 16 KB page-size compliant)

```bash
./scripts/build-libghostty-vt.sh android
cd rust
RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384" \
  cargo ndk -t arm64-v8a -P 26 -o ../app/android/app/src/main/jniLibs \
  build -p rawtty-core --release
cd ..
./scripts/check-elf-16k.sh app/android/app/src/main/jniLibs/arm64-v8a/librawtty_core.so

cd app
flutter pub get
flutter analyze && flutter test
flutter build apk --release --target-platform android-arm64
```

### iOS (Runner + Pure-Swift NSE + ActivityKit WidgetExtension)

```bash
./scripts/build-libghostty-vt.sh ios
cd rust && cargo build -p rawtty-core --release --target aarch64-apple-ios && cd ..
cd app && flutter pub get && flutter analyze && flutter test
ruby ios/scripts/wire_nse.rb
```

Full signed archive, NSE isolation (`otool -L`, <5 MB binary gate), FRB FFI symbol export verification, and TestFlight upload are automated in [`.github/workflows/ci-ios.yml`](.github/workflows/ci-ios.yml).

### Run All Verification Suites

```bash
# Rust workspace (rawtty-core, rawtty-cli, rawtty-crypto, rawtty-gate)
(cd rust && cargo test --workspace)

# Flutter analyzer & widget/unit suite
(cd app && flutter analyze && flutter test)

# Android Kotlin unit tests (including push-v1 crypto vectors)
(cd app/android && ./gradlew :app:testDebugUnitTest --no-daemon)

# Pure-Swift push-v1 crypto package (macOS)
(cd app/ios/RawttyPushCrypto && swift test)
```

---

## Repository Layout

```text
├── app/                     # Flutter mobile client + native iOS (Swift) & Android (Kotlin)
│   ├── lib/                 # 120Hz VT canvas, Chat view, Duo/foldable shell, Settings, Live Activity
│   ├── ios/                 # Runner, RawttyPushCrypto, NotificationServiceExtension, RawttyLiveActivityExtension
│   └── android/             # Keystore vault, FCM decryptor, Android 16/17 Promoted Live Updates
├── rust/
│   ├── rawtty-core/         # russh mux client + libghostty-vt FFI bridge
│   ├── rawtty-cli/          # Host CLI: pair, devices, revoke, notify, usage, doctor, rawtty-gate
│   └── rawtty-crypto/       # Shared X25519 + XChaCha20-Poly1305 push-v1 crypto & pairing SAS
├── crypto/                  # Cross-language test vectors (push-v1.json)
├── relay-spike/             # Content-blind Cloudflare Worker push relay
├── site/                    # Product landing page (GitHub Pages)
├── assets/                  # Vector logos & banners
├── docs/                    # Device setup guides (e.g. Honor MagicOS push)
└── scripts/                 # libghostty-vt builder & 16 KB ELF alignment checks
```

---

## License

Licensed under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0). Built by **nullhex**.
