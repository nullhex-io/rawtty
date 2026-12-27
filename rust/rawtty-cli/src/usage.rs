//! Host-side AI provider usage/quota collector (`rawtty usage [--publish]`)
//! and periodic publisher into `herdr-core`'s `doc.set("rawtty-usage")` document.
//!
//! Collects display-only quota windows from whichever CLI tools exist on this host:
//! - Antigravity (`agy usage --json`): Gemini Models + 3p Claude/GPT pools
//! - Codex (`codex app-server --stdio` `account/rateLimits/read`): 5h / 7d / 30d windows
//! - Claude (`claude -p /usage`, no model call): session, weekly and per-model weekly limits
//! - Muse via the script named by `RAWTTY_USAGE_SCRIPT`; a local `herdr_usage.py --json`, if
//!   installed, is the fallback when the Claude CLI gave nothing

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader as TokioBufReader};
use tokio::net::UnixStream;

pub const USAGE_DOC_NAME: &str = "rawtty-usage";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UsageWindow {
    pub label: String,
    pub used_percent: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reset_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reset_label: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UsageProvider {
    pub id: String,
    pub name: String,
    pub windows: Vec<UsageWindow>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UsageSnapshot {
    pub schema_version: u32,
    pub updated_at_ms: u64,
    pub providers: Vec<UsageProvider>,
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn resolve_bin(name: &str) -> Option<PathBuf> {
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            // Skip relative/empty PATH segments so arbitrary CWD can never hijack execution.
            if !dir.is_absolute() {
                continue;
            }
            let cand = dir.join(name);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        let local = PathBuf::from(home).join(".local/bin").join(name);
        if local.is_file() {
            return Some(local);
        }
    }
    None
}

fn kill_process_group(pid: u32) {
    if pid > 0 {
        let Some(kill_bin) = resolve_bin("kill") else {
            return;
        };
        let _ = Command::new(kill_bin)
            .args(["-9", "--", &format!("-{pid}")])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

fn run_command_with_timeout(mut cmd: Command, timeout: Duration) -> Option<String> {
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .process_group(0);
    let mut child = cmd.spawn().ok()?;
    let pid = child.id();
    let stdout = child.stdout.take()?;
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let mut buf = Vec::new();
        let mut limited = std::io::Read::take(stdout, 512 * 1024);
        let _ = std::io::Read::read_to_end(&mut limited, &mut buf);
        let _ = tx.send(String::from_utf8_lossy(&buf).into_owned());
    });

    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                if !status.success() {
                    kill_process_group(pid);
                    return None;
                }
                // Bounded receive so stray grandchildren holding stdout open never stall the daemon.
                let res = rx.recv_timeout(Duration::from_millis(500)).ok();
                if res.is_none() {
                    kill_process_group(pid);
                }
                return res;
            }
            Ok(None) => {
                if Instant::now() >= deadline {
                    kill_process_group(pid);
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                thread::sleep(Duration::from_millis(40));
            }
            Err(_) => {
                kill_process_group(pid);
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
}

/// Converts a Unix timestamp (seconds) into an RFC 3339 UTC string (`YYYY-MM-DDTHH:MM:SSZ`).
pub fn unix_secs_to_rfc3339(secs: i64) -> Option<String> {
    if !(946_684_800..=4_102_444_800).contains(&secs) {
        return None;
    }
    let days = secs.div_euclid(86_400);
    let sod = secs.rem_euclid(86_400);
    let hh = sod / 3600;
    let mm = (sod % 3600) / 60;
    let ss = sod % 60;

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    let year = y + if m <= 2 { 1 } else { 0 };

    Some(format!("{year:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}Z"))
}

fn format_window_mins(mins: u64) -> String {
    if mins == 300 {
        "5h".into()
    } else if mins == 10_080 {
        "7d".into()
    } else if mins == 43_200 {
        "30d".into()
    } else if mins >= 1440 && mins % 1440 == 0 {
        format!("{}d", mins / 1440)
    } else if mins >= 60 {
        format!("{}h", mins / 60)
    } else {
        format!("{mins}m")
    }
}

pub fn parse_agy_usage_json(raw: &str) -> Vec<UsageProvider> {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let Some(groups) = val
        .pointer("/command/data/groups")
        .and_then(|v| v.as_array())
    else {
        return Vec::new();
    };

    let mut out: Vec<UsageProvider> = Vec::new();
    for g in groups {
        let gname = g.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let (id, display) = if gname.to_ascii_lowercase().contains("gemini") {
            ("gemini".to_string(), "Gemini".to_string())
        } else if gname.to_ascii_lowercase().contains("claude")
            || gname.to_ascii_lowercase().contains("gpt")
        {
            ("agy_3p".to_string(), "AGY 3p".to_string())
        } else if !gname.is_empty() {
            (
                gname.to_ascii_lowercase().replace(' ', "_"),
                gname.to_string(),
            )
        } else {
            continue;
        };

        let mut windows: Vec<UsageWindow> = Vec::new();
        if let Some(buckets) = g.get("buckets").and_then(|v| v.as_array()) {
            for b in buckets {
                let Some(rem) = b.get("remaining_fraction").and_then(|v| v.as_f64()) else {
                    continue;
                };
                let used = ((1.0 - rem).clamp(0.0, 1.0) * 100.0).round() as u16;
                let raw_win = b.get("window").and_then(|v| v.as_str()).unwrap_or("");
                let label = match raw_win {
                    "weekly" => "7d".to_string(),
                    "5h" => "5h".to_string(),
                    other if !other.is_empty() => other.to_string(),
                    _ => b
                        .get("name")
                        .and_then(|v| v.as_str())
                        .unwrap_or("quota")
                        .to_string(),
                };
                let reset_at = b
                    .get("reset_time")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty() && !s.starts_with("1970-01-01"))
                    .map(|s| s.to_string());
                let candidate = UsageWindow {
                    label,
                    used_percent: used,
                    reset_at,
                    reset_label: None,
                };
                if let Some(prev) = windows.iter_mut().find(|w| w.label == candidate.label) {
                    if candidate.used_percent > prev.used_percent {
                        *prev = candidate;
                    } else if candidate.used_percent == prev.used_percent && prev.reset_at.is_none() {
                        prev.reset_at = candidate.reset_at;
                    }
                } else {
                    windows.push(candidate);
                }
            }
        }
        if windows.is_empty() {
            continue;
        }
        if let Some(existing) = out.iter_mut().find(|p| p.id == id) {
            for w in windows {
                if let Some(prev) = existing.windows.iter_mut().find(|ew| ew.label == w.label) {
                    if w.used_percent > prev.used_percent {
                        *prev = w;
                    } else if w.used_percent == prev.used_percent && prev.reset_at.is_none() {
                        prev.reset_at = w.reset_at;
                    }
                } else {
                    existing.windows.push(w);
                }
            }
            existing.windows.sort_by_key(|w| match w.label.as_str() {
                "5h" => 0,
                "7d" => 1,
                "30d" => 2,
                _ => 3,
            });
        } else {
            windows.sort_by_key(|w| match w.label.as_str() {
                "5h" => 0,
                "7d" => 1,
                "30d" => 2,
                _ => 3,
            });
            out.push(UsageProvider {
                id,
                name: display,
                windows,
            });
        }
    }
    out
}

pub fn parse_codex_ratelimits_json(raw_line: &str) -> Option<UsageProvider> {
    let val: Value = serde_json::from_str(raw_line).ok()?;
    let res = val.get("result")?;
    let rl = res
        .pointer("/rateLimitsByLimitId/codex")
        .or_else(|| res.get("rateLimits"))?;

    let mut windows = Vec::new();
    for key in ["primary", "secondary"] {
        let Some(w) = rl.get(key).filter(|v| v.is_object()) else {
            continue;
        };
        let Some(pct) = w.get("usedPercent").and_then(|v| v.as_f64()) else {
            continue;
        };
        let mins = w
            .get("windowDurationMins")
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let label = if mins > 0 {
            format_window_mins(mins)
        } else {
            key.to_string()
        };
        let reset_at = w
            .get("resetsAt")
            .and_then(|v| v.as_i64())
            .and_then(unix_secs_to_rfc3339);
        windows.push(UsageWindow {
            label,
            used_percent: pct.clamp(0.0, 1000.0).round() as u16,
            reset_at,
            reset_label: None,
        });
    }
    if windows.is_empty() {
        return None;
    }
    Some(UsageProvider {
        id: "codex".into(),
        name: "Codex".into(),
        windows,
    })
}

pub fn parse_herdr_usage_json(raw: &str) -> Vec<UsageProvider> {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (id, name) in [("claude", "Claude"), ("muse", "Muse")] {
        let Some(obj) = val.get(id).filter(|v| v.is_object()) else {
            continue;
        };
        let mut windows: Vec<UsageWindow> = Vec::new();
        for (prefix, label) in [("five_hour", "5h"), ("week", "7d")] {
            let pct_key = format!("{prefix}_used_percent");
            let Some(pct) = obj.get(&pct_key).and_then(|v| v.as_f64()) else {
                continue;
            };
            let reset_at = obj
                .get(format!("{prefix}_resets_at"))
                .and_then(|v| v.as_i64())
                .and_then(unix_secs_to_rfc3339);
            let reset_label = obj
                .get(format!("{prefix}_reset_label"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string());
            windows.push(UsageWindow {
                label: label.into(),
                used_percent: pct.clamp(0.0, 1000.0).round() as u16,
                reset_at,
                reset_label,
            });
        }
        if !windows.is_empty() {
            out.push(UsageProvider {
                id: id.into(),
                name: name.into(),
                windows,
            });
        }
    }
    out
}

/// Parses the JSON that `claude --output-format json -p /usage` prints. Its `result` text has
/// one line per limit: `Current session: 12% used · resets 3pm (Europe/London)`,
/// `Current week (all models): ...` and `Current week (<Model>): ...`. The session and
/// all-models week become the "Claude" provider; each per-model week becomes its own
/// "Claude <Model>" provider, so the app needs no layout of its own for them.
/// Returns nothing unless the reply says no model was called.
pub fn parse_claude_usage_json(raw: &str) -> Vec<UsageProvider> {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let zero = |key: &str| val.get(key).and_then(|v| v.as_f64()) == Some(0.0);
    if !zero("num_turns") || !zero("total_cost_usd") {
        return Vec::new();
    }
    let Some(text) = val.get("result").and_then(|v| v.as_str()) else {
        return Vec::new();
    };

    let mut claude: Vec<UsageWindow> = Vec::new();
    let mut models: Vec<UsageProvider> = Vec::new();
    for line in text.lines() {
        let Some((scope, tail)) = line
            .trim()
            .strip_prefix("Current ")
            .and_then(|rest| rest.split_once(": "))
        else {
            continue;
        };
        let Some((pct, after)) = tail.split_once("% used") else {
            continue;
        };
        let Some(pct) = pct.trim().parse::<f64>().ok().filter(|p| p.is_finite()) else {
            continue;
        };
        // "Dec 14, 1am (Europe/London)" -> "Dec 14, 1am": the zone does not fit the app's row.
        // Newer versions put "· day 6 of 7" before the reset.
        let reset_label = after
            .split_once("· resets ")
            .map(|(_, r)| r.trim())
            .map(|r| match r.rfind(" (") {
                Some(i) if r.ends_with(')') => r[..i].trim(),
                _ => r.trim(),
            })
            .filter(|r| !r.is_empty())
            .map(str::to_string);
        let window = |label: &str| UsageWindow {
            label: label.into(),
            used_percent: pct.clamp(0.0, 1000.0).round() as u16,
            reset_at: None,
            reset_label: reset_label.clone(),
        };
        if scope == "session" {
            claude.push(window("5h"));
        } else if scope == "week (all models)" {
            claude.push(window("7d"));
        } else if let Some(model) = scope
            .strip_prefix("week (")
            .and_then(|m| m.strip_suffix(')'))
            .filter(|m| !m.is_empty())
        {
            models.push(UsageProvider {
                id: format!("claude_{}", model.to_ascii_lowercase().replace(' ', "_")),
                name: format!("Claude {model}"),
                windows: vec![window("7d")],
            });
        }
    }

    let mut out = Vec::new();
    if !claude.is_empty() {
        out.push(UsageProvider {
            id: "claude".into(),
            name: "Claude".into(),
            windows: claude,
        });
    }
    out.append(&mut models);
    out
}

fn collect_claude() -> Vec<UsageProvider> {
    let Some(bin) = resolve_bin("claude") else {
        return Vec::new();
    };
    let mut cmd = Command::new(bin);
    cmd.args([
        "--safe-mode",
        "--setting-sources",
        "user",
        "--no-session-persistence",
        "--tools",
        "",
        "--output-format",
        "json",
        "-p",
        "/usage",
    ]);
    // Run from the home directory with user settings only, so a project's own settings in
    // whatever directory this was started from are never loaded.
    if let Some(home) = std::env::var_os("HOME").filter(|h| Path::new(h).is_dir()) {
        cmd.current_dir(home);
    }
    // It also reads the local session history, which takes 12 to 15 s with a lot of it on a busy
    // host. The app's own refresh gives up after 25 s.
    match run_command_with_timeout(cmd, Duration::from_secs(20)) {
        Some(raw) => parse_claude_usage_json(&raw),
        None => Vec::new(),
    }
}

fn collect_agy() -> Vec<UsageProvider> {
    let Some(bin) = resolve_bin("agy") else {
        return Vec::new();
    };
    let mut cmd = Command::new(bin);
    cmd.args(["usage", "--json"])
        .env("AGY_CLI_DISABLE_AUTO_UPDATE", "1");
    match run_command_with_timeout(cmd, Duration::from_secs(10)) {
        Some(raw) => parse_agy_usage_json(&raw),
        None => Vec::new(),
    }
}

fn collect_codex() -> Option<UsageProvider> {
    let bin = resolve_bin("codex")?;
    let mut cmd = Command::new(bin);
    cmd.args(["app-server", "--stdio"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .process_group(0);
    let mut child = cmd.spawn().ok()?;
    let pid = child.id();
    let mut stdin = child.stdin.take()?;
    let stdout = child.stdout.take()?;

    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let _ = writeln!(
            stdin,
            "{}",
            json!({
                "id": 1,
                "method": "initialize",
                "params": { "clientInfo": { "name": "rawtty-usage", "version": "1" } }
            })
        );
        let _ = stdin.flush();

        let mut reader = BufReader::new(stdout);
        let mut line = String::new();
        let deadline = Instant::now() + Duration::from_secs(7);
        while Instant::now() < deadline {
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) | Err(_) => return,
                Ok(_) => {
                    if let Ok(v) = serde_json::from_str::<Value>(&line) {
                        if v.get("id").and_then(|x| x.as_u64()) == Some(1) {
                            break;
                        }
                    }
                }
            }
        }
        let _ = writeln!(stdin, "{}", json!({"method": "initialized"}));
        let _ = writeln!(
            stdin,
            "{}",
            json!({"id": 2, "method": "account/rateLimits/read"})
        );
        let _ = stdin.flush();

        while Instant::now() < deadline {
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) | Err(_) => return,
                Ok(_) => {
                    if let Ok(v) = serde_json::from_str::<Value>(&line) {
                        if v.get("id").and_then(|x| x.as_u64()) == Some(2) {
                            let _ = tx.send(parse_codex_ratelimits_json(&line));
                            return;
                        }
                    }
                }
            }
        }
    });

    let res = rx.recv_timeout(Duration::from_secs(8)).ok().flatten();
    kill_process_group(pid);
    let _ = child.kill();
    let _ = child.wait();
    res
}

/// The script named by `RAWTTY_USAGE_SCRIPT`, if any.
fn configured_usage_script() -> Option<PathBuf> {
    std::env::var("RAWTTY_USAGE_SCRIPT")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
}

/// A local `herdr_usage.py`, if installed.
fn default_usage_script() -> Option<PathBuf> {
    std::env::var("HOME")
        .ok()
        .map(|h| PathBuf::from(h).join("dev/infra/cw/lib/herdr_usage.py"))
}

fn collect_script_usage(script: Option<PathBuf>, timeout: Duration) -> Vec<UsageProvider> {
    let Some(script) = script.filter(|p| p.is_file()) else {
        return Vec::new();
    };
    let Some(py_bin) = resolve_bin("python3") else {
        return Vec::new();
    };
    let mut cmd = Command::new(py_bin);
    cmd.arg(&script).arg("--json");
    match run_command_with_timeout(cmd, timeout) {
        Some(raw) => parse_herdr_usage_json(&raw),
        None => Vec::new(),
    }
}

const SCRIPT_TIMEOUT: Duration = Duration::from_secs(22);

/// Collects live display-only quota across installed providers in parallel. `limit` is how long
/// the caller can wait in all, for the one collector that starts after another.
pub fn collect_usage_snapshot(limit: Option<Duration>) -> UsageSnapshot {
    let started = Instant::now();
    let t_agy = thread::spawn(collect_agy);
    let t_codex = thread::spawn(collect_codex);
    let t_claude = thread::spawn(collect_claude);
    // A script the user configured runs alongside the rest. The default script is slow (it runs
    // its own collectors one after another), so it runs only when the CLI gave no Claude figure.
    let t_script = configured_usage_script()
        .map(|s| thread::spawn(move || collect_script_usage(Some(s), SCRIPT_TIMEOUT)));

    let mut providers = Vec::new();
    if let Ok(mut agy) = t_agy.join() {
        providers.append(&mut agy);
    }
    let mut claude = t_claude.join().unwrap_or_default();
    let have_claude = claude.iter().any(|p| p.id == "claude");
    providers.append(&mut claude);
    let mut script = match t_script {
        Some(t) => t.join().unwrap_or_default(),
        None if !have_claude => {
            let left = limit.map_or(SCRIPT_TIMEOUT, |l| l.saturating_sub(started.elapsed()));
            // Under a second it could not finish.
            if left < Duration::from_secs(1) {
                Vec::new()
            } else {
                collect_script_usage(default_usage_script(), left.min(SCRIPT_TIMEOUT))
            }
        }
        None => Vec::new(),
    };
    // The script's Claude figure (all-models week only) is the fallback, not a duplicate.
    script.retain(|p| !(have_claude && p.id == "claude"));
    providers.append(&mut script);
    if let Ok(Some(codex)) = t_codex.join() {
        providers.push(codex);
    }

    UsageSnapshot {
        schema_version: 1,
        updated_at_ms: now_epoch_ms(),
        providers,
    }
}

async fn read_rpc_reply_by_id<R: AsyncBufReadExt + Unpin>(
    reader: &mut R,
    expected_id: u64,
) -> Result<Value, String> {
    let mut line = String::new();
    for _ in 0..32 {
        line.clear();
        let n = reader
            .read_line(&mut line)
            .await
            .map_err(|e| format!("read rpc id={expected_id}: {e}"))?;
        if n == 0 {
            return Err("herdr-core socket EOF".into());
        }
        if let Ok(val) = serde_json::from_str::<Value>(&line) {
            if val.get("id").and_then(|v| v.as_u64()) == Some(expected_id) {
                return Ok(val);
            }
        }
    }
    Err(format!("RPC reply id={expected_id} not received"))
}

/// Publishes `snapshot` into local `herdr-core`'s `doc.set("rawtty-usage")` document
/// with a bounded 10s I/O timeout and strict JSON-RPC ID matching.
pub async fn publish_usage_doc(sock: &Path, snapshot: &UsageSnapshot) -> Result<(), String> {
    tokio::time::timeout(Duration::from_secs(10), async move {
        let stream = UnixStream::connect(sock)
            .await
            .map_err(|e| format!("connect {}: {e}", sock.display()))?;
        let (read_half, mut write_half) = stream.into_split();
        let mut reader = TokioBufReader::new(read_half);

        let hello = json!({"jsonrpc":"2.0","id":1,"method":"hello","params":{"framed":false,"generation":1}});
        write_half
            .write_all(format!("{hello}\n").as_bytes())
            .await
            .map_err(|e| format!("write hello: {e}"))?;
        let _ = read_rpc_reply_by_id(&mut reader, 1).await?;

        for attempt in 0..2u64 {
            let get_id = 10 + attempt * 2;
            let get_req = json!({
                "jsonrpc": "2.0",
                "id": get_id,
                "method": "doc.get",
                "params": { "name": USAGE_DOC_NAME }
            });
            write_half
                .write_all(format!("{get_req}\n").as_bytes())
                .await
                .map_err(|e| format!("write doc.get: {e}"))?;
            let get_val = read_rpc_reply_by_id(&mut reader, get_id).await?;
            let version = get_val
                .pointer("/result/version")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);

            let set_id = get_id + 1;
            let set_req = json!({
                "jsonrpc": "2.0",
                "id": set_id,
                "method": "doc.set",
                "params": {
                    "name": USAGE_DOC_NAME,
                    "version": version,
                    "value": snapshot
                }
            });
            write_half
                .write_all(format!("{set_req}\n").as_bytes())
                .await
                .map_err(|e| format!("write doc.set: {e}"))?;
            let set_val = read_rpc_reply_by_id(&mut reader, set_id).await?;
            if set_val.get("error").is_none() {
                return Ok(());
            }
        }
        Err("doc.set rawtty-usage failed after version retry".into())
    })
    .await
    .map_err(|_| "publish_usage_doc timed out after 10s".to_string())?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_agy_codex_and_herdr_usage_payloads() {
        let agy_raw = r#"{
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"window": "weekly", "remaining_fraction": 0.69, "reset_time": "2026-12-13T02:29:52Z"},
                    {"window": "5h", "remaining_fraction": 0.91, "reset_time": "2026-12-09T00:16:23Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"window": "weekly", "remaining_fraction": 0.50, "reset_time": "1970-01-01T00:00:00Z"}
                  ]
                },
                {
                  "name": "Claude extras",
                  "buckets": [
                    {"window": "5h", "remaining_fraction": 0.80},
                    {"window": "weekly", "remaining_fraction": 0.10, "reset_time": "2026-12-14T01:00:00Z"}
                  ]
                }
              ]
            }
          }
        }"#;
        let agy = parse_agy_usage_json(agy_raw);
        assert_eq!(agy.len(), 2); // duplicate agy_3p merged cleanly!
        assert_eq!(agy[0].id, "gemini");
        assert_eq!(agy[0].windows[0].label, "5h");
        assert_eq!(agy[0].windows[0].used_percent, 9);
        assert_eq!(agy[0].windows[1].label, "7d");
        assert_eq!(agy[0].windows[1].used_percent, 31);
        assert_eq!(agy[1].id, "agy_3p");
        assert_eq!(agy[1].windows.len(), 2);
        assert_eq!(agy[1].windows[0].label, "5h");
        assert_eq!(agy[1].windows[0].used_percent, 20);
        // Same-label merge keeps the higher utilization (90% over 50%) and its real reset_at.
        assert_eq!(agy[1].windows[1].label, "7d");
        assert_eq!(agy[1].windows[1].used_percent, 90);
        assert_eq!(
            agy[1].windows[1].reset_at.as_deref(),
            Some("2026-12-14T01:00:00Z")
        );

        let codex_raw = r#"{"id":2,"result":{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":7,"windowDurationMins":43200,"resetsAt":1797089205},"secondary":null}}}}"#;
        let codex = parse_codex_ratelimits_json(codex_raw).expect("codex parsed");
        assert_eq!(codex.id, "codex");
        assert_eq!(codex.windows[0].label, "30d");
        assert_eq!(codex.windows[0].used_percent, 7);
        assert!(codex.windows[0].reset_at.as_deref().unwrap().starts_with("2026-12-"));

        let herdr_raw = r#"{"claude":{"week_used_percent":82.0,"five_hour_used_percent":null},"muse":{"week_used_percent":null}}"#;
        let herdr = parse_herdr_usage_json(herdr_raw);
        assert_eq!(herdr.len(), 1);
        assert_eq!(herdr[0].id, "claude");
        assert_eq!(herdr[0].windows[0].label, "7d");
        assert_eq!(herdr[0].windows[0].used_percent, 82);
    }

    #[test]
    fn parses_claude_usage_lines_into_claude_and_per_model_providers() {
        let raw = json!({
            "num_turns": 0,
            "total_cost_usd": 0,
            "result": "You are currently using your subscription\n\n\
Current session: 12.4% used · resets 3pm (Europe/London)\n\
Current week (all models): 15% used · day 6 of 7 · resets Dec 14, 1am (Europe/London)\n\
Current week (Fable): 27% used · resets Dec 14, 1am (Europe/London)\n\n\
Last 24h · 753 requests · 11 sessions\n  76%  Start fresh when you switch tasks"
        })
        .to_string();
        let got = parse_claude_usage_json(&raw);
        assert_eq!(got.len(), 2);
        assert_eq!(got[0].id, "claude");
        let labels: Vec<_> = got[0].windows.iter().map(|w| (w.label.as_str(), w.used_percent)).collect();
        assert_eq!(labels, [("5h", 12), ("7d", 15)]);
        assert_eq!(got[0].windows[0].reset_label.as_deref(), Some("3pm"));
        assert_eq!(got[0].windows[1].reset_label.as_deref(), Some("Dec 14, 1am"));
        assert_eq!((got[1].id.as_str(), got[1].name.as_str()), ("claude_fable", "Claude Fable"));
        assert_eq!(got[1].windows[0].used_percent, 27);

        // A percentage that is not a number is skipped, not shown as 0%.
        let nan = raw.replace("12.4% used", "NaN% used");
        assert_eq!(parse_claude_usage_json(&nan)[0].windows[0].label, "7d");

        // A reply that called a model is not a usage report.
        let spent = raw.replace("\"num_turns\":0", "\"num_turns\":1");
        assert!(parse_claude_usage_json(&spent).is_empty());
    }
}
