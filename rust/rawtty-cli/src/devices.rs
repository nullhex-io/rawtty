//! Host-side device registry (`~/.config/rawtty/devices.json`), relay sealing config,
//! active `rawtty-gate` session leases (for real revocation), and atomic file helpers.

use crate::auth_keys::{acquire_exclusive_lock, now_unix_secs};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnrolledDevice {
    pub device_id: String,
    pub device_name: String,
    pub platform: String,
    pub ssh_pubkey: String,
    pub ssh_fingerprint: String,
    #[serde(default)]
    pub push_pubkey_b64: Option<String>,
    #[serde(default)]
    pub push_device_id: Option<String>,
    #[serde(default)]
    pub sealed_handle: Option<String>,
    #[serde(default)]
    pub push_disabled: bool,
    pub created_at: u64,
    #[serde(default)]
    pub last_push_update: Option<u64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DevicesFile {
    #[serde(default = "default_schema_v1")]
    pub schema_version: u32,
    #[serde(default)]
    pub host_id: String,
    #[serde(default)]
    pub devices: Vec<EnrolledDevice>,
}

fn default_schema_v1() -> u32 {
    1
}

#[derive(Debug, Clone, Default)]
pub struct RelayConfig {
    pub relay_url: String,
    pub seal_token: String,
}

pub fn config_dir() -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        if !xdg.trim().is_empty() {
            return PathBuf::from(xdg).join("rawtty");
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
    PathBuf::from(home).join(".config").join("rawtty")
}

pub fn devices_path() -> PathBuf {
    config_dir().join("devices.json")
}

pub fn lock_path() -> PathBuf {
    config_dir().join("rawtty.lock")
}

pub fn sessions_dir() -> PathBuf {
    config_dir().join("sessions")
}

pub fn pairing_dir() -> PathBuf {
    config_dir().join("pairing")
}

pub fn authorized_keys_path() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
    PathBuf::from(home).join(".ssh").join("authorized_keys")
}

pub fn atomic_write_0600(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let parent = path.parent().ok_or("invalid path")?;
    fs::create_dir_all(parent).map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
    let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    let tmp = parent.join(format!(
        ".{}.tmp.{}",
        path.file_name().and_then(|n| n.to_str()).unwrap_or("file"),
        std::process::id()
    ));
    {
        let mut f = OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(&tmp)
            .map_err(|e| format!("open tmp {}: {e}", tmp.display()))?;
        fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600))
            .map_err(|e| format!("chmod tmp: {e}"))?;
        f.write_all(bytes)
            .and_then(|_| f.sync_all())
            .map_err(|e| format!("write/sync tmp: {e}"))?;
    }
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("rename {}: {e}", path.display())
    })?;
    if let Ok(dir) = File::open(parent) {
        let _ = dir.sync_all();
    }
    Ok(())
}

pub fn load_devices() -> Result<DevicesFile, String> {
    let path = devices_path();
    if !path.exists() {
        return Ok(DevicesFile {
            schema_version: 1,
            host_id: rawtty_crypto::generate_random_b64url(12),
            devices: Vec::new(),
        });
    }
    let raw = fs::read_to_string(&path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let mut parsed: DevicesFile =
        serde_json::from_str(&raw).map_err(|e| format!("parse {}: {e}", path.display()))?;
    if parsed.host_id.is_empty() {
        parsed.host_id = rawtty_crypto::generate_random_b64url(12);
    }
    Ok(parsed)
}

pub fn save_devices_locked(df: &DevicesFile) -> Result<(), String> {
    let bytes = serde_json::to_vec_pretty(df).map_err(|e| format!("encode devices.json: {e}"))?;
    atomic_write_0600(&devices_path(), &bytes)
}

pub fn upsert_device(dev: EnrolledDevice) -> Result<DevicesFile, String> {
    let _lock = acquire_exclusive_lock(&lock_path())?;
    let mut df = load_devices()?;
    df.devices.retain(|d| d.device_id != dev.device_id);
    df.devices.push(dev);
    save_devices_locked(&df)?;
    Ok(df)
}

pub fn remove_device_record(device_id: &str) -> Result<Option<EnrolledDevice>, String> {
    let _lock = acquire_exclusive_lock(&lock_path())?;
    let mut df = load_devices()?;
    let mut removed = None;
    df.devices.retain(|d| {
        if d.device_id == device_id {
            removed = Some(d.clone());
            false
        } else {
            true
        }
    });
    if removed.is_some() {
        save_devices_locked(&df)?;
    }
    Ok(removed)
}

pub fn mark_device_push_disabled(device_id: &str, expected_handle: &str) -> Result<(), String> {
    let _lock = acquire_exclusive_lock(&lock_path())?;
    let mut df = load_devices()?;
    let mut changed = false;
    for d in &mut df.devices {
        if d.device_id == device_id && d.sealed_handle.as_deref() == Some(expected_handle) {
            d.push_disabled = true;
            d.sealed_handle = None;
            changed = true;
        }
    }
    if changed {
        save_devices_locked(&df)?;
    }
    Ok(())
}

/// Loads host-only relay config from env vars or `~/.config/rawtty/relay.env`
/// (with fallback to `~/.app-store/private_keys/rawtty-push-spike.env` if present).
pub fn load_relay_config(
    override_url: Option<&str>,
    override_token: Option<&str>,
) -> RelayConfig {
    let mut map = HashMap::<String, String>::new();
    let home = std::env::var("HOME").unwrap_or_default();
    let candidates = [
        config_dir().join("relay.env"),
        PathBuf::from(home).join(".app-store/private_keys/rawtty-push-spike.env"),
    ];
    for p in candidates {
        if let Ok(content) = fs::read_to_string(&p) {
            for line in content.lines() {
                let l = line.trim().strip_prefix("export ").unwrap_or(line.trim());
                if l.is_empty() || l.starts_with('#') {
                    continue;
                }
                if let Some((k, v)) = l.split_once('=') {
                    let clean_v = v.trim().trim_matches('"').trim_matches('\'').to_string();
                    map.entry(k.trim().to_string()).or_insert(clean_v);
                }
            }
        }
    }
    let relay_url = override_url
        .map(|s| s.to_string())
        .or_else(|| std::env::var("RAWTTY_RELAY_URL").ok())
        .or_else(|| std::env::var("RELAY_URL").ok())
        .or_else(|| map.get("RAWTTY_RELAY_URL").cloned())
        .or_else(|| map.get("RELAY_URL").cloned())
        .unwrap_or_default();
    let seal_token = override_token
        .map(|s| s.to_string())
        .or_else(|| std::env::var("RAWTTY_SEAL_TOKEN").ok())
        .or_else(|| map.get("RAWTTY_SEAL_TOKEN").cloned())
        .unwrap_or_default();
    RelayConfig {
        relay_url: relay_url.trim_end_matches('/').to_string(),
        seal_token: seal_token.trim().to_string(),
    }
}

/// Seals a device's raw APNs/FCM token directly from the host against `POST /v1/seal`
/// so `RAWTTY_SEAL_TOKEN` NEVER enters QR codes or mobile storage.
pub fn seal_push_token_host_side(
    relay: &RelayConfig,
    platform: &str,
    push_token: &str,
    device_id: &str,
) -> Result<String, String> {
    if relay.relay_url.is_empty() || relay.seal_token.is_empty() {
        return Err("Relay URL or RAWTTY_SEAL_TOKEN not configured on host".into());
    }
    if !relay.relay_url.starts_with("https://") {
        return Err("Relay URL must use https://".into());
    }
    let url = format!("{}/v1/seal", relay.relay_url);
    let resp = ureq::post(&url)
        .timeout(Duration::from_secs(10))
        .set("Authorization", &format!("Bearer {}", relay.seal_token))
        .send_json(serde_json::json!({
            "platform": platform,
            "push_token": push_token,
            "device_id": device_id,
        }))
        .map_err(|e| format!("POST /v1/seal failed: {e}"))?;
    let val: serde_json::Value = resp
        .into_json()
        .map_err(|e| format!("Parse /v1/seal reply failed: {e}"))?;
    val.get("handle")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "Relay /v1/seal returned empty handle".into())
}

// =============================================================================
// Active Session Leases (for real immediate revocation of live SSH sessions)
// =============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionLease {
    pub device_id: String,
    pub pid: i32,
    #[serde(default)]
    pub child_pgid: Option<i32>,
    /// A `tunnel` rather than a `connect` session. Leases written before tunnels lack it.
    #[serde(default)]
    pub tunnel: bool,
    pub started_at: u64,
}

pub fn write_session_lease(
    device_id: &str,
    pid: i32,
    child_pgid: Option<i32>,
    tunnel: bool,
) -> Result<PathBuf, String> {
    let dir = sessions_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("mkdir {}: {e}", dir.display()))?;
    let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
    let p = dir.join(format!("{device_id}.{pid}.json"));
    let lease = SessionLease {
        device_id: device_id.to_string(),
        pid,
        child_pgid,
        tunnel,
        started_at: now_unix_secs(),
    };
    let bytes = serde_json::to_vec(&lease).map_err(|e| e.to_string())?;
    atomic_write_0600(&p, &bytes)?;
    Ok(p)
}

fn pid_looks_like_rawtty_session(pid: i32) -> bool {
    if pid <= 1 {
        return false;
    }
    // Verify the program behind the PID is rawtty-gate or herdr-core, so a stale lease whose PID
    // was recycled never signals an unrelated process. macOS has no /proc.
    #[cfg(target_os = "macos")]
    {
        let mut path = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        let len = unsafe { libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32) };
        let path = String::from_utf8_lossy(&path[..len.max(0) as usize]);
        if path.ends_with("/rawtty-gate") || path.ends_with("/herdr-core") {
            return true;
        }
    }
    let proc_dir = PathBuf::from(format!("/proc/{pid}"));
    if !proc_dir.exists() {
        return false;
    }
    if let Ok(exe) = fs::read_link(proc_dir.join("exe")) {
        let s = exe.to_string_lossy();
        if s.contains("rawtty-gate") || s.contains("herdr-core") {
            return true;
        }
    }
    if let Ok(cmdline) = fs::read(proc_dir.join("cmdline")) {
        let s = String::from_utf8_lossy(&cmdline);
        if s.contains("rawtty-gate") || s.contains("herdr-core") {
            return true;
        }
    }
    false
}

/// Tunnels of this device whose process is still running, the caller's own included.
pub fn live_tunnel_count(device_id: &str) -> usize {
    let Ok(entries) = fs::read_dir(sessions_dir()) else {
        return 0;
    };
    entries
        .flatten()
        .filter_map(|entry| fs::read_to_string(entry.path()).ok())
        .filter_map(|raw| serde_json::from_str::<SessionLease>(&raw).ok())
        .filter(|l| l.tunnel && l.device_id == device_id && pid_looks_like_rawtty_session(l.pid))
        .count()
}

pub fn terminate_device_sessions(device_id: &str) -> usize {
    let dir = sessions_dir();
    let Ok(entries) = fs::read_dir(&dir) else {
        return 0;
    };
    let mut killed = 0usize;
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };
        let Ok(lease) = serde_json::from_str::<SessionLease>(&raw) else {
            continue;
        };
        if lease.device_id == device_id && lease.pid > 1 {
            let mut hit = false;
            // First terminate child process group (herdr-core connect) so sshd closes the channel immediately.
            if let Some(pgid) = lease.child_pgid {
                if pgid > 1 && pid_looks_like_rawtty_session(pgid) {
                    unsafe {
                        if libc::kill(-pgid, libc::SIGTERM) == 0 {
                            hit = true;
                        }
                    }
                }
            }
            if pid_looks_like_rawtty_session(lease.pid) {
                unsafe {
                    if libc::kill(lease.pid, libc::SIGTERM) == 0 {
                        hit = true;
                    }
                }
            }
            if hit {
                killed += 1;
            }
            let _ = fs::remove_file(&path);
        }
    }
    killed
}
