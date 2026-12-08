//! Direct `russh` SSH transport with Happy Eyeballs LAN/Tailscale route racing.

use russh::client::{self, AuthResult, Config, Handle, Handler};
use russh::keys::{decode_secret_key, HashAlg, PrivateKeyWithHashAlg, PublicKeyOrCertificate};
use russh::ChannelStream;
use std::future::Future;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::task::JoinSet;
use tokio::time::timeout;

pub const DEFAULT_HERDR_COMMAND: &str = "~/.local/bin/herdr-core connect";
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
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
    /// Optional expected server host key SHA-256 fingerprint (e.g. `SHA256:...`).
    pub expected_host_key_sha256: Option<String>,
    /// Remote command to exec (defaults to `~/.local/bin/herdr-core connect`).
    pub remote_command: String,
}

impl HostConfig {
    pub fn normalized_routes(&self) -> Vec<String> {
        use std::net::{IpAddr, SocketAddr};
        self.routes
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
                } else if r.contains(':') {
                    r.to_string()
                } else {
                    format!("{r}:22")
                }
            })
            .collect()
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

pub struct RawttySshHandler {
    expected_host_key_sha256: Option<String>,
}

impl Handler for RawttySshHandler {
    type Error = russh::Error;

    fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> impl Future<Output = Result<bool, Self::Error>> + Send {
        let expected = self.expected_host_key_sha256.clone();
        let actual = match server_public_key {
            PublicKeyOrCertificate::PublicKey { key, .. } => {
                key.fingerprint(HashAlg::Sha256).to_string()
            }
            PublicKeyOrCertificate::Certificate(cert) => {
                cert.public_key().fingerprint(HashAlg::Sha256).to_string()
            }
        };
        async move {
            match expected {
                Some(ref pin) if !pin.trim().is_empty() => {
                    let norm_pin = pin.trim().strip_prefix("SHA256:").unwrap_or(pin.trim());
                    let norm_actual = actual.strip_prefix("SHA256:").unwrap_or(&actual);
                    Ok(norm_pin == norm_actual)
                }
                // Milestone 0 spike allows unpinned keys when expected_host_key_sha256 is empty;
                // Milestone 1 QR pairing always populates expected_host_key_sha256.
                _ => Ok(true),
            }
        }
    }
}

pub struct SshExecConnection {
    pub _handle: Handle<RawttySshHandler>,
    pub stream: ChannelStream<client::Msg>,
    pub route: String,
}

async fn connect_single_route(
    route: String,
    username: String,
    key: Arc<russh::keys::PrivateKey>,
    expected_host_key_sha256: Option<String>,
    remote_command: String,
) -> Result<SshExecConnection, String> {
    let tcp = timeout(CONNECT_TIMEOUT, TcpStream::connect(&route))
        .await
        .map_err(|_| format!("{route}: TCP connect timed out"))?
        .map_err(|e| format!("{route}: TCP connect failed: {e}"))?;
    let _ = tcp.set_nodelay(true);

    let cfg = Arc::new(Config {
        keepalive_interval: Some(KEEPALIVE_INTERVAL),
        keepalive_max: KEEPALIVE_MAX_MISSED,
        inactivity_timeout: None,
        ..Config::default()
    });
    let handler = RawttySshHandler {
        expected_host_key_sha256,
    };

    let mut handle = timeout(CONNECT_TIMEOUT, client::connect_stream(cfg, tcp, handler))
        .await
        .map_err(|_| format!("{route}: SSH handshake timed out"))?
        .map_err(|e| format!("{route}: SSH handshake failed: {e}"))?;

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
    .map_err(|_| format!("{route}: SSH auth timed out"))?
    .map_err(|e| format!("{route}: SSH auth error: {e}"))?;

    if !matches!(auth, AuthResult::Success) {
        return Err(format!("{route}: SSH publickey auth rejected"));
    }

    let channel = timeout(CONNECT_TIMEOUT, handle.channel_open_session())
        .await
        .map_err(|_| format!("{route}: open session channel timed out"))?
        .map_err(|e| format!("{route}: open session channel failed: {e}"))?;

    timeout(CONNECT_TIMEOUT, channel.exec(true, remote_command))
        .await
        .map_err(|_| format!("{route}: exec herdr-core timed out"))?
        .map_err(|e| format!("{route}: exec herdr-core failed: {e}"))?;

    let stream = channel.into_stream();
    Ok(SshExecConnection {
        _handle: handle,
        stream,
        route,
    })
}

/// Happy Eyeballs route racing: staggers connection attempts across LAN + Tailscale routes,
/// returns the first fully-authenticated `herdr-core connect` stream, and cancels losers.
pub async fn connect_raced(config: &HostConfig) -> Result<SshExecConnection, String> {
    let routes = config.normalized_routes();
    if routes.is_empty() {
        return Err("No SSH host routes provided".into());
    }
    if config.username.trim().is_empty() {
        return Err("SSH username is empty".into());
    }

    let secret = decode_secret_key(
        config.private_key_pem.trim(),
        config.passphrase.as_deref(),
    )
    .map_err(|e| format!("Invalid SSH private key: {e}"))?;
    let key = Arc::new(secret);
    let username = config.username.trim().to_string();
    let expected_fp = config.expected_host_key_sha256.clone();
    let remote_cmd = config.effective_command().to_string();

    let mut set = JoinSet::new();
    for (idx, route) in routes.into_iter().enumerate() {
        let delay = HAPPY_EYEBALLS_STAGGER.saturating_mul(idx as u32);
        let u = username.clone();
        let k = Arc::clone(&key);
        let fp = expected_fp.clone();
        let cmd = remote_cmd.clone();
        set.spawn(async move {
            if !delay.is_zero() {
                tokio::time::sleep(delay).await;
            }
            connect_single_route(route, u, k, fp, cmd).await
        });
    }

    let mut errors = Vec::new();
    while let Some(res) = set.join_next().await {
        match res {
            Ok(Ok(conn)) => {
                set.abort_all();
                return Ok(conn);
            }
            Ok(Err(e)) => errors.push(e),
            Err(e) => errors.push(format!("route task failed: {e}")),
        }
    }

    Err(format!(
        "All SSH routes failed: {}",
        errors.join(" | ")
    ))
}
