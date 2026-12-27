//! Direct `russh` SSH transport with Happy Eyeballs LAN/Tailscale route racing,
//! strict host-key pinning, interactive TOFU probing, and Ed25519 key generation.

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rand_core::{OsRng, RngCore};
use russh::client::{self, AuthResult, Config, Handle, Handler};
use russh::keys::ssh_key::private::Ed25519Keypair;
use russh::keys::{
    decode_secret_key, HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKeyOrCertificate,
};
use russh::ChannelStream;
use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use thiserror::Error;
use tokio::net::TcpStream;
use tokio::task::JoinSet;
use tokio::time::timeout;
use zeroize::Zeroizing;

pub const DEFAULT_HERDR_COMMAND: &str = "~/.local/bin/herdr-core connect";
pub(crate) const CONNECT_TIMEOUT: Duration = Duration::from_secs(6);
const HAPPY_EYEBALLS_STAGGER: Duration = Duration::from_millis(250);
const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(20);
const KEEPALIVE_MAX_MISSED: usize = 2;

#[derive(Debug, Clone)]
pub struct HostConfig {
    /// Ordered list of `host:port` or `host` routes (e.g. LAN first, Tailscale second).
    pub routes: Vec<String>,
    pub username: String,
    pub private_key_pem: String,
    pub passphrase: Option<String>,
    /// Expected server host key SHA-256 fingerprint(s), comma-separated (e.g. `SHA256:...`).
    pub expected_host_key_sha256: Option<String>,
    /// Remote command to exec (defaults to `~/.local/bin/herdr-core connect`).
    pub remote_command: String,
}

#[derive(Debug, Clone)]
pub struct GeneratedSshKeypair {
    pub private_key_pem: String,
    pub public_key_openssh: String,
    pub fingerprint_sha256: String,
}

#[derive(Debug, Clone)]
pub struct ProbedRouteKey {
    pub route: String,
    pub fingerprint_sha256: String,
    pub key_type: String,
    pub error: Option<String>,
}

#[derive(Debug, Error, Clone)]
pub enum SshConnectError {
    #[error("Host key mismatch on {route}: expected {expected}, server presented {actual}")]
    HostKeyMismatch {
        route: String,
        expected: String,
        actual: String,
    },
    #[error("Host key on {route} is not pinned (server presented {actual})")]
    UnpinnedHostKey { route: String, actual: String },
    #[error("SSH authentication rejected: {0}")]
    AuthFailed(String),
    #[error("{0}")]
    Transient(String),
}

impl HostConfig {
    pub fn normalized_routes(&self) -> Vec<String> {
        normalize_routes(&self.routes)
    }

    pub fn effective_command(&self) -> &str {
        let cmd = self.remote_command.trim();
        if cmd.is_empty() {
            DEFAULT_HERDR_COMMAND
        } else {
            cmd
        }
    }
}

pub fn normalize_routes(routes: &[String]) -> Vec<String> {
    use std::net::{IpAddr, SocketAddr};
    routes
        .iter()
        .map(|r| r.trim())
        .filter(|r| !r.is_empty())
        .map(|r| {
            if r.parse::<SocketAddr>().is_ok() {
                r.to_string()
            } else if let Ok(ip) = r.parse::<IpAddr>() {
                match ip {
                    IpAddr::V4(_) => format!("{ip}:22"),
                    IpAddr::V6(_) => format!("[{ip}]:22"),
                }
            } else if r.starts_with('[') && r.contains("]:") {
                r.to_string()
            } else if r.starts_with('[') && r.ends_with(']') {
                format!("{r}:22")
            } else if r.contains(':') {
                r.to_string()
            } else {
                format!("{r}:22")
            }
        })
        .collect()
}

/// Generate a fresh Ed25519 SSH keypair formatted as OpenSSH PEM + single-line pubkey.
pub fn generate_ed25519_keypair(comment: &str) -> Result<GeneratedSshKeypair, String> {
    let mut seed = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(&mut *seed);
    let key = PrivateKey::from(Ed25519Keypair::from_seed(&seed));
    let pem = Zeroizing::new(
        key.to_openssh(russh::keys::ssh_key::LineEnding::LF)
            .map_err(|e| format!("OpenSSH PEM encode failed: {e}"))?,
    );
    let clean_comment: String = comment
        .chars()
        .filter(|c| !c.is_control() && *c != '\r' && *c != '\n')
        .take(64)
        .collect();
    let pub_key = key.public_key();
    let base_pub = pub_key
        .to_openssh()
        .map_err(|e| format!("OpenSSH pubkey encode failed: {e}"))?;
    let public_key_openssh = if clean_comment.is_empty() {
        base_pub
    } else {
        format!("{base_pub} {clean_comment}")
    };
    let fingerprint_sha256 = pub_key.fingerprint(HashAlg::Sha256).to_string();
    Ok(GeneratedSshKeypair {
        private_key_pem: pem.to_string(),
        public_key_openssh,
        fingerprint_sha256,
    })
}

fn normalize_fp(fp: &str) -> &str {
    let t = fp.trim();
    t.strip_prefix("SHA256:").unwrap_or(t)
}

#[derive(Debug, Default)]
struct PinCheckOutcome {
    presented_fp: Option<String>,
    mismatch: bool,
    unpinned: bool,
}

pub struct RawttySshHandler {
    expected_pins: Vec<String>,
    allow_unpinned: bool,
    outcome: Arc<Mutex<PinCheckOutcome>>,
}

impl Handler for RawttySshHandler {
    type Error = russh::Error;

    fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> impl Future<Output = Result<bool, Self::Error>> + Send {
        let actual = match server_public_key {
            PublicKeyOrCertificate::PublicKey { key, .. } => {
                key.fingerprint(HashAlg::Sha256).to_string()
            }
            PublicKeyOrCertificate::Certificate(cert) => {
                cert.public_key().fingerprint(HashAlg::Sha256).to_string()
            }
        };
        let pins = self.expected_pins.clone();
        let allow_unpinned = self.allow_unpinned;
        let outcome = Arc::clone(&self.outcome);
        async move {
            let norm_actual = normalize_fp(&actual);
            let mut guard = outcome.lock().unwrap_or_else(|e| e.into_inner());
            guard.presented_fp = Some(actual.clone());
            if pins.is_empty() {
                if allow_unpinned {
                    Ok(true)
                } else {
                    guard.unpinned = true;
                    Ok(false)
                }
            } else if pins.iter().any(|p| normalize_fp(p) == norm_actual) {
                Ok(true)
            } else {
                guard.mismatch = true;
                Ok(false)
            }
        }
    }
}

pub struct SshExecConnection {
    pub _handle: Handle<RawttySshHandler>,
    pub stream: ChannelStream<client::Msg>,
    pub route: String,
}

pub(crate) struct AuthenticatedHandle {
    pub(crate) handle: Handle<RawttySshHandler>,
    route: String,
}

fn parse_pins(expected: &Option<String>) -> Vec<String> {
    expected
        .as_deref()
        .unwrap_or("")
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect()
}

async fn authenticate_single_route(
    route: String,
    username: String,
    key: Arc<PrivateKey>,
    expected_pins: Vec<String>,
    allow_unpinned: bool,
) -> Result<AuthenticatedHandle, SshConnectError> {
    let tcp = timeout(CONNECT_TIMEOUT, TcpStream::connect(&route))
        .await
        .map_err(|_| SshConnectError::Transient(format!("{route}: TCP connect timed out")))?
        .map_err(|e| SshConnectError::Transient(format!("{route}: TCP connect failed: {e}")))?;
    let _ = tcp.set_nodelay(true);

    let cfg = Arc::new(Config {
        keepalive_interval: Some(KEEPALIVE_INTERVAL),
        keepalive_max: KEEPALIVE_MAX_MISSED,
        inactivity_timeout: None,
        ..Config::default()
    });
    let outcome = Arc::new(Mutex::new(PinCheckOutcome::default()));
    let handler = RawttySshHandler {
        expected_pins: expected_pins.clone(),
        allow_unpinned,
        outcome: Arc::clone(&outcome),
    };

    let mut handle = match timeout(CONNECT_TIMEOUT, client::connect_stream(cfg, tcp, handler)).await
    {
        Ok(Ok(h)) => h,
        Ok(Err(e)) => {
            let guard = outcome.lock().unwrap_or_else(|e| e.into_inner());
            if guard.mismatch {
                return Err(SshConnectError::HostKeyMismatch {
                    route,
                    expected: expected_pins.join(", "),
                    actual: guard
                        .presented_fp
                        .clone()
                        .unwrap_or_else(|| "<unknown>".into()),
                });
            }
            if guard.unpinned {
                return Err(SshConnectError::UnpinnedHostKey {
                    route,
                    actual: guard
                        .presented_fp
                        .clone()
                        .unwrap_or_else(|| "<unknown>".into()),
                });
            }
            return Err(SshConnectError::Transient(format!(
                "{route}: SSH handshake failed: {e}"
            )));
        }
        Err(_) => {
            return Err(SshConnectError::Transient(format!(
                "{route}: SSH handshake timed out"
            )));
        }
    };

    let hash_alg = handle
        .best_supported_rsa_hash()
        .await
        .ok()
        .flatten()
        .flatten();
    let key_with_alg = PrivateKeyWithHashAlg::new(key, hash_alg);
    let auth = timeout(
        CONNECT_TIMEOUT,
        handle.authenticate_publickey(username, key_with_alg),
    )
    .await
    .map_err(|_| SshConnectError::Transient(format!("{route}: SSH auth timed out")))?
    .map_err(|e| SshConnectError::Transient(format!("{route}: SSH auth error: {e}")))?;

    if !matches!(auth, AuthResult::Success) {
        return Err(SshConnectError::AuthFailed(format!(
            "{route}: SSH publickey auth rejected"
        )));
    }

    Ok(AuthenticatedHandle { handle, route })
}

pub(crate) fn decode_host_private_key(
    raw: &str,
    passphrase: Option<&str>,
) -> Result<PrivateKey, String> {
    let trimmed = raw.trim();
    if let Some(seed_b64) = trimmed.strip_prefix("seed:") {
        let bytes = URL_SAFE_NO_PAD
            .decode(seed_b64.trim())
            .map_err(|e| format!("Invalid Ed25519 seed base64url: {e}"))?;
        if bytes.len() != 32 {
            return Err(format!(
                "Invalid Ed25519 seed length (expected 32 bytes, got {})",
                bytes.len()
            ));
        }
        let mut seed = Zeroizing::new([0u8; 32]);
        seed.copy_from_slice(&bytes);
        return Ok(PrivateKey::from(Ed25519Keypair::from_seed(&seed)));
    }
    decode_secret_key(trimmed, passphrase).map_err(|e| e.to_string())
}

pub(crate) async fn connect_raced_auth(
    config: &HostConfig,
    allow_unpinned: bool,
) -> Result<AuthenticatedHandle, SshConnectError> {
    let routes = config.normalized_routes();
    if routes.is_empty() {
        return Err(SshConnectError::Transient("No SSH host routes provided".into()));
    }
    if config.username.trim().is_empty() {
        return Err(SshConnectError::Transient("SSH username is empty".into()));
    }

    let secret = decode_host_private_key(&config.private_key_pem, config.passphrase.as_deref())
        .map_err(|e| SshConnectError::AuthFailed(format!("Invalid SSH private key: {e}")))?;
    let key = Arc::new(secret);
    let username = config.username.trim().to_string();
    let pins = parse_pins(&config.expected_host_key_sha256);

    let mut set = JoinSet::new();
    for (idx, route) in routes.into_iter().enumerate() {
        let delay = HAPPY_EYEBALLS_STAGGER.saturating_mul(idx as u32);
        let u = username.clone();
        let k = Arc::clone(&key);
        let p = pins.clone();
        set.spawn(async move {
            if !delay.is_zero() {
                tokio::time::sleep(delay).await;
            }
            authenticate_single_route(route, u, k, p, allow_unpinned).await
        });
    }

    let mut host_key_err: Option<SshConnectError> = None;
    let mut auth_err: Option<SshConnectError> = None;
    let mut transient_msgs = Vec::new();

    while let Some(res) = set.join_next().await {
        match res {
            Ok(Ok(winner)) => {
                // Cancel all losing route handshakes BEFORE opening any exec channel!
                set.abort_all();
                return Ok(winner);
            }
            Ok(Err(e @ SshConnectError::HostKeyMismatch { .. })) => {
                host_key_err = Some(e);
            }
            Ok(Err(e @ SshConnectError::UnpinnedHostKey { .. })) => {
                if host_key_err.is_none() {
                    host_key_err = Some(e);
                }
            }
            Ok(Err(e @ SshConnectError::AuthFailed(_))) => {
                auth_err = Some(e);
            }
            Ok(Err(SshConnectError::Transient(msg))) => transient_msgs.push(msg),
            Err(e) => transient_msgs.push(format!("route task failed: {e}")),
        }
    }

    if let Some(e) = host_key_err {
        return Err(e);
    }
    if let Some(e) = auth_err {
        return Err(e);
    }
    Err(SshConnectError::Transient(format!(
        "All SSH routes failed: {}",
        transient_msgs.join(" | ")
    )))
}

/// Happy Eyeballs route racing (strict pin mode): races authentication across LAN + Tailscale,
/// aborts losing connections BEFORE opening a channel, then execs `remote_command` once.
pub async fn connect_raced_strict(config: &HostConfig) -> Result<SshExecConnection, SshConnectError> {
    let winner = connect_raced_auth(config, false).await?;
    open_exec_channel(winner, config.effective_command()).await
}

/// Strict-pin raced connection helper (never permits silent unpinned connections).
pub async fn connect_raced(config: &HostConfig) -> Result<SshExecConnection, String> {
    let winner = connect_raced_auth(config, false)
        .await
        .map_err(|e| e.to_string())?;
    open_exec_channel(winner, config.effective_command())
        .await
        .map_err(|e| e.to_string())
}

async fn open_exec_channel(
    winner: AuthenticatedHandle,
    remote_command: &str,
) -> Result<SshExecConnection, SshConnectError> {
    let route = winner.route;
    let channel = timeout(CONNECT_TIMEOUT, winner.handle.channel_open_session())
        .await
        .map_err(|_| SshConnectError::Transient(format!("{route}: open session channel timed out")))?
        .map_err(|e| SshConnectError::Transient(format!("{route}: open session channel failed: {e}")))?;

    timeout(CONNECT_TIMEOUT, channel.exec(true, remote_command))
        .await
        .map_err(|_| SshConnectError::Transient(format!("{route}: exec command timed out")))?
        .map_err(|e| SshConnectError::Transient(format!("{route}: exec command failed: {e}")))?;

    let stream = channel.into_stream();
    Ok(SshExecConnection {
        _handle: winner.handle,
        stream,
        route,
    })
}

/// Execute a one-shot SSH command with bounded stdin/stdout and explicit exit-status checking.
pub async fn exec_one_shot_stdin(
    config: &HostConfig,
    command: &str,
    stdin_payload: &[u8],
    exec_timeout: Duration,
) -> Result<String, SshConnectError> {
    const MAX_ONE_SHOT_STDOUT: usize = 64 * 1024;
    const MAX_ONE_SHOT_STDERR: usize = 8 * 1024;

    let winner = connect_raced_auth(config, false).await?;
    let route = winner.route;
    let mut channel = timeout(CONNECT_TIMEOUT, winner.handle.channel_open_session())
        .await
        .map_err(|_| SshConnectError::Transient(format!("{route}: open session channel timed out")))?
        .map_err(|e| SshConnectError::Transient(format!("{route}: open session channel failed: {e}")))?;

    timeout(CONNECT_TIMEOUT, channel.exec(true, command))
        .await
        .map_err(|_| SshConnectError::Transient(format!("{route}: remote exec timed out")))?
        .map_err(|e| SshConnectError::Transient(format!("{route}: remote exec failed: {e}")))?;

    if !stdin_payload.is_empty() {
        timeout(CONNECT_TIMEOUT, channel.data(stdin_payload))
            .await
            .map_err(|_| SshConnectError::Transient(format!("{route}: stdin write timed out")))?
            .map_err(|e| SshConnectError::Transient(format!("{route}: stdin write failed: {e}")))?;
        timeout(CONNECT_TIMEOUT, channel.eof())
            .await
            .map_err(|_| SshConnectError::Transient(format!("{route}: stdin EOF timed out")))?
            .map_err(|e| SshConnectError::Transient(format!("{route}: stdin EOF failed: {e}")))?;
    }

    let mut stdout_buf = Vec::new();
    let mut stderr_buf = Vec::new();
    let mut exit_code: Option<u32> = None;

    let read_res = timeout(exec_timeout, async {
        while let Some(msg) = channel.wait().await {
            match msg {
                russh::ChannelMsg::Data { data } => {
                    if stdout_buf.len().saturating_add(data.len()) > MAX_ONE_SHOT_STDOUT {
                        return Err("Remote command output exceeded 64 KiB limit".to_string());
                    }
                    stdout_buf.extend_from_slice(&data);
                }
                russh::ChannelMsg::ExtendedData { data, ext } if ext == 1 => {
                    let rem = MAX_ONE_SHOT_STDERR.saturating_sub(stderr_buf.len());
                    if rem > 0 {
                        stderr_buf.extend_from_slice(&data[..data.len().min(rem)]);
                    }
                }
                russh::ChannelMsg::ExitStatus { exit_status } => {
                    exit_code = Some(exit_status);
                }
                russh::ChannelMsg::Close => break,
                _ => {}
            }
        }
        Ok::<(), String>(())
    })
    .await;

    match read_res {
        Ok(Ok(())) => {
            let stdout_str = String::from_utf8_lossy(&stdout_buf).trim().to_string();
            let stderr_str = String::from_utf8_lossy(&stderr_buf).trim().to_string();
            if let Some(code) = exit_code {
                if code != 0 {
                    // Preserve structured JSON reply on stdout if present (e.g. {"ok":false,"error":...}).
                    if stdout_str.starts_with('{') {
                        return Ok(stdout_str);
                    }
                    let detail = if !stderr_str.is_empty() {
                        stderr_str
                    } else if !stdout_str.is_empty() {
                        stdout_str
                    } else {
                        format!("remote command exited with status {code}")
                    };
                    return Err(SshConnectError::Transient(format!("{route}: {detail}")));
                }
            }
            Ok(stdout_str)
        }
        Ok(Err(e)) => Err(SshConnectError::Transient(format!("{route}: {e}"))),
        Err(_) => Err(SshConnectError::Transient(format!(
            "{route}: timed out waiting for host response"
        ))),
    }
}

struct ProbeHandler {
    result: Arc<Mutex<Option<(String, String)>>>,
}

impl Handler for ProbeHandler {
    type Error = russh::Error;

    fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> impl Future<Output = Result<bool, Self::Error>> + Send {
        let (fp, ktype) = match server_public_key {
            PublicKeyOrCertificate::PublicKey { key, .. } => (
                key.fingerprint(HashAlg::Sha256).to_string(),
                key.algorithm().as_str().to_string(),
            ),
            PublicKeyOrCertificate::Certificate(cert) => (
                cert.public_key().fingerprint(HashAlg::Sha256).to_string(),
                cert.public_key().algorithm().as_str().to_string(),
            ),
        };
        let slot = Arc::clone(&self.result);
        async move {
            *slot.lock().unwrap_or_else(|e| e.into_inner()) = Some((fp, ktype));
            // Always reject during probe so we never authenticate unpinned.
            Ok(false)
        }
    }
}

/// Connects to each route purely to fetch its presented SSH host key fingerprint for
/// interactive TOFU confirmation (never authenticates).
pub async fn probe_host_keys(routes: &[String]) -> Vec<ProbedRouteKey> {
    let normalized = normalize_routes(routes);
    let mut set = JoinSet::new();
    for route in normalized {
        set.spawn(async move {
            let tcp = match timeout(CONNECT_TIMEOUT, TcpStream::connect(&route)).await {
                Ok(Ok(s)) => s,
                Ok(Err(e)) => {
                    return ProbedRouteKey {
                        route,
                        fingerprint_sha256: String::new(),
                        key_type: String::new(),
                        error: Some(format!("TCP connect failed: {e}")),
                    };
                }
                Err(_) => {
                    return ProbedRouteKey {
                        route,
                        fingerprint_sha256: String::new(),
                        key_type: String::new(),
                        error: Some("TCP connect timed out".into()),
                    };
                }
            };
            let cfg = Arc::new(Config::default());
            let slot = Arc::new(Mutex::new(None));
            let handler = ProbeHandler {
                result: Arc::clone(&slot),
            };
            let _ = timeout(CONNECT_TIMEOUT, client::connect_stream(cfg, tcp, handler)).await;
            let got = slot.lock().unwrap_or_else(|e| e.into_inner()).clone();
            match got {
                Some((fp, ktype)) => ProbedRouteKey {
                    route,
                    fingerprint_sha256: fp,
                    key_type: ktype,
                    error: None,
                },
                None => ProbedRouteKey {
                    route,
                    fingerprint_sha256: String::new(),
                    key_type: String::new(),
                    error: Some("SSH handshake did not return a host key".into()),
                },
            }
        });
    }
    let mut results = Vec::new();
    while let Some(res) = set.join_next().await {
        if let Ok(item) = res {
            results.push(item);
        }
    }
    results
}
