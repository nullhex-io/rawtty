//! `rawtty notify` host push daemon.
//!
//! Subscribes to local `herdr-core` `events.subscribe` over its Unix socket, applies the
//! startup snapshot as a silent baseline, debounces live transitions into `blocked`/`error`
//! (2 s) and `done` (5 s, when `turn > herdr.seen`), re-checks live state at fire time,
//! encrypts E2E alerts per enrolled device with X25519+XChaCha20-Poly1305, dispatches via
//! the stateless relay with `collapse_id`, and disables handles ONLY on confirmed HTTP 410.

use crate::auth_keys::{now_unix_secs, try_acquire_exclusive_lock};
use crate::devices::{
    atomic_write_0600, config_dir, load_devices, load_relay_config, mark_device_push_disabled,
    DevicesFile, RelayConfig,
};
use rawtty_crypto::{encrypt_alert, truncate_utf8_bytes, PushAlertPayload};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

const BLOCKED_DEBOUNCE: Duration = Duration::from_secs(2);
const DONE_DEBOUNCE: Duration = Duration::from_secs(5);
const BURST_WINDOW: Duration = Duration::from_secs(60);
const MAX_PUSHES_PER_DEVICE_PER_MIN: usize = 8;
/// Four more tries over 2 minutes, which outlasts the burst window.
const RETRY_DELAY: Duration = Duration::from_secs(30);
const MAX_RETRIES: u8 = 4;

#[derive(Debug, Clone)]
struct LiveTermState {
    address: String,
    name: String,
    created_ms: u64,
    turn: u64,
    seen_turn: u64,
    status_state: String,
    status_kind: String,
    status_msg: String,
    status_title: String,
    status_app: String,
}

impl LiveTermState {
    fn from_wire(v: &Value) -> Option<Self> {
        let address = v.get("address")?.as_str()?.to_string();
        let name = v
            .get("name")
            .and_then(|x| x.as_str())
            .filter(|s| !s.is_empty())
            .or_else(|| v.get("title").and_then(|x| x.as_str()).filter(|s| !s.is_empty()))
            .unwrap_or(&address)
            .to_string();
        let created_ms = v.get("created_ms").and_then(|x| x.as_u64()).unwrap_or(0);
        let turn = v.get("turn").and_then(|x| x.as_u64()).unwrap_or(0);
        let seen_turn = v
            .get("labels")
            .and_then(|l| l.get("herdr.seen"))
            .and_then(|x| x.as_str())
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(0);
        let st = v.get("status").unwrap_or(&Value::Null);
        let status_state = st
            .get("state")
            .and_then(|x| x.as_str())
            .unwrap_or("")
            .to_string();
        let status_kind = st
            .get("kind")
            .and_then(|x| x.as_str())
            .unwrap_or("")
            .to_string();
        let status_msg = st
            .get("msg")
            .or_else(|| st.get("message"))
            .and_then(|x| x.as_str())
            .unwrap_or("")
            .to_string();
        let status_title = st
            .get("title")
            .and_then(|x| x.as_str())
            .unwrap_or("")
            .to_string();
        let status_app = st
            .get("app")
            .and_then(|x| x.as_str())
            .unwrap_or("")
            .to_string();
        Some(Self {
            address,
            name,
            created_ms,
            turn,
            seen_turn,
            status_state,
            status_kind,
            status_msg,
            status_title,
            status_app,
        })
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct NotifyLedger {
    /// Maps `"{device_id}|{core_id}|{address}|{created_ms}"` -> `(turn, state)`.
    #[serde(default)]
    pub sent: HashMap<String, (u64, String)>,
}

impl NotifyLedger {
    fn path() -> PathBuf {
        config_dir().join("notify-ledger.json")
    }

    pub fn load() -> Self {
        let p = Self::path();
        fs::read_to_string(&p)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self) {
        if let Ok(bytes) = serde_json::to_vec_pretty(self) {
            let _ = atomic_write_0600(&Self::path(), &bytes);
        }
    }

    pub fn already_notified(
        &self,
        device_id: &str,
        core_id: &str,
        address: &str,
        created_ms: u64,
        turn: u64,
        state: &str,
    ) -> bool {
        let key = format!("{device_id}|{core_id}|{address}|{created_ms}");
        matches!(self.sent.get(&key), Some((t, s)) if *t == turn && s == state)
    }

    pub fn record_notified(
        &mut self,
        device_id: &str,
        core_id: &str,
        address: &str,
        created_ms: u64,
        turn: u64,
        state: &str,
    ) {
        let key = format!("{device_id}|{core_id}|{address}|{created_ms}");
        self.sent.insert(key, (turn, state.to_string()));
        if self.sent.len() > 2000 {
            let keys: Vec<String> = self.sent.keys().take(500).cloned().collect();
            for k in keys {
                self.sent.remove(&k);
            }
        }
    }
}

#[derive(Debug, Clone)]
struct PendingAlert {
    terminal_id: String,
    expected_state: String,
    expected_turn: u64,
    fire_at: Instant,
    retries: u8,
}

pub fn herdr_socket_path() -> PathBuf {
    let session = std::env::var("HC_SESSION")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "default".into());
    if let Ok(xdg) = std::env::var("XDG_RUNTIME_DIR") {
        if !xdg.trim().is_empty() {
            return PathBuf::from(xdg)
                .join("herdr-core")
                .join(format!("{session}.sock"));
        }
    }
    let uid = unsafe { libc::geteuid() };
    PathBuf::from(format!("/run/user/{uid}/herdr-core/{session}.sock"))
}

pub fn should_schedule_alert(state: &str, turn: u64, seen_turn: u64) -> Option<Duration> {
    match state {
        "blocked" | "error" => Some(BLOCKED_DEBOUNCE),
        "done" if turn > seen_turn => Some(DONE_DEBOUNCE),
        _ => None,
    }
}

fn build_alert_payload(term: &LiveTermState, host_id: &str) -> PushAlertPayload {
    let label = truncate_utf8_bytes(&term.name, 48);
    let title = match term.status_state.as_str() {
        "blocked" => format!("rawtty - {label} needs input"),
        "error" => format!("rawtty - {label} error"),
        "done" => format!("rawtty - {label} finished"),
        _ => format!("rawtty - {label}"),
    };
    let detail = if !term.status_msg.trim().is_empty() {
        term.status_msg.trim()
    } else if !term.status_title.trim().is_empty() {
        term.status_title.trim()
    } else if !term.status_kind.trim().is_empty() {
        term.status_kind.trim()
    } else if !term.status_app.trim().is_empty() {
        term.status_app.trim()
    } else {
        term.status_state.as_str()
    };
    PushAlertPayload {
        v: 1,
        terminal_id: term.address.clone(),
        title: truncate_utf8_bytes(&title, 96),
        body: truncate_utf8_bytes(detail, 240),
        status: term.status_state.clone(),
        ts: now_unix_secs(),
        host_id: Some(host_id.to_string()),
    }
}

pub async fn run_notify_daemon(relay_override: Option<String>) -> Result<(), String> {
    let lock_file = config_dir().join("notify.lock");
    let _guard = try_acquire_exclusive_lock(&lock_file)?
        .ok_or_else(|| "Another rawtty notify daemon instance is already running".to_string())?;

    let mut ledger = NotifyLedger::load();
    let mut backoff_secs = 1u64;
    let mut device_bursts: HashMap<String, VecDeque<Instant>> = HashMap::new();

    eprintln!(
        "rawtty-notify: starting (socket: {})",
        herdr_socket_path().display()
    );

    // Background AI provider usage publisher (every 5 minutes; non-blocking to push alerts).
    tokio::spawn(async {
        tokio::time::sleep(Duration::from_secs(2)).await;
        let mut interval = tokio::time::interval(Duration::from_secs(300));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            interval.tick().await;
            let sock = herdr_socket_path();
            if !sock.exists() {
                continue;
            }
            if let Ok(snap) = tokio::task::spawn_blocking(|| crate::usage::collect_usage_snapshot(None)).await {
                if !snap.providers.is_empty() {
                    if let Err(e) = crate::usage::publish_usage_doc(&sock, &snap).await {
                        eprintln!("rawtty-notify: usage publish skipped ({e})");
                    }
                }
            }
        }
    });

    loop {
        let sock = herdr_socket_path();
        if !sock.exists() {
            tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
            backoff_secs = (backoff_secs * 2).min(30);
            continue;
        }
        let session_started = std::time::Instant::now();
        match run_notify_session(
            &sock,
            relay_override.as_deref(),
            &mut ledger,
            &mut device_bursts,
        )
        .await
        {
            Ok(()) => {
                backoff_secs = 1;
            }
            Err(e) => {
                // A session only ever ends in an error, so one that stayed up is what
                // resets the backoff; otherwise every later drop would wait the 30 s cap.
                if session_started.elapsed() >= Duration::from_secs(30) {
                    backoff_secs = 1;
                }
                eprintln!("rawtty-notify: disconnected ({e}); reconnecting in {backoff_secs}s");
                tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
                backoff_secs = (backoff_secs * 2).min(30);
            }
        }
    }
}

async fn run_notify_session(
    sock: &PathBuf,
    relay_override: Option<&str>,
    ledger: &mut NotifyLedger,
    device_bursts: &mut HashMap<String, VecDeque<Instant>>,
) -> Result<(), String> {
    let stream = UnixStream::connect(sock)
        .await
        .map_err(|e| format!("connect {}: {e}", sock.display()))?;
    let (read_half, mut write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);

    // Plain JSON-RPC mode on Unix socket (herdr-core supports events.subscribe directly in plain mode!)
    let hello = json!({"jsonrpc":"2.0","id":1,"method":"hello","params":{"framed":false,"generation":1}});
    write_half
        .write_all(format!("{hello}\n").as_bytes())
        .await
        .map_err(|e| format!("write hello: {e}"))?;
    let mut line = String::new();
    reader
        .read_line(&mut line)
        .await
        .map_err(|e| format!("read hello: {e}"))?;
    let hello_val: Value =
        serde_json::from_str(&line).map_err(|e| format!("parse hello: {e}"))?;
    let core_id = hello_val
        .pointer("/result/core/id")
        .and_then(|v| v.as_str())
        .unwrap_or("local")
        .to_string();

    let sub = json!({"jsonrpc":"2.0","id":2,"method":"events.subscribe","params":{}});
    write_half
        .write_all(format!("{sub}\n").as_bytes())
        .await
        .map_err(|e| format!("write subscribe: {e}"))?;
    line.clear();
    reader
        .read_line(&mut line)
        .await
        .map_err(|e| format!("read subscribe: {e}"))?;
    let sub_val: Value =
        serde_json::from_str(&line).map_err(|e| format!("parse subscribe: {e}"))?;

    // CRITICAL INVARIANT: Startup snapshot is a SILENT BASELINE (zero restart storms!).
    let mut terms: HashMap<String, LiveTermState> = HashMap::new();
    if let Some(arr) = sub_val.pointer("/result/terminals").and_then(|v| v.as_array()) {
        for item in arr {
            if let Some(ts) = LiveTermState::from_wire(item) {
                terms.insert(ts.address.clone(), ts);
            }
        }
    }
    eprintln!(
        "rawtty-notify: connected to core {core_id}; silent baseline = {} terminals",
        terms.len()
    );

    let mut pending: HashMap<String, PendingAlert> = HashMap::new();
    let mut lines = reader.lines();
    let mut tick = tokio::time::interval(Duration::from_millis(500));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        tokio::select! {
            res = lines.next_line() => {
                let Some(ev_line) = res.map_err(|e| format!("socket read: {e}"))? else {
                    return Err("herdr-core socket EOF".into());
                };
                let Ok(msg) = serde_json::from_str::<Value>(ev_line.trim()) else {
                    continue;
                };
                let method = msg.get("method").and_then(|v| v.as_str()).unwrap_or("");
                if method == "missed" {
                    return Err("event stream missed; resyncing baseline".into());
                }
                if method != "event" {
                    continue;
                }
                let Some(params) = msg.get("params") else { continue };
                let ev_type = params.get("type").and_then(|v| v.as_str()).unwrap_or("");
                let tid = params.get("terminal").and_then(|v| v.as_str()).unwrap_or("");
                let data = params.get("data").unwrap_or(&Value::Null);

                apply_core_event(&mut terms, &mut pending, ev_type, tid, data);
            }
            _ = tick.tick() => {
                let now = Instant::now();
                let due: Vec<PendingAlert> = pending
                    .values()
                    .filter(|p| now >= p.fire_at)
                    .cloned()
                    .collect();
                for mut alert in due {
                    pending.remove(&alert.terminal_id);
                    let Some(term) = terms.get(&alert.terminal_id) else {
                        continue;
                    };
                    // Re-evaluate live state at fire time (never notify resolved or already-seen states!).
                    if term.status_state != alert.expected_state || term.turn != alert.expected_turn {
                        continue;
                    }
                    if alert.expected_state == "done" && term.turn <= term.seen_turn {
                        continue;
                    }
                    let relay = load_relay_config(relay_override, None);
                    if relay.relay_url.is_empty() {
                        continue;
                    }
                    if !relay.relay_url.starts_with("https://") {
                        eprintln!("rawtty-notify: Relay URL must use https://");
                        continue;
                    }
                    let Ok(df) = load_devices() else {
                        continue;
                    };
                    let unsent = dispatch_alert_to_devices(
                        &relay, &df, &core_id, term, ledger, device_bursts,
                    );
                    // The checks above drop it if the session has moved on by then, and the
                    // ledger skips the devices that have it.
                    if unsent && alert.retries < MAX_RETRIES {
                        alert.retries += 1;
                        alert.fire_at = Instant::now() + RETRY_DELAY;
                        pending.insert(alert.terminal_id.clone(), alert);
                    }
                }
            }
        }
    }
}

/// Applies one herdr-core event to the tracked terminals and the pending alerts.
fn apply_core_event(
    terms: &mut HashMap<String, LiveTermState>,
    pending: &mut HashMap<String, PendingAlert>,
    ev_type: &str,
    tid: &str,
    data: &Value,
) {
    match ev_type {
        "created" => {
            if let Some(ts) = LiveTermState::from_wire(data) {
                terms.insert(ts.address.clone(), ts);
            }
        }
        "removed" | "finished" | "lost" => {
            pending.remove(tid);
            if ev_type == "removed" {
                terms.remove(tid);
            }
        }
        "restarted" => {
            pending.remove(tid);
            if let Some(t) = terms.get_mut(tid) {
                t.status_state.clear();
                t.turn = data.get("turn").and_then(|v| v.as_u64()).unwrap_or(0);
                t.seen_turn = data
                    .pointer("/labels/herdr.seen")
                    .and_then(|v| v.as_str())
                    .and_then(|s| s.trim().parse::<u64>().ok())
                    .unwrap_or(0);
                if let Some(cm) = data.get("created_ms").and_then(|v| v.as_u64()) {
                    t.created_ms = cm;
                }
            }
        }
        "labels" => {
            if let Some(t) = terms.get_mut(tid) {
                let lbls = data.get("labels").unwrap_or(data);
                if let Some(seen) = lbls.get("herdr.seen").and_then(|v| v.as_str()).and_then(|s| s.trim().parse::<u64>().ok()) {
                    t.seen_turn = t.seen_turn.max(seen);
                    if t.seen_turn >= t.turn {
                        // Cancel pending 'done' alert if user already viewed the terminal!
                        if pending.get(tid).is_some_and(|p| p.expected_state == "done") {
                            pending.remove(tid);
                        }
                    }
                }
            }
        }
        "turn" => {
            if let Some(t) = terms.get_mut(tid) {
                if let Some(turn) = data.get("turn").and_then(|v| v.as_u64()).or_else(|| data.as_u64()) {
                    t.turn = turn;
                    // herdr-core counts a turn when it ends and sends `status` before `turn`,
                    // so the status arm compared `done` against the old counter.
                    if t.status_state == "done" {
                        if let Some(delay) = should_schedule_alert("done", t.turn, t.seen_turn) {
                            pending.insert(tid.to_string(), PendingAlert {
                                terminal_id: tid.to_string(),
                                expected_state: "done".to_string(),
                                expected_turn: t.turn,
                                fire_at: Instant::now() + delay,
                                retries: 0,
                            });
                        }
                    } else if let Some(p) = pending.get_mut(tid) {
                        // A blocked or error alert waiting out its debounce stays valid.
                        p.expected_turn = t.turn;
                    }
                }
            }
        }
        "status" => {
            if let Some(t) = terms.get_mut(tid) {
                if let Some(turn) = data.get("turn").and_then(|v| v.as_u64()) {
                    t.turn = turn;
                }
                let explicit_st = data.get("status").or_else(|| {
                    if data.get("state").is_some() { Some(data) } else { None }
                });
                if let Some(st) = explicit_st {
                    let new_state = st.get("state").and_then(|v| v.as_str()).unwrap_or("").to_string();
                    let prev_state = t.status_state.clone();
                    t.status_state = new_state.clone();
                    t.status_kind = st.get("kind").and_then(|v| v.as_str()).unwrap_or("").to_string();
                    t.status_msg = st.get("msg").or_else(|| st.get("message")).and_then(|v| v.as_str()).unwrap_or("").to_string();
                    t.status_title = st.get("title").and_then(|v| v.as_str()).unwrap_or("").to_string();
                    if let Some(app) = st.get("app").and_then(|v| v.as_str()) {
                        t.status_app = app.to_string();
                    }

                    if new_state != prev_state {
                        if let Some(delay) = should_schedule_alert(&new_state, t.turn, t.seen_turn) {
                            pending.insert(tid.to_string(), PendingAlert {
                                terminal_id: tid.to_string(),
                                expected_state: new_state,
                                expected_turn: t.turn,
                                fire_at: Instant::now() + delay,
                                retries: 0,
                            });
                        } else {
                            pending.remove(tid);
                        }
                    }
                }
            }
        }
        _ => {}
    }
}

/// Returns whether a device was left out for a reason that can pass.
fn dispatch_alert_to_devices(
    relay: &RelayConfig,
    df: &DevicesFile,
    core_id: &str,
    term: &LiveTermState,
    ledger: &mut NotifyLedger,
    device_bursts: &mut HashMap<String, VecDeque<Instant>>,
) -> bool {
    let mut unsent = false;
    let payload = build_alert_payload(term, &df.host_id);
    let collapse_id = format!("rawtty-{}", term.address.replace('/', "-"));
    let mut ledger_dirty = false;

    for dev in &df.devices {
        if dev.push_disabled {
            continue;
        }
        let (Some(pub_b64), Some(handle)) = (
            dev.push_pubkey_b64.as_deref(),
            dev.sealed_handle.as_deref(),
        ) else {
            continue;
        };
        if ledger.already_notified(
            &dev.device_id,
            core_id,
            &term.address,
            term.created_ms,
            term.turn,
            &term.status_state,
        ) {
            continue;
        }

        // Per-device burst cap (8 alerts / min)
        let now = Instant::now();
        let hist = device_bursts.entry(dev.device_id.clone()).or_default();
        while hist.front().is_some_and(|t| now.duration_since(*t) > BURST_WINDOW) {
            hist.pop_front();
        }
        if hist.len() >= MAX_PUSHES_PER_DEVICE_PER_MIN {
            unsent = true;
            continue;
        }

        let aad_device_id = dev.push_device_id.as_deref().unwrap_or(&dev.device_id);
        let Ok(ct) = encrypt_alert(pub_b64, aad_device_id, &payload) else {
            continue;
        };
        let url = format!("{}/v1/push", relay.relay_url);
        let resp = ureq::post(&url)
            .timeout(Duration::from_secs(10))
            .send_json(json!({
                "handle": handle,
                "ciphertext": ct,
                "collapse_id": collapse_id,
            }));

        match resp {
            Ok(r) if (200..300).contains(&r.status()) => {
                hist.push_back(now);
                ledger.record_notified(
                    &dev.device_id,
                    core_id,
                    &term.address,
                    term.created_ms,
                    term.turn,
                    &term.status_state,
                );
                ledger_dirty = true;
                eprintln!(
                    "rawtty-notify: pushed {} ({}) -> {}",
                    term.address, term.status_state, dev.device_id
                );
            }
            Err(ureq::Error::Status(410, _)) => {
                eprintln!(
                    "rawtty-notify: handle unregistered (HTTP 410) for {}; marking push disabled",
                    dev.device_id
                );
                let _ = mark_device_push_disabled(&dev.device_id, handle);
            }
            Err(e) => {
                unsent |= match &e {
                    ureq::Error::Status(code, _) => *code == 429 || *code >= 500,
                    ureq::Error::Transport(_) => true,
                };
                eprintln!("rawtty-notify: dispatch error for {}: {e}", dev.device_id);
            }
            Ok(_) => {}
        }
    }

    if ledger_dirty {
        ledger.save();
    }
    unsent
}

pub fn install_systemd_user_unit() -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| format!("current_exe: {e}"))?;
    let home = std::env::var("HOME").map_err(|_| "HOME not set")?;
    let unit_dir = PathBuf::from(&home).join(".config/systemd/user");
    fs::create_dir_all(&unit_dir).map_err(|e| format!("mkdir {}: {e}", unit_dir.display()))?;
    let unit_path = unit_dir.join("rawtty-notify.service");
    let unit = format!(
        "[Unit]\n\
Description=rawtty Content-Blind Push Notification Watcher\n\
After=network-online.target\n\
StartLimitBurst=10\n\
StartLimitIntervalSec=60\n\
\n\
[Service]\n\
Type=simple\n\
ExecStart=\"{}\" notify\n\
Restart=on-failure\n\
RestartSec=3\n\
\n\
[Install]\n\
WantedBy=default.target\n",
        exe.display()
    );
    fs::write(&unit_path, unit).map_err(|e| format!("write {}: {e}", unit_path.display()))?;
    println!("Wrote {}", unit_path.display());

    let _ = Command::new("systemctl")
        .args(["--user", "daemon-reload"])
        .status();
    let st = Command::new("systemctl")
        .args(["--user", "enable", "--now", "rawtty-notify.service"])
        .status();
    if st.is_ok_and(|s| s.success()) {
        println!("Enabled and started rawtty-notify.service");
    } else {
        println!("Note: run `systemctl --user enable --now rawtty-notify.service` to start.");
    }

    // Check loginctl linger so pushes continue when SSH session logs out!
    let user = std::env::var("USER").unwrap_or_default();
    if !user.is_empty() {
        let out = Command::new("loginctl")
            .args(["show-user", &user, "-p", "Linger", "--value"])
            .output();
        if let Ok(o) = out {
            let val = String::from_utf8_lossy(&o.stdout).trim().to_string();
            if val != "yes" {
                println!(
                    "WARNING: loginctl linger is '{val}' for {user}. Run `sudo loginctl enable-linger {user}` so notifications survive logout!"
                );
            } else {
                println!("Verified loginctl linger=yes for {user}");
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn alert_scheduling_and_ledger_dedupe_behave_safely() {
        assert_eq!(should_schedule_alert("blocked", 1, 1), Some(BLOCKED_DEBOUNCE));
        assert_eq!(should_schedule_alert("error", 1, 1), Some(BLOCKED_DEBOUNCE));
        assert_eq!(should_schedule_alert("done", 5, 4), Some(DONE_DEBOUNCE));
        // Already seen -> never schedule!
        assert_eq!(should_schedule_alert("done", 5, 5), None);
        assert_eq!(should_schedule_alert("working", 5, 0), None);

        let mut ledger = NotifyLedger::default();
        assert!(!ledger.already_notified("d1", "c1", "t7", 1000, 3, "blocked"));
        ledger.record_notified("d1", "c1", "t7", 1000, 3, "blocked");
        assert!(ledger.already_notified("d1", "c1", "t7", 1000, 3, "blocked"));
        // Different terminal creation incarnation or turn -> not suppressed!
        assert!(!ledger.already_notified("d1", "c1", "t7", 2000, 3, "blocked"));
        assert!(!ledger.already_notified("d1", "c1", "t7", 1000, 4, "blocked"));
    }

    /// A local stand-in for the relay. No answer here saves anything: only a 2xx writes the
    /// ledger and only a 410 writes devices.json.
    #[test]
    fn a_passing_relay_failure_keeps_the_alert_for_another_try() {
        use std::io::{Read, Write};
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let relay = RelayConfig {
            relay_url: format!("http://{}", server.local_addr().unwrap()),
            seal_token: String::new(),
        };
        let replies = ["429 Too Many Requests", "502 Bad Gateway", "400 Bad Request"];
        std::thread::spawn(move || {
            for status in replies {
                let (mut stream, _) = server.accept().unwrap();
                let mut request = Vec::new();
                let mut buf = [0u8; 4096];
                while !request.ends_with(b"}") {
                    let n = stream.read(&mut buf).unwrap();
                    request.extend_from_slice(&buf[..n]);
                }
                let reply = format!("HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                stream.write_all(reply.as_bytes()).unwrap();
            }
        });
        let df: DevicesFile = serde_json::from_value(json!({"devices": [{
            "device_id": "d1", "device_name": "d", "platform": "ios", "ssh_pubkey": "k",
            "ssh_fingerprint": "f", "push_pubkey_b64": "CQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            "sealed_handle": "h", "created_at": 1,
        }]}))
        .unwrap();
        let term = LiveTermState::from_wire(&json!({"address": "t7", "status": {"state": "blocked"}}))
            .unwrap();
        let mut ledger = NotifyLedger::default();
        let mut bursts = HashMap::new();
        let mut send = |relay: &RelayConfig| {
            dispatch_alert_to_devices(relay, &df, "c1", &term, &mut ledger, &mut bursts)
        };
        assert!(send(&relay), "429");
        assert!(send(&relay), "502");
        assert!(!send(&relay), "400");
        assert!(send(&relay), "nothing is listening any more");
    }

    /// The order herdr-core 0.1.20 sends when a turn ends: `status` first, then `turn`.
    #[test]
    fn finished_turn_schedules_done_alert_when_status_precedes_turn() {
        let mut terms = HashMap::new();
        let mut pending = HashMap::new();
        let term = json!({"address": "t7", "turn": 79, "labels": {"herdr.seen": "79"},
            "status": {"state": "working"}});
        terms.insert("t7".to_string(), LiveTermState::from_wire(&term).unwrap());

        let status = json!({"reported": true, "status": {"state": "done", "app": "claude-code"}});
        apply_core_event(&mut terms, &mut pending, "status", "t7", &status);
        let turn = json!({"state": "done", "turn": 80});
        apply_core_event(&mut terms, &mut pending, "turn", "t7", &turn);
        let alert = pending.get("t7").expect("done alert scheduled");
        assert_eq!((alert.expected_state.as_str(), alert.expected_turn), ("done", 80));

        // A viewer marking the turn seen still cancels it.
        let seen = json!({"labels": {"herdr.seen": "80"}});
        apply_core_event(&mut terms, &mut pending, "labels", "t7", &seen);
        assert!(pending.is_empty());

        // A turn that ends in an error keeps its alert when the counter moves after it.
        let error = json!({"status": {"state": "error"}});
        apply_core_event(&mut terms, &mut pending, "status", "t7", &error);
        apply_core_event(&mut terms, &mut pending, "turn", "t7", &json!({"turn": 81}));
        let alert = pending.get("t7").expect("error alert kept");
        assert_eq!((alert.expected_state.as_str(), alert.expected_turn), ("error", 81));
    }
}
