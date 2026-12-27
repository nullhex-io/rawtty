//! Safe, locked, atomic `~/.ssh/authorized_keys` editor and OpenSSH Ed25519 validator.
//!
//! Security invariants:
//! - Rejects any control characters, newlines, or embedded SSH options in keys or device IDs.
//! - Re-serializes exactly one validated `ssh-ed25519` public key.
//! - Never modifies or deletes lines not owned by `rawtty`.
//! - Uses an exclusive sidecar `flock`, writes a `.bak` backup, refuses symlink clobber,
//!   preserves `0600` permissions + trailing newline, fsyncs file & directory, and re-parses.

use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const RAWTTY_TAG_PREFIX: &str = "rawtty:";
pub const RAWTTY_BOOTSTRAP_PREFIX: &str = "rawtty:bootstrap:";

pub fn validate_device_id(id: &str) -> Result<(), String> {
    if id.is_empty() || id.len() > 64 {
        return Err("device_id must be 1..=64 chars".into());
    }
    if !id
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return Err("device_id contains invalid characters".into());
    }
    Ok(())
}

pub fn sanitize_display_name(name: &str) -> String {
    name.chars()
        .filter(|c| {
            !c.is_control()
                && !matches!(
                    *c,
                    '\u{200B}'..='\u{200F}'
                        | '\u{202A}'..='\u{202E}'
                        | '\u{2060}'..='\u{206F}'
                        | '\u{FEFF}'
                )
        })
        .take(64)
        .collect::<String>()
        .trim()
        .to_string()
}

/// Validates and canonicalizes a single OpenSSH `ssh-ed25519` public key line,
/// stripping any user-supplied comment or options and returning `ssh-ed25519 <base64>`.
pub fn canonicalize_ed25519_pubkey(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.contains('\n') || trimmed.contains('\r') || trimmed.chars().any(|c| c.is_control()) {
        return Err("Public key must be a single line without control characters".into());
    }
    let mut parts = trimmed.split_whitespace();
    let alg = parts.next().ok_or("Empty public key")?;
    let key_b64 = parts.next().ok_or("Missing base64 key blob")?;
    if alg != "ssh-ed25519" {
        return Err(format!("Only ssh-ed25519 keys are accepted (got '{alg}')"));
    }
    // Validate base64 and OpenSSH Ed25519 wire structure via russh::keys::PublicKey.
    let canonical = format!("{alg} {key_b64}");
    russh::keys::PublicKey::from_openssh(&canonical)
        .map_err(|e| format!("Invalid Ed25519 OpenSSH public key: {e}"))?;
    Ok(canonical)
}

/// Format a UNIX epoch seconds timestamp as OpenSSH `expiry-time="YYYYMMDDHHMMSS"`
/// in the host's local timezone (matching sshd's `authorized_keys(5)` parser on all OpenSSH versions).
pub fn format_openssh_expiry_utc(epoch_secs: u64) -> String {
    let mut t = epoch_secs as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe {
        libc::localtime_r(&mut t, &mut tm);
    }
    format!(
        "{:04}{:02}{:02}{:02}{:02}{:02}",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec
    )
}

pub fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub struct FileLockGuard {
    _file: File,
}

pub fn acquire_exclusive_lock(lock_path: &Path) -> Result<FileLockGuard, String> {
    if let Some(parent) = lock_path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
    }
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .open(lock_path)
        .map_err(|e| format!("open lock {}: {e}", lock_path.display()))?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) };
    if rc != 0 {
        return Err(format!(
            "flock {} failed: {}",
            lock_path.display(),
            std::io::Error::last_os_error()
        ));
    }
    Ok(FileLockGuard { _file: file })
}

pub fn try_acquire_exclusive_lock(lock_path: &Path) -> Result<Option<FileLockGuard>, String> {
    if let Some(parent) = lock_path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
    }
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .open(lock_path)
        .map_err(|e| format!("open lock {}: {e}", lock_path.display()))?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::EWOULDBLOCK) {
            return Ok(None);
        }
        return Err(format!("flock {} failed: {err}", lock_path.display()));
    }
    Ok(Some(FileLockGuard { _file: file }))
}

fn ensure_ssh_dir_safe(auth_keys_path: &Path) -> Result<PathBuf, String> {
    let ssh_dir = auth_keys_path
        .parent()
        .ok_or("Invalid authorized_keys path")?;
    if !ssh_dir.exists() {
        fs::create_dir_all(ssh_dir).map_err(|e| format!("create {}: {e}", ssh_dir.display()))?;
        let _ = fs::set_permissions(ssh_dir, fs::Permissions::from_mode(0o700));
    }
    if auth_keys_path.exists() {
        let meta = fs::symlink_metadata(auth_keys_path)
            .map_err(|e| format!("stat {}: {e}", auth_keys_path.display()))?;
        if meta.file_type().is_symlink() {
            return Err(format!(
                "{} is a symlink (externally managed); refusing to overwrite automatically",
                auth_keys_path.display()
            ));
        }
    }
    Ok(ssh_dir.to_path_buf())
}

fn atomic_replace_authorized_keys(
    auth_keys_path: &Path,
    new_lines: &[Vec<u8>],
) -> Result<(), String> {
    let ssh_dir = ensure_ssh_dir_safe(auth_keys_path)?;
    let mut content = Vec::new();
    for line in new_lines {
        content.extend_from_slice(line);
        content.push(b'\n');
    }

    // Write backup if file already exists
    if auth_keys_path.exists() {
        let bak_path = ssh_dir.join("authorized_keys.rawtty.bak");
        let existing = fs::read(auth_keys_path)
            .map_err(|e| format!("read backup source {}: {e}", auth_keys_path.display()))?;
        let mut bak = OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(&bak_path)
            .map_err(|e| format!("open backup {}: {e}", bak_path.display()))?;
        let _ = fs::set_permissions(&bak_path, fs::Permissions::from_mode(0o600));
        bak.write_all(&existing)
            .and_then(|_| bak.sync_all())
            .map_err(|e| format!("write backup: {e}"))?;
    }

    let tmp_path = ssh_dir.join(format!(".authorized_keys.rawtty.tmp.{}", std::process::id()));
    {
        let mut f = OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(&tmp_path)
            .map_err(|e| format!("create tmp {}: {e}", tmp_path.display()))?;
        fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600))
            .map_err(|e| format!("chmod tmp: {e}"))?;
        f.write_all(&content)
            .and_then(|_| f.sync_all())
            .map_err(|e| format!("write/fsync tmp: {e}"))?;
    }

    // Read back before swapping into place. Our own lines were validated when formatted.
    if fs::read(&tmp_path).map_err(|e| format!("re-read tmp: {e}"))? != content {
        let _ = fs::remove_file(&tmp_path);
        return Err("Verification failed: the written authorized_keys does not read back".into());
    }

    fs::rename(&tmp_path, auth_keys_path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("atomic rename to {}: {e}", auth_keys_path.display())
    })?;
    if let Ok(dir) = File::open(&ssh_dir) {
        let _ = dir.sync_all();
    }
    Ok(())
}

/// The lines as bytes: a foreign line need not be UTF-8, and is written back as it was.
fn read_existing_lines(auth_keys_path: &Path) -> Result<Vec<Vec<u8>>, String> {
    if !auth_keys_path.exists() {
        return Ok(Vec::new());
    }
    let raw = fs::read(auth_keys_path)
        .map_err(|e| format!("read {}: {e}", auth_keys_path.display()))?;
    if raw.is_empty() {
        return Ok(Vec::new());
    }
    let body = raw.strip_suffix(b"\n").unwrap_or(&raw);
    Ok(body.split(|b| *b == b'\n').map(<[u8]>::to_vec).collect())
}

/// Builds a forced-command `authorized_keys` line for a permanent paired device.
pub fn format_permanent_key_line(
    gate_path: &str,
    device_id: &str,
    canonical_pubkey: &str,
) -> Result<String, String> {
    validate_device_id(device_id)?;
    let pubkey = canonicalize_ed25519_pubkey(canonical_pubkey)?;
    if gate_path.contains(['"', '\'', '\n', '\r']) {
        return Err("Invalid gate_path".into());
    }
    // Single quotes: sshd hands the command to the user's shell, which would split the path.
    Ok(format!(
        "command=\"'{gate_path}' --device {device_id}\",restrict {pubkey} {RAWTTY_TAG_PREFIX}{device_id}"
    ))
}

/// Builds a short-lived bootstrap `authorized_keys` line with OpenSSH `expiry-time`.
pub fn format_bootstrap_key_line(
    gate_path: &str,
    nonce: &str,
    expires_unix_secs: u64,
    canonical_pubkey: &str,
) -> Result<String, String> {
    if gate_path.contains(['"', '\'', '\n', '\r', '\\']) {
        return Err("Invalid gate_path".into());
    }
    validate_device_id(nonce)?;
    let pubkey = canonicalize_ed25519_pubkey(canonical_pubkey)?;
    let expiry = format_openssh_expiry_utc(expires_unix_secs);
    Ok(format!(
        "command=\"'{gate_path}' enroll {nonce}\",restrict,expiry-time=\"{expiry}\" {pubkey} {RAWTTY_BOOTSTRAP_PREFIX}{nonce}"
    ))
}

/// Atomically inserts or replaces a `rawtty:<device_id>` entry in `authorized_keys`.
pub fn upsert_tagged_key(
    auth_keys_path: &Path,
    lock_path: &Path,
    tag: &str,
    new_line: String,
) -> Result<(), String> {
    let _lock = acquire_exclusive_lock(lock_path)?;
    let mut lines = read_existing_lines(auth_keys_path)?;
    let suffix = format!(" {tag}");
    lines.retain(|l| !String::from_utf8_lossy(l).trim_end().ends_with(&suffix));
    lines.push(new_line.into_bytes());
    atomic_replace_authorized_keys(auth_keys_path, &lines)
}

/// Atomically removes all lines matching either `rawtty:<device_id>` tag OR exact pubkey blob.
pub fn remove_device_keys(
    auth_keys_path: &Path,
    lock_path: &Path,
    device_id: &str,
    canonical_pubkey: Option<&str>,
) -> Result<usize, String> {
    let _lock = acquire_exclusive_lock(lock_path)?;
    let mut lines = read_existing_lines(auth_keys_path)?;
    let before = lines.len();
    let tag_suffix = format!(" {RAWTTY_TAG_PREFIX}{device_id}");
    let key_blob = canonical_pubkey.and_then(|k| k.split_whitespace().nth(1));
    lines.retain(|l| {
        let l = String::from_utf8_lossy(l);
        let t = l.trim_end();
        if t.ends_with(&tag_suffix) {
            return false;
        }
        if let Some(blob) = key_blob {
            if l.contains(blob) && l.contains(RAWTTY_TAG_PREFIX) {
                return false;
            }
        }
        true
    });
    let removed = before - lines.len();
    if removed > 0 {
        atomic_replace_authorized_keys(auth_keys_path, &lines)?;
    }
    Ok(removed)
}

/// Sweeps stale `rawtty:bootstrap:*` lines. When `specific_nonce` is `None`, only removes
/// nonces whose pairing session metadata is missing or expired (so concurrent `rawtty pair`
/// sessions are never broken).
pub fn sweep_bootstrap_keys(
    auth_keys_path: &Path,
    lock_path: &Path,
    specific_nonce: Option<&str>,
    pairing_dir: Option<&Path>,
) -> Result<usize, String> {
    let _lock = acquire_exclusive_lock(lock_path)?;
    if !auth_keys_path.exists() {
        return Ok(0);
    }
    let now = now_unix_secs();
    let mut lines = read_existing_lines(auth_keys_path)?;
    let before = lines.len();
    lines.retain(|l| match specific_nonce {
        Some(n) => !String::from_utf8_lossy(l)
            .trim_end()
            .ends_with(&format!(" {RAWTTY_BOOTSTRAP_PREFIX}{n}")),
        None => {
            let line = String::from_utf8_lossy(l);
            let trimmed = line.trim_end();
            let Some(pos) = trimmed.rfind(RAWTTY_BOOTSTRAP_PREFIX) else {
                return true;
            };
            let nonce = &trimmed[pos + RAWTTY_BOOTSTRAP_PREFIX.len()..];
            if nonce.is_empty() || nonce.contains(char::is_whitespace) {
                return false;
            }
            if let Some(pdir) = pairing_dir {
                let meta_path = pdir.join(format!("{nonce}.session.json"));
                if let Ok(raw) = fs::read_to_string(&meta_path) {
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw) {
                        if let Some(exp) = val.get("expires_at").and_then(|v| v.as_u64()) {
                            if now <= exp + 30 {
                                // Still active in another `rawtty pair` invocation.
                                return true;
                            }
                        }
                    }
                }
            }
            false
        }
    });
    let removed = before - lines.len();
    if removed > 0 {
        atomic_replace_authorized_keys(auth_keys_path, &lines)?;
    }
    Ok(removed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rand_core::RngCore;
    use russh::keys::ssh_key::private::Ed25519Keypair;
    use russh::keys::PrivateKey;

    #[test]
    fn authorized_keys_upsert_rejects_injection_and_preserves_existing_keys() {
        let dir = std::env::temp_dir().join(format!("rawtty-ak-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let ak = dir.join("authorized_keys");
        let lock = dir.join("ak.lock");
        // Lines of the user's own: a comment in Latin-1, and one that names our tag.
        let own = b"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMattRealKey matt@caf\xe9\n# rawtty: my phones\n";
        fs::write(&ak, own).unwrap();

        let mut seed = [0u8; 32];
        rand_core::OsRng.fill_bytes(&mut seed);
        let kp = PrivateKey::from(Ed25519Keypair::from_seed(&seed));
        let pub_str = kp.public_key().to_openssh().unwrap();

        // Newline injection attempt must fail.
        assert!(canonicalize_ed25519_pubkey(&format!("{pub_str}\nssh-ed25519 evil")).is_err());
        assert!(validate_device_id("../evil").is_err());

        let line = format_permanent_key_line("/home/u/My Tools/rawtty-gate", "dev-01", &pub_str)
            .unwrap();
        assert!(line.starts_with("command=\"'/home/u/My Tools/rawtty-gate' --device dev-01\","));
        upsert_tagged_key(&ak, &lock, "rawtty:dev-01", line).unwrap();

        let after = fs::read(&ak).unwrap();
        assert!(after.starts_with(own));
        assert!(String::from_utf8_lossy(&after).ends_with(" rawtty:dev-01\n"));

        let removed = remove_device_keys(&ak, &lock, "dev-01", Some(&pub_str)).unwrap();
        assert_eq!(removed, 1);
        assert_eq!(fs::read(&ak).unwrap(), own);
        let _ = fs::remove_dir_all(&dir);
    }
}
