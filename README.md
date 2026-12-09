<p align="center">
  <a href="https://nullhex-io.github.io/rawtty/">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="assets/rawtty-banner.svg">
      <source media="(prefers-color-scheme: light)" srcset="assets/rawtty-banner-light.svg">
      <img alt="rawtty - mobile SSH terminal and herdr-core client" src="assets/rawtty-banner.svg" width="100%">
    </picture>
  </a>
</p>

<p align="center">
  <a href="https://github.com/nullhex-io/rawtty/actions/workflows/ci-ios.yml"><img src="https://github.com/nullhex-io/rawtty/actions/workflows/ci-ios.yml/badge.svg" alt="CI iOS"></a>
  <a href="https://github.com/nullhex-io/rawtty/actions/workflows/ci-android.yml"><img src="https://github.com/nullhex-io/rawtty/actions/workflows/ci-android.yml/badge.svg" alt="CI Android"></a>
  <a href="https://nullhex-io.github.io/rawtty/"><img src="https://img.shields.io/badge/docs-pages-30363d?style=flat-square" alt="Documentation"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-30363d?style=flat-square" alt="Apache-2.0">
</p>

`rawtty` is a native iOS and Android SSH terminal client for `herdr-core`. It embeds `russh` and `libghostty-vt` via Rust FFI (`flutter_rust_bridge`) to drive a row-cached Impeller VT viewport alongside a structured Chat transcript view for CLI coding agents (Claude Code, Codex, Antigravity).

## Architecture

One persistent SSH connection per active host multiplexes framed `herdr-core connect` channels (`9`-byte little-endian header: `u32 channel`, `u8 kind`, `u32 len`).

```text
Mobile Client (iOS / Android)                        Host (Linux / macOS)
--------------------------------------------------   -----------------------------------------
Flutter / Impeller UI                                sshd -> rawtty-gate -> herdr-core connect
  ├─ Raw VT Canvas (TerminalRowRenderCache, 8ms)     ├─ Ch 0 : JSON-RPC 2.0 (attach, send, put)
  ├─ Chat View (parser, tables, SelectionArea)       ├─ Ch E : events.subscribe (authoritative)
  ├─ ActivityKit / Android Promoted Live Updates     └─ Ch N : PTY data, CREDIT, RESIZE, FOCUS
  └─ Rust rawtty-core (FRB FFI)
       ├─ russh (Ed25519 + SHA-256 host-key pin)     rawtty-notify (systemd user unit)
       └─ libghostty-vt (C/Zig VT state machine)       └─ push-v1 AEAD -> blind relay -> APNs/FCM
                                                     rawtty usage --publish
Pure-Swift NSE (<5 MB) / Android Keystore FCM          └─ writes multi-provider quota snapshot
  └─ X25519 + XChaCha20-Poly1305 decryption
```

### Channel & State Invariants

- **Prioritized frame writer:** `CREDIT`, `CLOSE`, and `terminal.interrupt` jump ahead of keystrokes and normal RPCs.
- **Epoch-gated input:** Each `terminal.attach` allocates a fresh `VtEngine` with a monotonic `attach_gen`. Input and resize commands pass through `AttachInputGate(conn_epoch, attach_gen, terminal_id)` so buffered keystrokes never replay after reconnect or session switch.
- **Scrollback & mouse forwarding:** `terminal.attach` requests `history: 2000` lines for main-screen sessions into `libghostty-vt`'s 2 MiB scrollback buffer. When a TUI enables DEC mouse tracking (`?1000h`/`?1002h`/`?1003h` with `?1006h` SGR or X10) or alternate screen (`?1049h`), vertical scroll gestures and inertial flings emit SGR wheel events (`\x1b[<64;cx;cyM` / `\x1b[<65;cx;cyM`) or cursor keys directly to the PTY.
- **Render isolation:** VT snapshots coalesce at 8 ms and cache shaped `TextPainter` runs per dirty row version. Chat View subscribes only to `contentVersion` (ignoring cursor-only ticks) and isolates its `TextField` composer from feed rebuilds.

## Terminal, Chat & Input Spec

| Subsystem | Behavior |
| --- | --- |
| **VT emulation** | Official `libghostty-vt` static library (`?2004h` bracketed paste, `?2026h` synchronized output, `?1049h` alt screen, `?1000`/`?1002`/`?1003`/`?1006` mouse modes, wide CJK/emoji cells, OSC title + program status). |
| **Scrolling** | Primary-screen local scrollback (`history: 2000`) + SGR wheel / alt-screen forwarding + `FrictionSimulation` inertial fling with 0 ms tap-to-stop on pointer down. |
| **Touch selection & copy** | Raw VT: long-press selects contiguous token with draggable handles and `Copy / Line / Screen` toolbar. Chat View: native `SelectionArea` plus single-tap copy buttons on code blocks and tables. |
| **Hyperlinks** | Strict `http://` and `https://` detection (balanced parentheses, trailing punctuation stripped). Highlighted with accent underlines in Raw VT and clickable Markdown/bare spans in Chat View; opened via native `UIApplication.open` / `Intent.ACTION_VIEW`. |
| **Keyboard & IME** | Zero-width sentinel `TextInputClient`, sticky `Ctrl`, hardware keyboard passthrough, iOS Spacebar floating-cursor trackpad, floating draggable D-pad + Enter overlay, Hold `^C` interrupt, configurable autocorrect (`off`, `chat`, `all`; default `chat`). |
| **Image upload** | Native clipboard image read (`UIPasteboard` / `ClipboardManager`) and system photo picker (`PHPicker` / `ACTION_PICK_IMAGES`), normalized to <=2048 px PNG/JPEG and uploaded via `terminal.put`. |
| **Chat rendering** | Merges `terminal.read` backfill with live primary-screen lines; parses Markdown, Unicode box-drawing, and multi-line wrapped CLI tables into horizontally scrollable widgets; strips TUI chrome and wrapped dash separators. |
| **Foldable & Duo layout** | Hysteresis split-pane shell, hinge clearance, drag-resizable and collapsible sidebar, session pinning, and iPhone Duo thumb rail (`Hide/List`, `Next !`, `Last`, `Usage %`, `New +`). |
| **Live Activities** | iOS `ActivityKit` (Dynamic Island + Lock Screen) and Android 16/17 Promoted Live Updates. Scope filter: `needs_input` (default), `needs_input_and_done`, `all_active`, `pinned_only`, plus Lock Screen detail redaction. |

## Security & `push-v1` Protocol

- **SSH credentials:** Device-bound Ed25519 keys stored in iOS Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, isolated from the NSE access group) and Android Keystore. Host keys are pinned by SHA-256 fingerprint; mismatches halt without auto-retry.
- **Forced-command gate:** `rawtty pair` writes tagged entries to `~/.ssh/authorized_keys` restricted to `rawtty-gate`, limiting the paired key to `herdr-core connect` and quota queries. Enrollment confirms a 6-digit SAS derived from both public keys.
- **End-to-end push (`push-v1`):** `rawtty-notify` encrypts notification payloads on the host using ephemeral X25519 ECDH + HKDF-SHA256 + XChaCha20-Poly1305 AEAD. The relay forwards opaque ciphertext only. Decryption runs on-device in a pure-Swift `NotificationServiceExtension` (`<5 MB`, verified zero Flutter/Rust linkage via `otool -L`) and Android `FcmPushService`. All three implementations (`rust/rawtty-crypto`, `app/ios/RawttyPushCrypto`, `app/android/.../PushCrypto.kt`) are verified against shared vectors in [`crypto/push-v1.json`](crypto/push-v1.json).

## Host CLI Reference

Install `rawtty` and `rawtty-gate` on the Linux or macOS host running `herdr-core`:

```bash
cd rust
cargo build --release -p rawtty-cli
install -m 755 target/release/rawtty target/release/rawtty-gate ~/.local/bin/
```

| Command | Description |
| --- | --- |
| `rawtty pair` | Start short-lived SSH bootstrap pairing and print a half-block QR payload (`rawtty://pair?...`) + 6-digit SAS verification. |
| `rawtty devices` | List enrolled mobile devices, key fingerprints, and push registration state. |
| `rawtty revoke <device_id>` | Remove a device's `authorized_keys` entry and push registration. |
| `rawtty notify --install-systemd` | Install and start the `rawtty-notify` user service watching `herdr-core` status events for E2E push alerts. |
| `rawtty usage --publish` | Collect and publish local AI provider quota snapshots (`Gemini`, `Claude`, `Codex`) for connected clients. |
| `rawtty doctor` | Verify `herdr-core` socket, `sshd`, `rawtty-gate` path, `authorized_keys` permissions, and relay reachability. |

## Building & Testing

### Prerequisites

- Rust stable (`aarch64-linux-android` + `cargo-ndk` for Android; `aarch64-apple-ios` for iOS)
- Flutter `3.50.2`
- Zig (pinned version fetched by [`scripts/build-libghostty-vt.sh`](scripts/build-libghostty-vt.sh))
- Android SDK + NDK `27.2.12479018` (Android) or Xcode 27+ (iOS)

### Android (arm64-v8a, 16 KB ELF page alignment)

```bash
./scripts/build-libghostty-vt.sh android
(
  cd rust
  RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384" \
    cargo ndk -t arm64-v8a -P 26 -o ../app/android/app/src/main/jniLibs \
    build -p rawtty-core --release
)
./scripts/check-elf-16k.sh app/android/app/src/main/jniLibs/arm64-v8a/librawtty_core.so

cd app
flutter pub get
flutter build apk --release --target-platform android-arm64
```

### iOS (Runner + Pure-Swift NSE + ActivityKit WidgetExtension)

```bash
./scripts/build-libghostty-vt.sh ios
(cd rust && cargo build -p rawtty-core --release --target aarch64-apple-ios)
(cd app && flutter pub get && ruby ios/scripts/wire_nse.rb)
```

Signed archive builds, NSE linkage/size gates (`<5 MB`), FRB symbol verification, and TestFlight uploads are defined in [`.github/workflows/ci-ios.yml`](.github/workflows/ci-ios.yml).

### Verification Suites

```bash
(cd rust && cargo test --workspace)
(cd app && flutter analyze && flutter test)
(cd app/android && ./gradlew :app:testDebugUnitTest --no-daemon)
(cd app/ios/RawttyPushCrypto && swift test)   # macOS
```

## Repository Layout

```text
app/               Flutter client + native iOS (Swift) and Android (Kotlin) layers
  lib/core/        FRB bridge bindings, TextInputClient IME adapter, deep links
  lib/terminal/    TerminalViewModel, row-cached Impeller painter, fling & URL detector
  lib/ui/          SessionPane, ChatView, ChatTranscriptParser, split shell, Settings
  ios/             Runner, RawttyPushCrypto, NotificationServiceExtension, LiveActivity
  android/         Keystore vault, PushCrypto, FCM service, Promoted Live Updates
rust/
  rawtty-core/     russh framed mux host manager, VtEngine (libghostty-vt FFI)
  rawtty-cli/      rawtty + rawtty-gate host binaries
  rawtty-crypto/   push-v1 X25519 + XChaCha20-Poly1305 AEAD & pairing SAS
crypto/            Cross-language test vectors (push-v1.json)
relay-spike/       Content-blind Cloudflare Worker push relay
scripts/           libghostty-vt cross-compiler and 16 KB ELF verification
site/              Static documentation site (GitHub Pages)
docs/              Device-specific setup notes (e.g. Honor MagicOS push)
```

## License

Apache License 2.0. See [LICENSE](https://www.apache.org/licenses/LICENSE-2.0). Maintained by `nullhex`.
