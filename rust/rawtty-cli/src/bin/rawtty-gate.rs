//! `rawtty-gate` - stable forced-command SSH entry shim.
//!
//! Installed in `~/.ssh/authorized_keys` as:
//!   - Permanent device: `command="<path>/rawtty-gate --device <id>",restrict ssh-ed25519 ... rawtty:<id>`
//!   - 2-min bootstrap:  `command="<path>/rawtty-gate enroll <nonce>",restrict,expiry-time="..." ssh-ed25519 ... rawtty:bootstrap:<nonce>`
//!
//! Security invariants:
//! - Never executes arbitrary `SSH_ORIGINAL_COMMAND` input; strictly allowlists `connect` (default),
//!   `update-push` and `tunnel <port>` for permanent devices, or `enroll <nonce>` for single-use
//!   pairing.
//! - `tunnel` reaches only 127.0.0.1 and ::1 on this host, on ports from 1024.
//! - Uses `device_id` baked into argv (from authorized_keys), never trusting client-supplied IDs.
//! - Records active session PID lease under `~/.config/rawtty/sessions/` so `rawtty revoke`
//!   immediately kills live sessions.

#[allow(dead_code)]
#[path = "../auth_keys.rs"]
mod auth_keys;
#[allow(dead_code)]
#[path = "../devices.rs"]
mod devices;

use auth_keys::{
    canonicalize_ed25519_pubkey, now_unix_secs, sanitize_display_name, validate_device_id,
};
use devices::{
    atomic_write_0600, live_tunnel_count, load_devices, load_relay_config, pairing_dir,
    save_devices_locked, seal_push_token_host_side, write_session_lease,
};
use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpStream};
use std::os::fd::FromRawFd;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, ExitCode};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

const MAX_STDIN_JSON_BYTES: usize = 8192;
const MAX_TUNNELS_PER_DEVICE: usize = 8;
const TUNNEL_CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
/// Ends the output of shell startup files and starts the relayed bytes. The phone core has the
/// same line in `tunnel.rs`, and matches the error lines of `run_tunnel` there too.
const TUNNEL_MARKER: &[u8] = b"rawtty-tunnel-open\n";

#[derive(Debug, Deserialize)]
struct EnrollRequest {
    device_name: String,
    platform: String,
    ssh_pubkey: String,
    #[serde(default)]
    push_pubkey_b64: Option<String>,
    #[serde(default)]
    push_token: Option<String>,
    #[serde(default)]
    push_device_id: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct PairingSessionMeta {
    nonce: String,
    pair_secret_b64: String,
    expires_at: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct PendingEnrollFile {
    nonce: String,
    device_name: String,
    platform: String,
    ssh_pubkey: String,
    push_pubkey_b64: Option<String>,
    push_token: Option<String>,
    push_device_id: Option<String>,
}

#[derive(Debug, Deserialize)]
struct EnrollDecision {
    approved: bool,
    device_id: Option<String>,
    host_id: Option<String>,
    push_enrolled: Option<bool>,
    message: Option<String>,
}

#[derive(Debug, Deserialize)]
struct PushUpdateReq {
    platform: String,
    push_token: String,
    #[serde(default)]
    push_pubkey_b64: Option<String>,
}

fn read_bounded_stdin() -> Result<Vec<u8>, String> {
    let mut buf = Vec::new();
    let mut handle = io::stdin().take((MAX_STDIN_JSON_BYTES + 1) as u64);
    handle
        .read_to_end(&mut buf)
        .map_err(|e| format!("read stdin: {e}"))?;
    if buf.len() > MAX_STDIN_JSON_BYTES {
        return Err("stdin payload exceeds 8 KiB limit".into());
    }
    Ok(buf)
}

fn resolve_herdr_core_bin() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_default();
    let candidates = [
        PathBuf::from(&home).join(".local/bin/herdr-core"),
        PathBuf::from("/opt/homebrew/bin/herdr-core"),
        PathBuf::from("/usr/local/bin/herdr-core"),
        PathBuf::from("/usr/bin/herdr-core"),
    ];
    for c in candidates {
        if c.exists() {
            return c;
        }
    }
    PathBuf::from("herdr-core")
}

fn is_enrolled(device_id: &str) -> bool {
    load_devices().is_ok_and(|df| df.devices.iter().any(|d| d.device_id == device_id))
}

fn refuse_unknown_device(device_id: &str) -> ExitCode {
    eprintln!("rawtty-gate: device '{device_id}' is revoked or unknown");
    ExitCode::from(1)
}

fn parse_tunnel_port(command: &str) -> Option<u16> {
    let digits = command.strip_prefix("tunnel ")?;
    if digits.starts_with('0') || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok().filter(|port| *port >= 1024)
}

struct LeaseGuard(PathBuf);

impl Drop for LeaseGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// Relays stdin and stdout to a server listening on this host's loopback.
fn run_tunnel(device_id: &str, port: u16) -> ExitCode {
    // The lease comes before the enrolment check: a revoke at the same moment either finds the
    // lease and ends this process, or has already removed the device.
    let lease = match write_session_lease(device_id, std::process::id() as i32, None, true) {
        Ok(path) => LeaseGuard(path),
        Err(e) => {
            eprintln!("rawtty-gate: could not record the tunnel: {e}");
            return ExitCode::from(1);
        }
    };
    if !is_enrolled(device_id) {
        return refuse_unknown_device(device_id);
    }
    if live_tunnel_count(device_id) > MAX_TUNNELS_PER_DEVICE {
        eprintln!("rawtty-gate: too many open tunnels");
        return ExitCode::from(1);
    }

    let server = [IpAddr::V4(Ipv4Addr::LOCALHOST), IpAddr::V6(Ipv6Addr::LOCALHOST)]
        .into_iter()
        .find_map(|ip| {
            TcpStream::connect_timeout(&SocketAddr::new(ip, port), TUNNEL_CONNECT_TIMEOUT).ok()
        });
    let Some(server) = server else {
        eprintln!("rawtty-gate: nothing is listening on the port");
        return ExitCode::from(1);
    };
    match relay_tunnel(server, lease) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("rawtty-gate: tunnel failed: {e}");
            ExitCode::from(1)
        }
    }
}

fn relay_tunnel(mut server: TcpStream, lease: LeaseGuard) -> io::Result<()> {
    let _ = server.set_nodelay(true);
    let mut to_server = server.try_clone()?;
    // Plain files rather than `io::stdout()`, which holds bytes back until a line ends. Dropping
    // `output` closes the descriptor, which is how the SSH side learns the server is done.
    let mut input = unsafe { fs::File::from_raw_fd(libc::STDIN_FILENO) };
    let mut output = unsafe { fs::File::from_raw_fd(libc::STDOUT_FILENO) };
    output.write_all(TUNNEL_MARKER)?;

    let output_done = Arc::new(AtomicBool::new(false));
    {
        let output_done = Arc::clone(&output_done);
        let lease_path = lease.0.clone();
        thread::spawn(move || {
            wait_until_reader_is_gone(libc::STDOUT_FILENO);
            // Without this, a silent server would keep the process alive after the phone left.
            if !output_done.load(Ordering::SeqCst) {
                let _ = fs::remove_file(lease_path);
                std::process::exit(0);
            }
        });
    }
    let upload = thread::spawn(move || {
        relay_bytes(&mut input, &mut to_server);
        let _ = to_server.shutdown(Shutdown::Write);
    });

    relay_bytes(&mut server, &mut output);
    output_done.store(true, Ordering::SeqCst);
    drop(output);
    let _ = upload.join();
    Ok(())
}

/// Passes bytes on as they arrive, until either side ends. Not `io::copy`: on Linux that splices
/// a socket into a pipe, and the kernel holds a short reply back until more follows.
fn relay_bytes(from: &mut impl Read, to: &mut impl Write) {
    let mut buf = [0u8; 16 * 1024];
    loop {
        match from.read(&mut buf) {
            Ok(0) => return,
            Ok(n) if to.write_all(&buf[..n]).is_ok() => {}
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            _ => return,
        }
    }
}

/// Blocks until nothing reads the other end of the pipe or socket `fd` any more.
fn wait_until_reader_is_gone(fd: i32) {
    let mut poll = libc::pollfd { fd, events: 0, revents: 0 };
    loop {
        let n = unsafe { libc::poll(&mut poll, 1, -1) };
        if n > 0 || (n < 0 && io::Error::last_os_error().kind() != io::ErrorKind::Interrupted) {
            return;
        }
    }
}

fn run_device_mode(device_id: &str) -> ExitCode {
    if let Err(e) = validate_device_id(device_id) {
        eprintln!("rawtty-gate: {e}");
        return ExitCode::from(2);
    }

    // Always verify device is still enrolled BEFORE handling any subcommand (connect, update-push, ping).
    if !is_enrolled(device_id) {
        return refuse_unknown_device(device_id);
    }

    let raw = std::env::var("SSH_ORIGINAL_COMMAND").unwrap_or_default();
    if let Some(port) = parse_tunnel_port(&raw) {
        return run_tunnel(device_id, port);
    }
    let orig = raw.trim();

    if orig == "update-push" {
        return handle_update_push(device_id);
    }
    if orig == "ping" {
        println!(r#"{{"ok":true,"device_id":"{device_id}"}}"#);
        return ExitCode::SUCCESS;
    }

    // Default / `connect` / `~/.local/bin/herdr-core connect`: launch herdr-core connect in its own PGID.
    let allowed_connect = orig.is_empty()
        || orig == "connect"
        || orig == "~/.local/bin/herdr-core connect"
        || orig.ends_with("/herdr-core connect");
    if !allowed_connect {
        eprintln!("rawtty-gate: command rejected by allowlist");
        return ExitCode::from(126);
    }

    let hc = resolve_herdr_core_bin();
    let mut child = match Command::new(&hc).arg("connect").process_group(0).spawn() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("rawtty-gate: failed to run {}: {e}", hc.display());
            return ExitCode::from(127);
        }
    };
    let child_pgid = child.id() as i32;
    let lease_path = write_session_lease(device_id, std::process::id() as i32, Some(child_pgid), false).ok();
    let status = child.wait();
    if let Some(p) = lease_path {
        let _ = fs::remove_file(p);
    }
    match status {
        Ok(st) => ExitCode::from(st.code().unwrap_or(1) as u8),
        Err(e) => {
            eprintln!("rawtty-gate: wait {} failed: {e}", hc.display());
            ExitCode::from(1)
        }
    }
}

fn handle_update_push(device_id: &str) -> ExitCode {
    let bytes = match read_bounded_stdin() {
        Ok(b) => b,
        Err(e) => {
            eprintln!("rawtty-gate: {e}");
            return ExitCode::from(1);
        }
    };
    let req: PushUpdateReq = match serde_json::from_slice(&bytes) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("rawtty-gate: invalid push update JSON: {e}");
            return ExitCode::from(1);
        }
    };
    if !matches!(req.platform.as_str(), "ios" | "android") || req.push_token.trim().is_empty() {
        eprintln!("rawtty-gate: invalid platform or empty push token");
        return ExitCode::from(1);
    }

    let Ok(_lock) = auth_keys::acquire_exclusive_lock(&devices::lock_path()) else {
        return ExitCode::from(1);
    };
    let Ok(mut df) = load_devices() else {
        return ExitCode::from(1);
    };
    let Some(existing_dev) = df.devices.iter().find(|d| d.device_id == device_id) else {
        println!("{}", serde_json::json!({"ok": false, "error": "device not found"}));
        return ExitCode::from(1);
    };
    let seal_device_id = existing_dev
        .push_device_id
        .clone()
        .unwrap_or_else(|| device_id.to_string());

    let relay = load_relay_config(None, None);
    let handle = match seal_push_token_host_side(&relay, &req.platform, req.push_token.trim(), &seal_device_id) {
        Ok(h) => h,
        Err(e) => {
            println!("{}", serde_json::json!({"ok": false, "error": e}));
            return ExitCode::from(1);
        }
    };

    let mut updated = false;
    for d in &mut df.devices {
        if d.device_id == device_id {
            d.sealed_handle = Some(handle.clone());
            if let Some(ref pk) = req.push_pubkey_b64 {
                if !pk.trim().is_empty() {
                    d.push_pubkey_b64 = Some(pk.trim().to_string());
                }
            }
            d.push_disabled = false;
            d.last_push_update = Some(now_unix_secs());
            updated = true;
        }
    }
    if updated && save_devices_locked(&df).is_ok() {
        println!("{}", serde_json::json!({"ok": true, "device_id": device_id}));
        ExitCode::SUCCESS
    } else {
        println!("{}", serde_json::json!({"ok": false, "error": "device not found"}));
        ExitCode::from(1)
    }
}

fn run_enroll_mode(nonce: &str) -> ExitCode {
    if validate_device_id(nonce).is_err() {
        eprintln!("rawtty-gate: invalid enroll nonce");
        return ExitCode::from(2);
    }
    let dir = pairing_dir();
    let meta_path = dir.join(format!("{nonce}.session.json"));
    let consumed_path = dir.join(format!("{nonce}.consumed"));
    let req_path = dir.join(format!("{nonce}.request.json"));
    let dec_path = dir.join(format!("{nonce}.decision.json"));

    let meta_raw = match fs::read_to_string(&meta_path) {
        Ok(s) => s,
        Err(_) => {
            println!(r#"{{"ok":false,"error":"Pairing session not found or expired"}}"#);
            return ExitCode::from(1);
        }
    };
    let meta: PairingSessionMeta = match serde_json::from_str(&meta_raw) {
        Ok(m) => m,
        Err(_) => return ExitCode::from(1),
    };
    if now_unix_secs() > meta.expires_at {
        println!(r#"{{"ok":false,"error":"Pairing session expired"}}"#);
        return ExitCode::from(1);
    }

    // Strict single-use enforcement via atomic O_CREAT | O_EXCL marker!
    let marker = OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(&consumed_path);
    if marker.is_err() {
        println!(r#"{{"ok":false,"error":"Pairing session already consumed"}}"#);
        return ExitCode::from(1);
    }
    let _ = fs::set_permissions(&consumed_path, fs::Permissions::from_mode(0o600));

    let bytes = match read_bounded_stdin() {
        Ok(b) => b,
        Err(e) => {
            println!("{}", serde_json::json!({"ok": false, "error": e}));
            return ExitCode::from(1);
        }
    };
    let req: EnrollRequest = match serde_json::from_slice(&bytes) {
        Ok(r) => r,
        Err(e) => {
            println!("{}", serde_json::json!({"ok": false, "error": format!("invalid JSON: {e}")}));
            return ExitCode::from(1);
        }
    };
    let canonical_pubkey = match canonicalize_ed25519_pubkey(&req.ssh_pubkey) {
        Ok(k) => k,
        Err(e) => {
            println!("{}", serde_json::json!({"ok": false, "error": e}));
            return ExitCode::from(1);
        }
    };
    let platform = match req.platform.as_str() {
        "ios" | "android" => req.platform.clone(),
        _ => "mobile".to_string(),
    };
    let device_name = {
        let s = sanitize_display_name(&req.device_name);
        if s.is_empty() {
            format!("rawtty-{platform}")
        } else {
            s
        }
    };

    let pending = PendingEnrollFile {
        nonce: nonce.to_string(),
        device_name,
        platform,
        ssh_pubkey: canonical_pubkey,
        push_pubkey_b64: req.push_pubkey_b64.filter(|s| !s.trim().is_empty()),
        push_token: req.push_token.filter(|s| !s.trim().is_empty()),
        push_device_id: req.push_device_id.filter(|s| !s.trim().is_empty()),
    };
    if let Ok(encoded) = serde_json::to_vec(&pending) {
        let _ = atomic_write_0600(&req_path, &encoded);
    }

    // Wait for host CLI `rawtty pair` SAS confirmation decision until session expires.
    let deadline = Instant::now() + Duration::from_secs(120);
    while Instant::now() < deadline && now_unix_secs() <= meta.expires_at + 15 {
        if let Ok(raw) = fs::read_to_string(&dec_path) {
            if let Ok(dec) = serde_json::from_str::<EnrollDecision>(&raw) {
                let out = serde_json::json!({
                    "ok": dec.approved,
                    "device_id": dec.device_id,
                    "host_id": dec.host_id,
                    "push_enrolled": dec.push_enrolled.unwrap_or(false),
                    "error": if dec.approved { serde_json::Value::Null } else { serde_json::Value::String(dec.message.unwrap_or_else(|| "Rejected on host".into())) },
                });
                println!("{out}");
                let _ = io::stdout().flush();
                return if dec.approved {
                    ExitCode::SUCCESS
                } else {
                    ExitCode::from(1)
                };
            }
        }
        thread::sleep(Duration::from_millis(150));
    }

    println!(r#"{{"ok":false,"error":"Timed out waiting for host SAS confirmation"}}"#);
    ExitCode::from(1)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(|s| s.as_str()) {
        Some("--device") => match args.get(2) {
            Some(id) => run_device_mode(id),
            None => {
                eprintln!("Usage: rawtty-gate --device <device_id>");
                ExitCode::from(2)
            }
        },
        Some("enroll") => match args.get(2) {
            Some(nonce) => run_enroll_mode(nonce),
            None => {
                eprintln!("Usage: rawtty-gate enroll <nonce>");
                ExitCode::from(2)
            }
        },
        _ => {
            eprintln!("Usage: rawtty-gate --device <id> | enroll <nonce>");
            ExitCode::from(2)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::parse_tunnel_port;

    #[test]
    fn tunnel_accepts_only_a_plain_unprivileged_port() {
        assert_eq!(parse_tunnel_port("tunnel 1024"), Some(1024));
        assert_eq!(parse_tunnel_port("tunnel 65535"), Some(65535));
        for refused in [
            "tunnel", "tunnel ", "tunnel 1023", "tunnel 65536", "tunnel 03000", "tunnel +3000",
            "tunnel -3000", "tunnel  3000", " tunnel 3000", "tunnel 3000 ", "tunnel 3000\n",
            "tunnel\t3000", "tunnel 3000;id", "tunnel 3000 example.com", "tunnel 127.0.0.1:3000",
            "tunnel \u{0663}000", "TUNNEL 3000",
        ] {
            assert_eq!(parse_tunnel_port(refused), None, "{refused:?}");
        }
    }
}
