//! `rawtty` host CLI: QR pairing (`pair`), device management (`devices`, `revoke`),
//! content-blind push watcher (`notify`), and health diagnostics (`doctor`).

#[allow(dead_code)]
mod auth_keys;
#[allow(dead_code)]
mod devices;
mod notify;
mod usage;

use auth_keys::{
    format_bootstrap_key_line, format_permanent_key_line, now_unix_secs, remove_device_keys,
    sweep_bootstrap_keys, upsert_tagged_key, RAWTTY_BOOTSTRAP_PREFIX, RAWTTY_TAG_PREFIX,
};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use devices::{
    atomic_write_0600, authorized_keys_path, config_dir, load_devices, load_relay_config, lock_path,
    pairing_dir, remove_device_record, seal_push_token_host_side, terminate_device_sessions,
    upsert_device, EnrolledDevice,
};
use qrcode::{Color, EcLevel, QrCode};
use rand_core::{OsRng, RngCore};
use rawtty_crypto::{derive_pairing_sas, generate_random_b64url};
use russh::keys::ssh_key::private::Ed25519Keypair;
use russh::keys::{HashAlg, PrivateKey};
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{self, IsTerminal, Write};
use std::net::UdpSocket;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, ExitCode};
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

const PAIR_TTL_SECS: u64 = 120;

static PAIR_CANCELLED: AtomicBool = AtomicBool::new(false);

extern "C" fn cancel_pairing(_: libc::c_int) {
    PAIR_CANCELLED.store(true, Ordering::SeqCst);
}

fn on_interrupt(handler: libc::sighandler_t) {
    for signal in [libc::SIGINT, libc::SIGTERM] {
        // Safety: the only handler installed stores an atomic.
        unsafe {
            libc::signal(signal, handler);
        }
    }
}

#[derive(Debug, Serialize)]
struct PairingSessionMeta {
    nonce: String,
    pair_secret_b64: String,
    expires_at: u64,
}

#[derive(Debug, Deserialize)]
struct PendingEnrollFile {
    device_name: String,
    platform: String,
    ssh_pubkey: String,
    push_pubkey_b64: Option<String>,
    push_token: Option<String>,
    push_device_id: Option<String>,
}

fn render_qr_half_blocks(data: &str) -> Result<String, String> {
    let code = QrCode::with_error_correction_level(data.as_bytes(), EcLevel::L)
        .map_err(|e| format!("QR encode failed: {e}"))?;
    let w = code.width();
    let quiet = 1usize;
    let total = w + quiet * 2;
    let is_dark = |x: usize, y: usize| -> bool {
        if x < quiet || y < quiet || x >= quiet + w || y >= quiet + w {
            false
        } else {
            code[(x - quiet, y - quiet)] == Color::Dark
        }
    };
    let mut out = String::new();
    let mut y = 0;
    while y < total {
        for x in 0..total {
            let top = is_dark(x, y);
            let bot = if y + 1 < total { is_dark(x, y + 1) } else { false };
            // Light background (inverted for dark terminals so phone cameras scan instantly)
            let ch = match (top, bot) {
                (true, true) => ' ',
                (true, false) => '▄',
                (false, true) => '▀',
                (false, false) => '█',
            };
            out.push(ch);
        }
        out.push('\n');
        y += 2;
    }
    Ok(out)
}

fn is_cgnat_ipv4(ip: &str) -> bool {
    let mut parts = ip.split('.');
    let Some(a) = parts.next().and_then(|s| s.parse::<u8>().ok()) else {
        return false;
    };
    let Some(b) = parts.next().and_then(|s| s.parse::<u8>().ok()) else {
        return false;
    };
    a == 100 && (64..=127).contains(&b)
}

/// Not loopback, the docker bridge, or Tailscale's 100.64.0.0/10 CGNAT range.
fn is_lan_ipv4(ip: &str) -> bool {
    ip.contains('.') && !ip.starts_with("127.") && !ip.starts_with("172.17.") && !is_cgnat_ipv4(ip)
}

/// The address this host would use to reach the outside, for systems without `hostname -I`
/// (macOS). Connecting a UDP socket sends nothing.
fn outbound_ipv4() -> Option<String> {
    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("192.0.2.1:9").ok()?;
    Some(socket.local_addr().ok()?.ip().to_string())
}

fn detect_host_routes(ssh_port: u16) -> Vec<String> {
    let mut routes = Vec::new();
    // 1. Primary LAN IPv4
    let listed = Command::new("hostname")
        .arg("-I")
        .output()
        .map(|out| String::from_utf8_lossy(&out.stdout).into_owned())
        .unwrap_or_default();
    let lan = listed
        .split_whitespace()
        .find(|ip| is_lan_ipv4(ip))
        .map(str::to_string)
        .or_else(|| outbound_ipv4().filter(|ip| is_lan_ipv4(ip)));
    if let Some(ip) = lan {
        routes.push(format!("{ip}:{ssh_port}"));
    }
    // 2. Tailscale IPv4 (check Tailscale SSH warning too)
    if let Ok(out) = Command::new("tailscale").args(["ip", "-4"]).output() {
        if out.status.success() {
            if let Some(ip) = String::from_utf8_lossy(&out.stdout).lines().next() {
                let ip = ip.trim();
                if !ip.is_empty() {
                    let route = format!("{ip}:{ssh_port}");
                    if !routes.contains(&route) {
                        routes.push(route);
                    }
                }
            }
        }
    }
    routes
}

fn pct_encode_query(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for b in raw.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~' | b':' | b',') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn read_local_ssh_host_fingerprints() -> String {
    // Prefer Ed25519 host key (single compact 43-char SHA-256 fingerprint negotiated first by russh);
    // fall back to ECDSA / RSA only if Ed25519 host key is absent.
    for p in [
        "/etc/ssh/ssh_host_ed25519_key.pub",
        "/etc/ssh/ssh_host_ecdsa_key.pub",
        "/etc/ssh/ssh_host_rsa_key.pub",
    ] {
        if let Ok(raw) = fs::read_to_string(p) {
            if let Ok(pk) = russh::keys::PublicKey::from_openssh(raw.trim()) {
                return pk.fingerprint(HashAlg::Sha256).to_string();
            }
        }
    }
    String::new()
}

fn resolve_gate_path() -> Result<String, String> {
    let exe = std::env::current_exe().map_err(|e| format!("current_exe: {e}"))?;
    let sibling = exe
        .parent()
        .map(|p| p.join("rawtty-gate"))
        .unwrap_or_else(|| PathBuf::from("rawtty-gate"));
    if sibling.exists() {
        return Ok(sibling.to_string_lossy().to_string());
    }
    let home = std::env::var("HOME").unwrap_or_default();
    let local = PathBuf::from(&home).join(".local/bin/rawtty-gate");
    if local.exists() {
        return Ok(local.to_string_lossy().to_string());
    }
    Err(format!(
        "rawtty-gate binary not found beside {} or in ~/.local/bin/rawtty-gate",
        exe.display()
    ))
}

fn cmd_pair(args: &[String]) -> ExitCode {
    let mut auto_yes = false;
    let mut ssh_port: u16 = 22;
    let mut custom_routes: Vec<String> = Vec::new();
    let mut relay_override: Option<String> = None;
    let mut seal_token_override: Option<String> = None;
    let mut print_payload = false;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--yes" => auto_yes = true,
            "--print-payload" => print_payload = true,
            "--port" if i + 1 < args.len() => {
                match args[i + 1].parse::<u16>() {
                    Ok(p) if p > 0 => ssh_port = p,
                    _ => {
                        eprintln!("ERROR: invalid --port value '{}'", args[i + 1]);
                        return ExitCode::from(2);
                    }
                }
                i += 1;
            }
            "--route" if i + 1 < args.len() => {
                custom_routes.push(args[i + 1].clone());
                i += 1;
            }
            "--relay" if i + 1 < args.len() => {
                relay_override = Some(args[i + 1].clone());
                i += 1;
            }
            "--seal-token" if i + 1 < args.len() => {
                seal_token_override = Some(args[i + 1].clone());
                i += 1;
            }
            unknown => {
                eprintln!("ERROR: unrecognized argument '{unknown}' for `rawtty pair`");
                return ExitCode::from(2);
            }
        }
        i += 1;
    }

    if !io::stdout().is_terminal() && !print_payload {
        eprintln!("Refusing to print pairing QR to non-TTY stdout (pass --print-payload for scripted test)");
        return ExitCode::from(2);
    }

    let ak_path = authorized_keys_path();
    let lk_path = lock_path();
    let pdir = pairing_dir();
    // Sweep only expired or orphaned bootstrap keys so concurrent `rawtty pair` runs stay intact.
    let _ = sweep_bootstrap_keys(&ak_path, &lk_path, None, Some(&pdir));

    let gate_path = match resolve_gate_path() {
        Ok(p) => p,
        Err(e) => {
            eprintln!("ERROR: {e}");
            return ExitCode::from(1);
        }
    };

    let routes = if custom_routes.is_empty() {
        detect_host_routes(ssh_port)
    } else {
        custom_routes
    };
    if routes.is_empty() {
        eprintln!("ERROR: Could not detect LAN or Tailscale route; pass --route <ip:port>");
        return ExitCode::from(1);
    }

    let host_fps = read_local_ssh_host_fingerprints();
    if host_fps.is_empty() {
        eprintln!("ERROR: Could not read /etc/ssh/ssh_host_*_key.pub fingerprints");
        return ExitCode::from(1);
    }

    let user = std::env::var("USER").unwrap_or_else(|_| "user".into());
    let host_name = Command::new("hostname")
        .output()
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "host".into());

    // Generate 2-min single-use bootstrap Ed25519 key + pairing secret + nonce.
    let mut bseed = zeroize::Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(&mut *bseed);
    let bootstrap_key = PrivateKey::from(Ed25519Keypair::from_seed(&bseed));
    let bootstrap_pub = bootstrap_key
        .public_key()
        .to_openssh()
        .expect("encode bootstrap pubkey");
    let bseed_b64 = URL_SAFE_NO_PAD.encode(&*bseed);

    let nonce = format!("p{}", generate_random_b64url(9).replace(['-', '_'], "a"));
    let pair_secret_b64 = generate_random_b64url(24);
    let expires_at = now_unix_secs() + PAIR_TTL_SECS;

    let _ = fs::create_dir_all(&pdir);
    let _ = fs::set_permissions(&pdir, fs::Permissions::from_mode(0o700));
    let meta_path = pdir.join(format!("{nonce}.session.json"));
    let req_path = pdir.join(format!("{nonce}.request.json"));
    let dec_path = pdir.join(format!("{nonce}.decision.json"));
    let consumed_path = pdir.join(format!("{nonce}.consumed"));

    let meta_bytes = serde_json::to_vec(&PairingSessionMeta {
        nonce: nonce.clone(),
        pair_secret_b64: pair_secret_b64.clone(),
        expires_at,
    })
    .unwrap();
    // From here to the end of the wait, Ctrl-C has to leave the QR screen and clean up.
    on_interrupt(cancel_pairing as extern "C" fn(libc::c_int) as libc::sighandler_t);
    if let Err(e) = atomic_write_0600(&meta_path, &meta_bytes) {
        eprintln!("ERROR: {e}");
        return ExitCode::from(1);
    }

    let bootstrap_line = match format_bootstrap_key_line(&gate_path, &nonce, expires_at, &bootstrap_pub) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("ERROR: {e}");
            return ExitCode::from(1);
        }
    };
    if let Err(e) = upsert_tagged_key(
        &ak_path,
        &lk_path,
        &format!("{RAWTTY_BOOTSTRAP_PREFIX}{nonce}"),
        bootstrap_line,
    ) {
        eprintln!("ERROR updating authorized_keys: {e}");
        let _ = fs::remove_file(&meta_path);
        return ExitCode::from(1);
    }

    // Compact URL-safe pairing URI (~230 chars -> Version 9 QR, ~28 terminal rows tall!).
    // Converts SHA256:<b64> fingerprint into URL-safe base64 (`+`->`-`, `/`->`_`) to avoid `%` overhead.
    let compact_fp = host_fps
        .strip_prefix("SHA256:")
        .unwrap_or(&host_fps)
        .replace('+', "-")
        .replace('/', "_");
    let qr_uri = format!(
        "rawtty://pair?v=1&h={}&u={}&r={}&f={}&n={}&s={}&k={}&e={}",
        pct_encode_query(&host_name),
        pct_encode_query(&user),
        pct_encode_query(&routes.join(",")),
        compact_fp,
        nonce,
        pair_secret_b64,
        bseed_b64,
        expires_at
    );

    let used_alt_screen = io::stdout().is_terminal() && !print_payload;
    if used_alt_screen {
        // Draw QR on terminal alternate screen so it never persists in terminal scrollback!
        print!("\x1b[?1049h\x1b[2J\x1b[H");
        if let Ok(qr_art) = render_qr_half_blocks(&qr_uri) {
            println!("{qr_art}");
        }
        println!("Scan with rawtty on iPhone or Android (expires in {PAIR_TTL_SECS}s)");
        println!("Host: {user}@{host_name} ({})", routes.join(", "));
        println!("Warning: A paired device has full herdr-core access to your account.");
        let _ = io::stdout().flush();
    } else if print_payload {
        println!("{qr_uri}");
        let _ = io::stdout().flush();
    }

    // Wait for `rawtty-gate enroll <nonce>` to write pending request.
    let deadline = Instant::now() + Duration::from_secs(PAIR_TTL_SECS);
    let mut pending_req: Option<PendingEnrollFile> = None;
    while Instant::now() < deadline && !PAIR_CANCELLED.load(Ordering::SeqCst) {
        if let Ok(raw) = fs::read_to_string(&req_path) {
            if let Ok(req) = serde_json::from_str::<PendingEnrollFile>(&raw) {
                pending_req = Some(req);
                break;
            }
        }
        thread::sleep(Duration::from_millis(150));
    }

    if used_alt_screen {
        // Leave alternate screen immediately so QR is cleared on scan or expiry!
        print!("\x1b[?1049l");
        let _ = io::stdout().flush();
    }

    // Always clean up bootstrap key on exit.
    let _ = sweep_bootstrap_keys(&ak_path, &lk_path, Some(&nonce), Some(&pdir));
    on_interrupt(libc::SIG_DFL);

    let cleanup_temp = || {
        let _ = fs::remove_file(&meta_path);
        let _ = fs::remove_file(&req_path);
        let _ = fs::remove_file(&dec_path);
        let _ = fs::remove_file(&consumed_path);
    };

    if PAIR_CANCELLED.load(Ordering::SeqCst) {
        cleanup_temp();
        eprintln!("Pairing cancelled. Bootstrap key removed.");
        return ExitCode::from(1);
    }
    let Some(req) = pending_req else {
        eprintln!("Pairing timed out after {PAIR_TTL_SECS}s. Bootstrap key removed.");
        cleanup_temp();
        return ExitCode::from(1);
    };

    let sas = match derive_pairing_sas(&pair_secret_b64, &nonce, &req.ssh_pubkey) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("ERROR deriving pairing SAS: {e}");
            let _ = atomic_write_0600(
                &dec_path,
                &serde_json::to_vec(&serde_json::json!({"approved": false, "message": "SAS derivation failed"})).unwrap(),
            );
            thread::sleep(Duration::from_millis(600));
            cleanup_temp();
            return ExitCode::from(1);
        }
    };
    let fp = russh::keys::PublicKey::from_openssh(&req.ssh_pubkey)
        .map(|k| k.fingerprint(HashAlg::Sha256).to_string())
        .unwrap_or_else(|_| "<invalid>".into());

    println!("\nIncoming pairing request:");
    println!("  Device:      {} ({})", req.device_name, req.platform);
    println!("  SSH Key FP:  {fp}");
    println!("  Verify SAS:  [ {sas} ]  <-- confirm this matches your phone!");

    let approved = if auto_yes {
        true
    } else {
        print!("Approve this device? [y/N]: ");
        let _ = io::stdout().flush();
        let mut ans = String::new();
        io::stdin().read_line(&mut ans).is_ok()
            && matches!(ans.trim().to_ascii_lowercase().as_str(), "y" | "yes")
    };

    // Guard against operator approving AFTER rawtty-gate has already timed out the phone!
    let timed_out_during_prompt = now_unix_secs() > expires_at + 15;
    let exit_code = if approved && timed_out_during_prompt {
        eprintln!("Pairing window expired while waiting for confirmation; refusing to commit orphan key.");
        let _ = atomic_write_0600(
            &dec_path,
            &serde_json::to_vec(&serde_json::json!({"approved": false, "message": "Confirmation timed out"})).unwrap(),
        );
        ExitCode::from(1)
    } else if approved {
        // Host always generates a fresh unique SSH device_id so a client can never overwrite
        // another enrolled device's authorized_keys entry.
        let device_id = format!(
            "{}-{}",
            req.platform,
            generate_random_b64url(9).replace(['-', '_'], "x")
        );

        let perm_line = match format_permanent_key_line(&gate_path, &device_id, &req.ssh_pubkey) {
            Ok(l) => Some(l),
            Err(e) => {
                eprintln!("ERROR formatting permanent key: {e}");
                let _ = atomic_write_0600(
                    &dec_path,
                    &serde_json::to_vec(&serde_json::json!({"approved": false, "message": e})).unwrap(),
                );
                None
            }
        };
        let Some(perm_line) = perm_line else {
            thread::sleep(Duration::from_millis(600));
            cleanup_temp();
            return ExitCode::from(1);
        };

        if let Err(e) = upsert_tagged_key(
            &ak_path,
            &lk_path,
            &format!("{RAWTTY_TAG_PREFIX}{device_id}"),
            perm_line,
        ) {
            eprintln!("ERROR committing permanent key: {e}");
            let _ = atomic_write_0600(
                &dec_path,
                serde_json::to_vec(&serde_json::json!({"approved": false, "message": e}))
                    .unwrap()
                    .as_slice(),
            );
            thread::sleep(Duration::from_millis(600));
            cleanup_temp();
            return ExitCode::from(1);
        }

        // Seal push token host-side using the phone's own `push_device_id` (matching iOS NSE / Android
        // Keystore AAD), while keeping SSH `device_id` strictly host-generated to prevent overwrites!
        let validated_push_device_id = req
            .push_device_id
            .as_deref()
            .filter(|id| auth_keys::validate_device_id(id).is_ok())
            .map(|s| s.to_string());
        let seal_device_id = validated_push_device_id.as_deref().unwrap_or(&device_id);
        let mut sealed_handle = None;
        if let (Some(token), Some(_pk)) = (req.push_token.as_deref(), req.push_pubkey_b64.as_deref()) {
            let relay = load_relay_config(relay_override.as_deref(), seal_token_override.as_deref());
            if !relay.relay_url.is_empty() && !relay.seal_token.is_empty() {
                match seal_push_token_host_side(&relay, &req.platform, token, seal_device_id) {
                    Ok(h) => {
                        sealed_handle = Some(h);
                        // The gate and the watcher see neither flag.
                        let kept = load_relay_config(None, None);
                        if kept.relay_url != relay.relay_url || kept.seal_token != relay.seal_token {
                            eprintln!(
                                "Note: --relay/--seal-token applied to this pairing only. Put RAWTTY_RELAY_URL \
                                 and RAWTTY_SEAL_TOKEN in {} or alerts and token updates will not work.",
                                config_dir().join("relay.env").display()
                            );
                        }
                    }
                    Err(e) => eprintln!("Note: push sealing skipped ({e})"),
                }
            }
        }

        let push_enrolled = sealed_handle.is_some();
        let dev = EnrolledDevice {
            device_id: device_id.clone(),
            device_name: req.device_name.clone(),
            platform: req.platform.clone(),
            ssh_pubkey: req.ssh_pubkey.clone(),
            ssh_fingerprint: fp,
            push_pubkey_b64: req.push_pubkey_b64,
            push_device_id: validated_push_device_id,
            sealed_handle,
            push_disabled: false,
            created_at: now_unix_secs(),
            last_push_update: if push_enrolled { Some(now_unix_secs()) } else { None },
        };
        match upsert_device(dev) {
            Ok(df) => {
                let dec = serde_json::json!({
                    "approved": true,
                    "device_id": device_id,
                    "host_id": df.host_id,
                    "push_enrolled": push_enrolled,
                });
                let _ = atomic_write_0600(&dec_path, &serde_json::to_vec(&dec).unwrap());
                println!(
                    "Paired device '{}' ({device_id}). Push notifications: {}",
                    req.device_name,
                    if push_enrolled { "enabled" } else { "not configured" }
                );
                ExitCode::SUCCESS
            }
            Err(e) => {
                // Roll back the authorized_keys entry so we never leave an unrecorded key!
                let _ = remove_device_keys(&ak_path, &lk_path, &device_id, Some(&req.ssh_pubkey));
                eprintln!("ERROR persisting devices.json (rolled back authorized_keys): {e}");
                let _ = atomic_write_0600(
                    &dec_path,
                    &serde_json::to_vec(&serde_json::json!({"approved": false, "message": e})).unwrap(),
                );
                ExitCode::from(1)
            }
        }
    } else {
        let dec = serde_json::json!({"approved": false, "message": "Rejected by host operator"});
        let _ = atomic_write_0600(&dec_path, &serde_json::to_vec(&dec).unwrap());
        println!("Pairing rejected.");
        ExitCode::from(1)
    };

    // Give rawtty-gate a moment to read the decision file before cleaning up temp files.
    thread::sleep(Duration::from_millis(600));
    cleanup_temp();
    exit_code
}

fn cmd_devices() -> ExitCode {
    match load_devices() {
        Ok(df) => {
            if df.devices.is_empty() {
                println!("No paired rawtty devices.");
            } else {
                println!("Host ID: {}", df.host_id);
                for d in df.devices {
                    let push = if d.push_disabled {
                        "disabled(410)"
                    } else if d.sealed_handle.is_some() {
                        "active"
                    } else {
                        "off"
                    };
                    println!(
                        "  {} | {} ({}) | push={} | {}",
                        d.device_id, d.device_name, d.platform, push, d.ssh_fingerprint
                    );
                }
            }
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("ERROR: {e}");
            ExitCode::from(1)
        }
    }
}

fn cmd_revoke(device_id: &str) -> ExitCode {
    let mut had_error = false;
    let removed_rec = match remove_device_record(device_id) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("ERROR updating devices.json: {e}");
            had_error = true;
            None
        }
    };
    let pubkey = removed_rec.as_ref().map(|d| d.ssh_pubkey.as_str());
    let removed_keys = match remove_device_keys(&authorized_keys_path(), &lock_path(), device_id, pubkey) {
        Ok(n) => n,
        Err(e) => {
            eprintln!("ERROR updating authorized_keys: {e}");
            had_error = true;
            0
        }
    };
    let killed = terminate_device_sessions(device_id);
    if !had_error && removed_rec.is_none() && removed_keys == 0 && killed == 0 {
        eprintln!("ERROR: no paired device '{device_id}'; nothing was revoked (see `rawtty devices`)");
        return ExitCode::from(1);
    }
    println!(
        "Revoked '{device_id}': removed {removed_keys} authorized_keys entry(s), terminated {killed} live session(s)."
    );
    if had_error {
        ExitCode::from(1)
    } else {
        ExitCode::SUCCESS
    }
}

fn cmd_usage(args: &[String]) -> ExitCode {
    let publish = args.iter().any(|a| a == "--publish");
    // The app gives up on this command after 25 s.
    let snap = usage::collect_usage_snapshot(Some(Duration::from_secs(22)));
    // Never overwrite an existing cached usage doc with an empty snapshot on transient failures.
    if publish && !snap.providers.is_empty() {
        let sock = notify::herdr_socket_path();
        if sock.exists() {
            let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
            if let Err(e) = rt.block_on(usage::publish_usage_doc(&sock, &snap)) {
                eprintln!("WARN: publish usage doc failed: {e}");
            }
        } else {
            eprintln!(
                "WARN: herdr-core socket not found at {}; usage was not published",
                sock.display()
            );
        }
    }
    match serde_json::to_string_pretty(&snap) {
        Ok(s) => {
            println!("{s}");
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("ERROR serializing usage snapshot: {e}");
            ExitCode::from(1)
        }
    }
}

/// With `StrictModes`, its default, sshd ignores a key file that others could rewrite.
fn print_key_file_modes() {
    let keys = authorized_keys_path();
    for path in keys.ancestors().take(3) {
        let Ok(meta) = fs::metadata(path) else {
            println!("  mode:         {} (not found)", path.display());
            continue;
        };
        let mode = meta.permissions().mode() & 0o777;
        println!("  mode:         {mode:03o} {}", path.display());
        if mode & 0o022 != 0 {
            println!(
                "  WARNING: sshd may ignore authorized_keys; run `chmod go-w {}`",
                path.display()
            );
        }
    }
}

fn cmd_doctor() -> ExitCode {
    println!("rawtty doctor:");
    println!("  herdr socket: {} (exists={})", notify::herdr_socket_path().display(), notify::herdr_socket_path().exists());
    println!("  rawtty-gate:  {:?}", resolve_gate_path());
    println!("  routes:       {:?}", detect_host_routes(22));
    println!("  host key fps: {}", read_local_ssh_host_fingerprints());
    print_key_file_modes();
    let relay = load_relay_config(None, None);
    println!("  relay url:    {}", if relay.relay_url.is_empty() { "(not configured)" } else { &relay.relay_url });
    println!("  seal token:   {}", if relay.seal_token.is_empty() { "(not configured)" } else { "(configured)" });
    if let Ok(df) = load_devices() {
        println!("  devices:      {} enrolled", df.devices.len());
    }
    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(|s| s.as_str()) {
        Some("pair") => cmd_pair(&args[2..]),
        Some("devices") => cmd_devices(),
        Some("revoke") => match args.get(2) {
            Some(id) => cmd_revoke(id),
            None => {
                eprintln!("Usage: rawtty revoke <device_id>");
                ExitCode::from(2)
            }
        },
        Some("notify") => {
            if args.iter().any(|a| a == "--install-systemd") {
                match notify::install_systemd_user_unit() {
                    Ok(()) => ExitCode::SUCCESS,
                    Err(e) => {
                        eprintln!("ERROR: {e}");
                        ExitCode::from(1)
                    }
                }
            } else {
                let relay = args
                    .windows(2)
                    .find(|w| w[0] == "--relay")
                    .map(|w| w[1].clone());
                let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
                match rt.block_on(notify::run_notify_daemon(relay)) {
                    Ok(()) => ExitCode::SUCCESS,
                    Err(e) => {
                        eprintln!("ERROR: {e}");
                        ExitCode::from(1)
                    }
                }
            }
        }
        Some("usage") => cmd_usage(&args[2..]),
        Some("doctor") => cmd_doctor(),
        _ => {
            eprintln!("Usage: rawtty <pair | devices | revoke <id> | notify [--install-systemd] | usage [--publish] | doctor>");
            ExitCode::from(2)
        }
    }
}
