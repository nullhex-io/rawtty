<p align="center">
  <a href="https://nullhex-io.github.io/rawtty/">
    <img alt="rawtty" src="assets/rawtty-mark.svg" width="96" height="96">
  </a>
</p>

<h1 align="center">rawtty</h1>

<p align="center">
  SSH terminal and coding-agent client for the iPhone Duo and Android foldables, built with <code>libghostty-vt</code> and <code>russh</code>.
</p>

<p align="center">
  <a href="#about">About</a> ·
  <a href="#screenshots">Screenshots</a> ·
  <a href="https://nullhex-io.github.io/rawtty/docs.html">Documentation</a> ·
  <a href="#building">Building</a>
</p>

---

## About

`rawtty` connects to `herdr-core` over a single persistent `russh` session and drives both a row-cached `libghostty-vt` terminal viewport and a structured Chat transcript view for CLI coding agents (Claude Code, Codex, Antigravity).

- **Terminal emulation:** Official `libghostty-vt` static library via Rust FFI (`flutter_rust_bridge`), 8 ms row-cached Impeller rendering, `history: 2000` scrollback, SGR `?1006h` mouse wheel forwarding, inertial fling scrolling, long-press token selection with drag handles, and underlined clickable `http(s)` hyperlinks.
- **Mobile input:** Zero-width sentinel `TextInputClient`, Spacebar cursor movement (iOS floating cursor + Android sentinel trackpad), floating D-pad + Enter overlay, Hold `^C` interrupt, configurable autocorrect (`off` / `chat` / `all`), and clipboard/photo image upload via `terminal.put`.
- **Chat view & foldables:** Merges `terminal.read` backfill with live PTY output; renders Markdown, Unicode box-drawing, and multi-line CLI tables as horizontally scrollable native tables; split-pane foldable shell with hinge clearance, session pinning, and an iPhone Duo thumb rail.
- **Security & push:** Device-bound Ed25519 keys in iOS Keychain / Android Keystore, SHA-256 host-key pinning, `rawtty-gate` forced-command restriction, `push-v1` ephemeral X25519 + XChaCha20-Poly1305 end-to-end encrypted push through a blind relay, pure-Swift `<5 MB` NSE decryption, ActivityKit Dynamic Island, and Android Promoted Live Updates.

## Screenshots

<p align="center">
  <img src="site/demo/unfolded-panel-t1-vt.webp" alt="rawtty on an unfolded iPhone Duo in Raw VT" width="100%">
</p>

<p align="center">
  <img src="site/demo/unfolded-panel-t1-chat.webp" alt="rawtty on an unfolded iPhone Duo in Chat View" width="100%">
</p>

<p align="center">
  <img src="site/demo/folded-drawer-t1-vt.webp" alt="Session list on a folded iPhone Duo" width="31%">
  <img src="site/demo/folded-pane-t1-vt.webp" alt="Raw VT on a folded iPhone Duo" width="31%">
  <img src="site/demo/folded-pane-t1-chat.webp" alt="Chat View on a folded iPhone Duo" width="31%">
</p>

The [website](https://nullhex-io.github.io/rawtty/) has these as a demo you can press.

## Quick Start

Build and install the host binaries on the Linux or macOS machine running `herdr-core`:

```bash
cd rust
cargo build --release -p rawtty-cli
mkdir -p ~/.local/bin
install -m 755 target/release/rawtty target/release/rawtty-gate ~/.local/bin/

~/.local/bin/rawtty doctor
~/.local/bin/rawtty pair
```

Scan the terminal QR payload (`rawtty://pair?...`) in the mobile app and confirm the 6-digit SAS. Full protocol, `push-v1` crypto, and CLI details are in the [documentation](https://nullhex-io.github.io/rawtty/docs.html). Every network connection, and what it sends, is listed on the [connections page](https://nullhex-io.github.io/rawtty/connections.html).

## Architecture

```text
Mobile Client (iOS / Android)                        Host (Linux / macOS)
--------------------------------------------------   -----------------------------------------
Flutter / Impeller UI                                sshd -> rawtty-gate -> herdr-core connect
  |- Raw VT Canvas (TerminalRowRenderCache, 8ms)     |- Ch 0 : JSON-RPC 2.0 (attach, send, put)
  |- Chat View (parser, tables, SelectionArea)       |- Ch E : events.subscribe (authoritative)
  |- ActivityKit / Android Promoted Live Updates     `- Ch N : PTY data, CREDIT, RESIZE, FOCUS
  `- Rust rawtty-core (FRB FFI)
       |- russh (Ed25519 + SHA-256 host-key pin)     rawtty-notify (systemd user unit)
       `- libghostty-vt (C/Zig VT state machine)       `- push-v1 AEAD -> blind relay -> APNs/FCM
                                                     rawtty usage --publish
Pure-Swift NSE (<5 MB) / Android Keystore FCM          `- writes multi-provider quota snapshot
  `- X25519 + XChaCha20-Poly1305 decryption
```

## Building

Requires Rust stable (`aarch64-linux-android` + `cargo-ndk`, `aarch64-apple-ios`), Flutter `3.50.2`, and Android NDK `27.2.12479018` or Xcode 27+. The Android and Linux builds of [`libghostty-vt`](scripts/build-libghostty-vt.sh) also need Zig `0.17.0` installed (on `PATH`, at `~/sdks/zig-0.17.0`, or named by `ZIG_BIN`); iOS does not.

```bash
# Android (arm64-v8a, 16 KB ELF page-aligned)
./scripts/build-libghostty-vt.sh android
(
  cd rust
  RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384" \
    cargo ndk -t arm64-v8a -P 26 -o ../app/android/app/src/main/jniLibs \
    build -p rawtty-core --release
)
./scripts/check-elf-16k.sh app/android/app/src/main/jniLibs/arm64-v8a/librawtty_core.so
(cd app && flutter pub get && flutter build apk --release --target-platform android-arm64)

# iOS (Runner + Pure-Swift NSE + ActivityKit)
./scripts/build-libghostty-vt.sh ios
(cd rust && cargo build -p rawtty-core --release --target aarch64-apple-ios)
gem install xcodeproj cocoapods
(cd app && flutter pub get && ruby ios/scripts/wire_nse.rb && flutter build ios --release --no-codesign)
```

The iOS build is unsigned. To install it on a phone, sign it in Xcode with your own team and bundle identifiers.

### Tests

```bash
./scripts/build-libghostty-vt.sh linux   # on macOS: ios
(cd rust && cargo test --workspace)
(cd app && flutter analyze && flutter test)
(cd app/android && ./gradlew :app:testDebugUnitTest --no-daemon)
(cd app/ios/RawttyPushCrypto && swift test)   # macOS
```

## Repository Layout

```text
app/               Flutter client + native iOS (Swift) and Android (Kotlin) layers
rust/              rawtty-core (russh + libghostty-vt FFI), rawtty-cli, rawtty-crypto
crypto/            Cross-language push-v1 test vectors (push-v1.json)
relay-spike/       Content-blind Cloudflare Worker push relay
scripts/           libghostty-vt cross-compiler and 16 KB ELF verification
site/              Static website and documentation (GitHub Pages)
docs/              Device-specific notes
```

## License

Apache License 2.0. See [LICENSE](LICENSE). Copyright 2026 nullhex. Maintained by `nullhex`.

Forks and redistributions must keep the copyright notices and the [NOTICE](NOTICE) file (section 4 of the
licence), so the credit to nullhex stays with the code.
