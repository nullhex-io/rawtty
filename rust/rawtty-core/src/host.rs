//! Multiplexed persistent `herdr-core` host connection manager.
//!
//! Architecture invariants (from Milestone 1 Council synthesis):
//! - One persistent framed SSH connection (`herdr-core connect`) per active host.
//! - Dedicated non-blocking reader demux task + prioritized frame writer (`CREDIT`/`CLOSE`/
//!   `terminal.interrupt` jump ahead of keystrokes and normal RPCs).
//! - Channel 0 async request-ID correlated JSON-RPC map (long `terminal.send` never blocks
//!   `terminal.interrupt`, `terminal.label`, or liveness pings).
//! - Channel E (`events.subscribe`) is the sole authoritative source of truth for the terminal
//!   table; snapshots replace state wholesale on connect/reconnect.
//! - Every `terminal.attach` creates a fresh `VtEngine` with a monotonic `attach_gen` and binds
//!   all input/resize actions through `AttachInputGate(conn_epoch, attach_gen, terminal_address)`.
//! - `HostKeyMismatch` and `AuthFailed` halt immediately (zero auto-retry storms); transient
//!   network loss reconnects with exponential backoff and zero keystroke replay.

use crate::protocol::{
    handshake_framed, read_frame, records_from_value, write_frame, AttachInputGate, AttachResultWire,
    DocGetResultWire, Frame, FrameKind, JsonRpcRequest, JsonRpcResponse, ProtocolError,
    TemplateInfoWire, TemplatesResultWire, TerminalReadResultWire, TerminalRecordWire,
    TerminalStatusWire, CREDIT_BATCH_THRESHOLD,
};
use crate::session::runtime;
use crate::ssh::{connect_raced_strict, HostConfig, SshConnectError};
use crate::vt::{ClipboardText, TerminalSnapshot, VtEngine};
use base64::Engine as _;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};
use tokio::time::{timeout, Instant};

const HIGH_WRITER_CAP: usize = 256;
const DEMUX_FRAME_QUEUE_CAP: usize = 512;
const MAX_EVENT_LINE_BUF_BYTES: usize = 4 * 1024 * 1024;
const CMD_QUEUE_CAP: usize = 128;
const FRAME_COALESCE_INTERVAL: Duration = Duration::from_millis(8);
const RESIZE_DEBOUNCE_INTERVAL: Duration = Duration::from_millis(120);
const RPC_TIMEOUT: Duration = Duration::from_secs(12);
const PUT_RPC_TIMEOUT: Duration = Duration::from_secs(30);
/// The host gives up on the read itself after 15 s; the rest is for 8 MB on a slow connection.
const READ_FILE_RPC_TIMEOUT: Duration = Duration::from_secs(75);
const SEND_RPC_TIMEOUT: Duration = Duration::from_secs(75);
const PING_TIMEOUT: Duration = Duration::from_secs(4);
const ATTACH_HISTORY_LINES: u32 = 2000;
pub const MAX_PUT_FILE_BYTES: usize = 8 * 1024 * 1024;

#[derive(Debug, Clone)]
pub struct HostSpaceInfo {
    pub id: String,
    pub name: String,
    pub folder: String,
}

#[derive(Debug, Clone)]
pub struct HostTerminalInfo {
    pub address: String,
    pub name: Option<String>,
    pub title: String,
    pub cwd: String,
    pub state: String,
    pub cols: u16,
    pub rows: u16,
    pub created_ms: u64,
    pub finished_ms: Option<u64>,
    pub exit_code: Option<i32>,
    pub reason: Option<String>,
    pub reported: bool,
    pub status_state: Option<String>,
    pub status_kind: Option<String>,
    pub status_app: Option<String>,
    pub status_title: Option<String>,
    pub status_msg: Option<String>,
    pub status_progress: Option<u8>,
    pub status_ms: Option<u64>,
    pub turn: u64,
    pub seen_turn: u64,
    pub space_id: Option<String>,
    pub tab_id: Option<String>,
    pub where_label: Option<String>,
    pub foreground_name: Option<String>,
    pub parent: Option<String>,
    pub template: Option<String>,
    pub keep: bool,
    /// Its subagents and background tasks, as the program reports them.
    pub tasks: Vec<HostTaskInfo>,
}

/// One thing a program reports on besides itself: a subagent or a background task.
#[derive(Debug, Clone)]
pub struct HostTaskInfo {
    pub id: String,
    pub state: String,
    pub title: String,
    pub msg: String,
}

fn tasks_from_records(records: &HashMap<String, TerminalStatusWire>) -> Vec<HostTaskInfo> {
    let mut tasks: Vec<HostTaskInfo> = records
        .iter()
        .map(|(id, r)| HostTaskInfo {
            id: id.clone(),
            state: r.state.clone().unwrap_or_default(),
            title: r.title.clone().unwrap_or_default(),
            msg: r.msg.clone().unwrap_or_default(),
        })
        .collect();
    // The host sends a map; keep the order steady between updates.
    tasks.sort_by(|a, b| a.id.cmp(&b.id));
    tasks
}

impl From<&TerminalRecordWire> for HostTerminalInfo {
    fn from(t: &TerminalRecordWire) -> Self {
        let seen_turn = t
            .labels
            .get("herdr.seen")
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(0);
        Self {
            address: t.address.clone(),
            name: t.name.clone(),
            title: t.title.clone(),
            cwd: t.cwd.clone(),
            state: t.state.clone(),
            cols: t.cols,
            rows: t.rows,
            created_ms: t.created_ms,
            finished_ms: t.finished_ms,
            exit_code: t.exit_code,
            reason: t.reason.clone(),
            reported: t.reported,
            status_state: t.status.as_ref().and_then(|s| s.state.clone()),
            status_kind: t.status.as_ref().and_then(|s| s.kind.clone()),
            status_app: t.status.as_ref().and_then(|s| s.app.clone()),
            status_title: t.status.as_ref().and_then(|s| s.title.clone()),
            status_msg: t.status.as_ref().and_then(|s| s.msg.clone()),
            status_progress: t.status.as_ref().and_then(|s| s.progress),
            status_ms: t.status_ms,
            turn: t.turn,
            seen_turn,
            space_id: t.labels.get("herdr.space").cloned(),
            tab_id: t.labels.get("herdr.tab").cloned(),
            where_label: t.labels.get("where").cloned(),
            foreground_name: t.foreground.as_ref().map(|f| f.name.clone()),
            parent: t.parent.clone(),
            template: t.template.clone(),
            keep: t.keep,
            tasks: tasks_from_records(&t.records),
        }
    }
}

#[derive(Debug, Clone)]
pub struct RemoteTemplateInfo {
    pub name: String,
    pub command: String,
    pub description: String,
}

#[derive(Debug, Clone)]
pub struct PromptSendOutcome {
    pub delivered: bool,
    pub status: Option<String>,
    pub turn: u64,
    pub detail: String,
}

#[derive(Debug, Clone)]
pub struct PutFileOutcome {
    pub path: String,
    pub bytes: u64,
}

#[derive(Debug, Clone)]
pub struct HostEvent {
    /// One of:
    /// - "connection_state" (`state`, `route`, `detail`)
    /// - "state_sync" (`core_id`, `core_name`, `terminals`, `spaces`)
    /// - "attach_ready" (`terminal_address`, `attach_gen`)
    /// - "terminal_snapshot" (`terminal_address`, `attach_gen`, `snapshot`)
    /// - "clipboard" (`terminal_address`, `attach_gen`, `detail`: the text a program copied,
    ///   or none when it was too large to take)
    /// - "terminal_ended" (`terminal_address`, `attach_gen`, `exit_code`, `detail`)
    /// - "activity" (`terminal_address`, `state`, `detail`, `turn`)
    /// - "error" (`detail`)
    pub kind: String,
    pub state: Option<String>,
    pub route: Option<String>,
    pub detail: Option<String>,
    pub core_id: Option<String>,
    pub core_name: Option<String>,
    pub terminals: Vec<HostTerminalInfo>,
    pub spaces: Vec<HostSpaceInfo>,
    pub terminal_address: Option<String>,
    pub attach_gen: u64,
    pub snapshot: Option<TerminalSnapshot>,
    pub exit_code: Option<i32>,
    pub turn: u64,
}

impl HostEvent {
    fn base(kind: &str) -> Self {
        Self {
            kind: kind.to_string(),
            state: None,
            route: None,
            detail: None,
            core_id: None,
            core_name: None,
            terminals: Vec::new(),
            spaces: Vec::new(),
            terminal_address: None,
            attach_gen: 0,
            snapshot: None,
            exit_code: None,
            turn: 0,
        }
    }

    pub fn connection_state(
        state: impl Into<String>,
        route: impl Into<String>,
        detail: impl Into<String>,
    ) -> Self {
        let mut e = Self::base("connection_state");
        e.state = Some(state.into());
        e.route = Some(route.into());
        e.detail = Some(detail.into());
        e
    }

    pub fn state_sync(
        core_id: String,
        core_name: String,
        terminals: Vec<HostTerminalInfo>,
        spaces: Vec<HostSpaceInfo>,
    ) -> Self {
        let mut e = Self::base("state_sync");
        e.core_id = Some(core_id);
        e.core_name = Some(core_name);
        e.terminals = terminals;
        e.spaces = spaces;
        e
    }

    /// `detail` is "observe" for a watch-only attach, on which the host types nothing.
    pub fn attach_ready(terminal_address: String, attach_gen: u64, observe: bool) -> Self {
        let mut e = Self::base("attach_ready");
        e.terminal_address = Some(terminal_address);
        e.attach_gen = attach_gen;
        e.detail = observe.then(|| "observe".to_string());
        e
    }

    pub fn terminal_snapshot(
        terminal_address: String,
        attach_gen: u64,
        snapshot: TerminalSnapshot,
    ) -> Self {
        let mut e = Self::base("terminal_snapshot");
        e.terminal_address = Some(terminal_address);
        e.attach_gen = attach_gen;
        e.snapshot = Some(snapshot);
        e
    }

    pub fn clipboard(terminal_address: String, attach_gen: u64, copied: ClipboardText) -> Self {
        let mut e = Self::base("clipboard");
        e.terminal_address = Some(terminal_address);
        e.attach_gen = attach_gen;
        e.detail = match copied {
            ClipboardText::Text(text) => Some(text),
            ClipboardText::TooLarge => None,
        };
        e
    }

    pub fn terminal_ended(
        terminal_address: String,
        attach_gen: u64,
        exit_code: Option<i32>,
        reason: String,
    ) -> Self {
        let mut e = Self::base("terminal_ended");
        e.terminal_address = Some(terminal_address);
        e.attach_gen = attach_gen;
        e.exit_code = exit_code;
        e.detail = Some(reason);
        e
    }

    pub fn activity(
        terminal_address: String,
        state: String,
        detail: String,
        turn: u64,
    ) -> Self {
        let mut e = Self::base("activity");
        e.terminal_address = Some(terminal_address);
        e.state = Some(state);
        e.detail = Some(detail);
        e.turn = turn;
        e
    }

    pub fn usage_sync(usage_json: String) -> Self {
        let mut e = Self::base("usage_sync");
        e.detail = Some(usage_json);
        e
    }
}

enum HostCmd {
    Attach {
        terminal_id: String,
        cols: u16,
        rows: u16,
        resumed: bool,
        observe: bool,
    },
    Detach,
    Input {
        conn_epoch: u64,
        attach_gen: u64,
        terminal_id: String,
        data: Vec<u8>,
    },
    Resize {
        conn_epoch: u64,
        attach_gen: u64,
        terminal_id: String,
        cols: u16,
        rows: u16,
    },
    Scroll {
        conn_epoch: u64,
        attach_gen: u64,
        terminal_id: String,
        delta_lines: i32,
        /// Never sends the scroll to the program.
        history_only: bool,
    },
    SelectionText {
        conn_epoch: u64,
        attach_gen: u64,
        terminal_id: String,
        epoch: u32,
        start: (u32, u16),
        end: (u32, u16),
        reply: oneshot::Sender<Result<String, String>>,
    },
    Rpc {
        method: String,
        params: Value,
        priority: bool,
        timeout_dur: Duration,
        reply: oneshot::Sender<Result<Value, String>>,
    },
    Ping,
    Reconnect,
    Disconnect,
}

#[derive(Clone)]
struct HostEntry {
    reg_id: u64,
    cmd_tx: mpsc::Sender<HostCmd>,
    input_gate: Arc<AttachInputGate>,
}

static NEXT_HOST_REG_ID: AtomicU64 = AtomicU64::new(1);
static HOSTS: OnceLock<Mutex<HashMap<String, HostEntry>>> = OnceLock::new();

fn hosts_map() -> &'static Mutex<HashMap<String, HostEntry>> {
    HOSTS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn connect_host<F>(host_id: String, config: HostConfig, emit: F) -> Result<(), String>
where
    F: Fn(HostEvent) -> bool + Send + Sync + 'static,
{
    let reg_id = NEXT_HOST_REG_ID.fetch_add(1, Ordering::Relaxed);
    let (cmd_tx, cmd_rx) = mpsc::channel(CMD_QUEUE_CAP);
    let input_gate = Arc::new(AttachInputGate::new());

    {
        let mut map = hosts_map().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(prev) = map.remove(&host_id) {
            prev.input_gate.on_connection_lost();
            let _ = prev.cmd_tx.try_send(HostCmd::Disconnect);
        }
        map.insert(
            host_id.clone(),
            HostEntry {
                reg_id,
                cmd_tx,
                input_gate: Arc::clone(&input_gate),
            },
        );
    }

    let emit = Arc::new(emit);
    runtime().spawn(async move {
        run_host_supervisor(host_id.clone(), reg_id, config, cmd_rx, input_gate, emit).await;
        let mut map = hosts_map().lock().unwrap_or_else(|e| e.into_inner());
        if map.get(&host_id).is_some_and(|e| e.reg_id == reg_id) {
            map.remove(&host_id);
        }
    });

    Ok(())
}

fn get_entry(host_id: &str) -> Result<HostEntry, String> {
    hosts_map()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(host_id)
        .cloned()
        .ok_or_else(|| format!("Host '{host_id}' is not connected"))
}

pub fn disconnect_host(host_id: &str) -> Result<(), String> {
    let prev = hosts_map()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(host_id);
    if let Some(entry) = prev {
        entry.input_gate.on_connection_lost();
        let _ = entry.cmd_tx.try_send(HostCmd::Disconnect);
    }
    Ok(())
}

pub fn ping_host(host_id: &str) -> Result<(), String> {
    let entry = get_entry(host_id)?;
    let _ = entry.cmd_tx.try_send(HostCmd::Ping);
    Ok(())
}

pub fn reconnect_host(host_id: &str) -> Result<(), String> {
    let entry = get_entry(host_id)?;
    entry.input_gate.on_connection_lost();
    let _ = entry.cmd_tx.try_send(HostCmd::Reconnect);
    Ok(())
}

pub fn attach_host_terminal(
    host_id: &str,
    terminal_id: String,
    cols: u16,
    rows: u16,
    resumed: bool,
    observe: bool,
) -> Result<(), String> {
    let entry = get_entry(host_id)?;
    entry
        .cmd_tx
        .try_send(HostCmd::Attach {
            terminal_id,
            cols: cols.max(10),
            rows: rows.max(4),
            resumed,
            observe,
        })
        .map_err(|_| "Host command queue full".to_string())
}

pub fn detach_host_terminal(host_id: &str) -> Result<(), String> {
    let entry = get_entry(host_id)?;
    let _ = entry.cmd_tx.try_send(HostCmd::Detach);
    Ok(())
}

pub fn host_send_input(
    host_id: &str,
    terminal_id: String,
    attach_gen: u64,
    data: Vec<u8>,
) -> Result<(), String> {
    if data.is_empty() {
        return Ok(());
    }
    let entry = get_entry(host_id)?;
    // Hard safety invariant: drop immediately if disconnected or bound to another terminal/attach.
    let Some(conn_epoch) = entry.input_gate.validate(&terminal_id, attach_gen) else {
        return Ok(());
    };
    let _ = entry.cmd_tx.try_send(HostCmd::Input {
        conn_epoch,
        attach_gen,
        terminal_id,
        data,
    });
    Ok(())
}

pub fn host_send_resize(
    host_id: &str,
    terminal_id: String,
    attach_gen: u64,
    cols: u16,
    rows: u16,
) -> Result<(), String> {
    let entry = get_entry(host_id)?;
    // Even if attach isn't ready yet (e.g. fold/unfold mid-attach or mid-reconnect),
    // forward the geometry so `desired_attach` updates immediately.
    let conn_epoch = entry.input_gate.validate(&terminal_id, attach_gen).unwrap_or(0);
    let _ = entry.cmd_tx.try_send(HostCmd::Resize {
        conn_epoch,
        attach_gen,
        terminal_id,
        cols: cols.max(10),
        rows: rows.max(4),
    });
    Ok(())
}

pub fn host_scroll_terminal(
    host_id: &str,
    delta_lines: i32,
    history_only: bool,
) -> Result<(), String> {
    let entry = get_entry(host_id)?;
    let Some((conn_epoch, attach_gen, terminal_id)) = entry.input_gate.snapshot_ready() else {
        return Ok(());
    };
    let _ = entry.cmd_tx.try_send(HostCmd::Scroll {
        conn_epoch,
        attach_gen,
        terminal_id,
        delta_lines,
        history_only,
    });
    Ok(())
}

pub fn host_selection_text(
    host_id: &str,
    epoch: u32,
    start: (u32, u16),
    end: (u32, u16),
) -> Result<String, String> {
    const LOST: &str = "The session is not connected";
    let entry = get_entry(host_id)?;
    let (conn_epoch, attach_gen, terminal_id) = entry.input_gate.snapshot_ready().ok_or(LOST)?;
    let (reply, rx) = oneshot::channel();
    entry
        .cmd_tx
        .try_send(HostCmd::SelectionText {
            conn_epoch,
            attach_gen,
            terminal_id,
            epoch,
            start,
            end,
            reply,
        })
        .map_err(|_| "Host command queue busy".to_string())?;
    // An unanswered command is dropped when the connection or the attach has gone.
    runtime().block_on(async move {
        match timeout(PING_TIMEOUT, rx).await {
            Ok(Ok(res)) => res,
            _ => Err(LOST.into()),
        }
    })
}

fn call_host_rpc_blocking(
    host_id: &str,
    method: &str,
    params: Value,
    priority: bool,
    timeout_dur: Duration,
) -> Result<Value, String> {
    let entry = get_entry(host_id)?;
    let (tx, rx) = oneshot::channel();
    entry
        .cmd_tx
        .try_send(HostCmd::Rpc {
            method: method.to_string(),
            params,
            priority,
            timeout_dur,
            reply: tx,
        })
        .map_err(|_| "Host command queue busy".to_string())?;
    runtime().block_on(async move {
        match timeout(timeout_dur + Duration::from_secs(2), rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err("Host disconnected while waiting for RPC".into()),
            Err(_) => Err(format!("RPC '{method}' timed out")),
        }
    })
}

pub fn host_send_prompt(
    host_id: &str,
    terminal_id: &str,
    text: &str,
) -> Result<PromptSendOutcome, String> {
    match call_host_rpc_blocking(
        host_id,
        "terminal.send",
        json!({
            "terminal": terminal_id,
            "text": text,
        }),
        false,
        SEND_RPC_TIMEOUT,
    ) {
        Ok(val) => {
            let status = val.get("status").and_then(|v| v.as_str()).map(|s| s.to_string());
            let turn = val.get("turn").and_then(|v| v.as_u64()).unwrap_or(0);
            let delivered = !matches!(status.as_deref(), Some("blocked") | Some("rejected"));
            let detail = match status.as_deref() {
                Some(s) if !s.is_empty() => s.to_string(),
                _ => "Delivered".to_string(),
            };
            Ok(PromptSendOutcome {
                delivered,
                status,
                turn,
                detail,
            })
        }
        Err(e) => {
            let uncertain = e.contains("timed out")
                || e.contains("Connection closed")
                || e.contains("disconnected")
                || e.contains("dropped");
            if uncertain {
                Ok(PromptSendOutcome {
                    delivered: false,
                    status: Some("delivery_unknown".into()),
                    turn: 0,
                    detail: format!("Delivery unknown ({e})"),
                })
            } else {
                Err(e)
            }
        }
    }
}

pub fn host_interrupt_terminal(host_id: &str, terminal_id: &str) -> Result<String, String> {
    let val = call_host_rpc_blocking(
        host_id,
        "terminal.interrupt",
        json!({
            "terminal": terminal_id,
            "timeout": 3.0,
        }),
        true, // Highest priority - never stalls behind terminal.send!
        RPC_TIMEOUT,
    )?;
    let outcome = val
        .get("outcome")
        .and_then(|v| v.as_str())
        .unwrap_or("sent")
        .to_string();
    Ok(outcome)
}

pub fn host_mark_seen(host_id: &str, terminal_id: &str, turn: u64) -> Result<(), String> {
    let _ = call_host_rpc_blocking(
        host_id,
        "terminal.label",
        json!({
            "terminal": terminal_id,
            "labels": {
                "herdr.seen": turn.to_string(),
            }
        }),
        false,
        RPC_TIMEOUT,
    )?;
    Ok(())
}

pub fn host_read_terminal_text(
    host_id: &str,
    terminal_id: &str,
    lines: u32,
) -> Result<String, String> {
    let val = call_host_rpc_blocking(
        host_id,
        "terminal.read",
        json!({
            "terminal": terminal_id,
            "lines": lines.clamp(20, 500),
        }),
        false,
        RPC_TIMEOUT,
    )?;
    let parsed: TerminalReadResultWire =
        serde_json::from_value(val).map_err(|e| format!("Invalid terminal.read reply: {e}"))?;
    Ok(parsed.into_text())
}

/// The uncommitted work in a session's folder, as git on the host reports it.
#[derive(Debug, Clone)]
pub struct HostGitChanges {
    /// `git status --short`: one line per changed or untracked file.
    pub status: String,
    /// `git diff HEAD`: the staged and unstaged changes to tracked files. When that fails,
    /// as it does before the first commit, one line saying why.
    pub diff: String,
    /// The host kept less than all of what git wrote.
    pub truncated: bool,
}

/// Runs git with fixed arguments in `cwd` on the host, without a shell, and returns what
/// it wrote and whether the host kept less than all of it.
fn host_git(host_id: &str, cwd: &str, args: &[&str]) -> Result<(Vec<u8>, bool), String> {
    // Read only: no pager or external diff program, and no index lock or file-monitor hook
    // that could get in the way of the agent working in the same folder.
    let mut argv = vec!["git", "--no-pager", "-c", "core.quotepath=off", "-c", "core.fsmonitor=false"];
    argv.extend_from_slice(args);
    let val = call_host_rpc_blocking(
        host_id,
        "machine.exec",
        json!({
            "argv": argv,
            "cwd": cwd,
            "env": { "GIT_OPTIONAL_LOCKS": "0" },
            "timeout": 15.0,
        }),
        false,
        Duration::from_secs(18),
    )?;
    let decode = |key: &str| {
        val.get(key)
            .and_then(|v| v.as_str())
            .and_then(|s| base64::engine::general_purpose::STANDARD.decode(s).ok())
            .unwrap_or_default()
    };
    if val.get("timed_out").and_then(|v| v.as_bool()).unwrap_or(false) {
        return Err("git took too long".to_string());
    }
    if val.get("code").and_then(|v| v.as_i64()) != Some(0) {
        let stderr = decode("stderr");
        let first = String::from_utf8_lossy(&stderr).lines().next().unwrap_or("").trim().to_string();
        return Err(if first.is_empty() { "git failed".to_string() } else { first });
    }
    let truncated = val.get("truncated").and_then(|v| v.as_bool()).unwrap_or(false);
    Ok((decode("stdout"), truncated))
}

pub fn host_git_changes(host_id: &str, cwd: &str) -> Result<HostGitChanges, String> {
    let (status, status_cut) = host_git(host_id, cwd, &["status", "--short"])?;
    // The file list stands on its own: a failing diff must not take it away.
    let (diff, diff_cut) =
        match host_git(
            host_id,
            cwd,
            // The fixed prefixes keep the file lines as the viewer expects them, whatever
            // the user's git settings say.
            &["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", "HEAD"],
        ) {
            Ok((bytes, cut)) => (String::from_utf8_lossy(&bytes).into_owned(), cut),
            Err(e) => (format!("No diff: {e}"), false),
        };
    Ok(HostGitChanges {
        status: String::from_utf8_lossy(&status).into_owned(),
        diff,
        truncated: status_cut || diff_cut,
    })
}

/// A file read from the host.
#[derive(Debug, Clone)]
pub struct HostFile {
    /// The absolute path with every symbolic link followed.
    pub path: String,
    pub data: Vec<u8>,
    /// The line number, if one was taken off the end of the path that was asked for.
    pub line: Option<u32>,
}

/// Below the 8,388,608 bytes of output `machine.exec` keeps, with room for the header.
pub(crate) const MAX_READ_FILE_BYTES: u64 = 8_000_000;
const MAX_READ_PATH_BYTES: usize = 4096;

/// Prints NUL-ended fields, a byte no path can hold: a verdict, the path, a detail, then for
/// "ok" the file itself. `$1` is the most bytes to print; the rest are the paths to try, the
/// first that exists wins. POSIX only: not every macOS has `readlink -f` or `realpath`.
const READ_FILE_SCRIPT: &str = r#"
max=$1
shift
while :; do
  case $1 in
    '~/'*) p=${HOME:?is not set}/${1#??} ;;
    /*) p=$1 ;;
    *) p=${PWD%/}/$1 ;;
  esac
  if [ -e "$p" ] || [ $# -eq 1 ]; then break; fi
  shift
done
say() { printf '%s\0%s\0%s\0' "$1" "$p" "$2"; }

if [ ! -e "$p" ]; then
  case $(LC_ALL=C ls -d "$p" 2>&1) in
    *'Permission denied') say denied ;;
    *) say missing ;;
  esac
  exit 0
fi
kind=
if [ -d "$p" ]; then kind='a folder'
elif [ -p "$p" ]; then kind='a pipe'
elif [ -S "$p" ]; then kind='a socket'
elif [ -b "$p" ] || [ -c "$p" ]; then kind='a device'
elif [ ! -f "$p" ]; then kind='not a regular file'
fi
if [ -n "$kind" ]; then say kind "$kind"; exit 0; fi
if [ ! -r "$p" ]; then say denied; exit 0; fi

# The x keeps a newline at the end of a name, which $() would drop.
n=0
while [ -L "$p" ] && [ $n -lt 40 ]; do
  t=$(readlink "$p" && echo x) || exit 1
  t=${t%?x}
  case $t in
    /*) p=$t ;;
    *) p=${p%/*}/$t ;;
  esac
  n=$((n + 1))
done
d=$(cd -P "${p%/*}/" && pwd -P && echo x) || exit 1
d=${d%?x}
p=${d%/}/${p##*/}

size=$(wc -c <"$p") || exit 1
if [ $size -ge $max ]; then say large $size; exit 0; fi
say ok $#
head -c $max <"$p"
"#;

/// The paths to try for `path`, in order, each with the line number taken off its end.
fn read_file_candidates(path: &str) -> Vec<(&str, Option<u32>)> {
    let mut out = vec![(path, None)];
    let mut rest = path;
    for _ in 0..2 {
        let Some((base, digits)) = rest.rsplit_once(':') else { break };
        if base.is_empty() || digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
            break;
        }
        out.push((base, Some(digits.parse().unwrap_or(u32::MAX))));
        rest = base;
    }
    out
}

pub(crate) fn read_file_argv(cwd: &str, path: &str) -> Result<Vec<String>, String> {
    if path.is_empty() {
        return Err("No path to open".into());
    }
    if path.len() > MAX_READ_PATH_BYTES {
        return Err("The path is too long".into());
    }
    if path.chars().any(|c| c.is_control()) {
        return Err("The path has a line break or another control character in it".into());
    }
    if cwd.is_empty() && !path.starts_with('/') && !path.starts_with("~/") {
        return Err(format!("This session's folder is not known, so {path} cannot be found"));
    }
    let mut argv: Vec<String> = ["/bin/sh", "-c", READ_FILE_SCRIPT, "rawtty-read"].map(String::from).into();
    // One byte over the limit shows that a file grew past it after it was measured.
    argv.push((MAX_READ_FILE_BYTES + 1).to_string());
    argv.extend(read_file_candidates(path).iter().map(|(p, _)| p.to_string()));
    Ok(argv)
}

pub(crate) fn parse_read_file(path: &str, stdout: &[u8]) -> Result<HostFile, String> {
    let mut fields = stdout.splitn(4, |b| *b == 0);
    let mut text = || fields.next().map(|f| String::from_utf8_lossy(f).into_owned());
    let (Some(verdict), Some(found), Some(detail)) = (text(), text(), text()) else {
        return Err("The host's reply could not be read".into());
    };
    let data = fields.next().unwrap_or_default();
    let too_large = |bytes: u64| {
        // Rounded up, so that a file just over the limit does not read as being on it.
        let tenths = bytes.div_ceil(100_000);
        Err(format!(
            "Too large to open: {found} is {}.{} MB and the limit is {} MB",
            tenths / 10,
            tenths % 10,
            MAX_READ_FILE_BYTES / 1_000_000,
        ))
    };
    match verdict.as_str() {
        "ok" if data.len() as u64 > MAX_READ_FILE_BYTES => too_large(data.len() as u64),
        "ok" => {
            // The detail is how many paths were left when one existed.
            let line = detail
                .parse::<usize>()
                .ok()
                .and_then(|left| read_file_candidates(path).into_iter().rev().nth(left.checked_sub(1)?))
                .and_then(|(_, line)| line);
            Ok(HostFile { path: found, data: data.to_vec(), line })
        }
        "large" => too_large(detail.trim().parse().unwrap_or(MAX_READ_FILE_BYTES + 1)),
        "missing" => Err(format!("Not found: {found}")),
        "denied" => Err(format!("No permission to read {found}")),
        "kind" => Err(format!("Not a file that can be opened: {found} is {detail}")),
        _ => Err("The host's reply could not be read".into()),
    }
}

/// Reads one regular file on the host, whole or not at all. `path` may be absolute, start with
/// `~/`, or be relative to `cwd`, and may end in `:line` or `:line:column`.
pub fn host_read_file(host_id: &str, cwd: &str, path: &str) -> Result<HostFile, String> {
    let mut params = json!({ "argv": read_file_argv(cwd, path)?, "timeout": 15.0 });
    // Left out where it is not needed: a session's folder that is gone would fail the call.
    if !path.starts_with('/') && !path.starts_with("~/") {
        params["cwd"] = json!(cwd);
    }
    let too_slow = || format!("Reading {path} took too long");
    let val = call_host_rpc_blocking(host_id, "machine.exec", params, false, READ_FILE_RPC_TIMEOUT)
        .map_err(|e| if e.contains("timed out") { too_slow() } else { e })?;
    if val.get("timed_out").and_then(|v| v.as_bool()).unwrap_or(false) {
        return Err(too_slow());
    }
    let decode = |key: &str| {
        val.get(key)
            .and_then(|v| v.as_str())
            .and_then(|s| base64::engine::general_purpose::STANDARD.decode(s).ok())
    };
    if val.get("code").and_then(|v| v.as_i64()) != Some(0) {
        let stderr = decode("stderr").unwrap_or_default();
        let first = String::from_utf8_lossy(&stderr).lines().next().unwrap_or("").trim().to_string();
        return Err(format!("Could not read {path}: {}", if first.is_empty() { "the host gave no reason" } else { &first }));
    }
    let whole = !val.get("truncated").and_then(|v| v.as_bool()).unwrap_or(false);
    match decode("stdout") {
        Some(stdout) if whole => parse_read_file(path, &stdout),
        _ => Err(format!("The host did not send all of {path}")),
    }
}

pub fn host_list_templates(host_id: &str) -> Result<Vec<RemoteTemplateInfo>, String> {
    let val = call_host_rpc_blocking(host_id, "templates.list", json!({}), false, RPC_TIMEOUT)?;
    let parsed: TemplatesResultWire =
        serde_json::from_value(val).map_err(|e| format!("Invalid templates.list reply: {e}"))?;
    Ok(parsed
        .templates
        .into_iter()
        .filter(|t| t.error.is_none())
        .map(|t: TemplateInfoWire| RemoteTemplateInfo {
            name: t.name,
            command: t.command,
            description: t.description,
        })
        .collect())
}

pub fn host_create_terminal(
    host_id: &str,
    command_or_template: &str,
    cwd: Option<String>,
    name: Option<String>,
    space_id: Option<String>,
) -> Result<String, String> {
    let mut params = serde_json::Map::new();
    let trimmed = command_or_template.trim();
    if !trimmed.is_empty() {
        // Per `herdr-core` schema: omitting both argv & line launches the host user's default shell;
        // single plain token goes to `argv` (supports template names & binaries); shell expressions go to `line`.
        let has_shell_syntax = trimmed
            .chars()
            .any(|c| c.is_whitespace() || matches!(c, '|' | '&' | ';' | '>' | '<' | '$' | '`' | '"' | '\''));
        if has_shell_syntax {
            params.insert("line".into(), json!(trimmed));
        } else {
            params.insert("argv".into(), json!([trimmed]));
        }
    }
    if let Some(dir) = cwd.filter(|s| !s.trim().is_empty()) {
        params.insert("cwd".into(), json!(dir.trim()));
    }
    if let Some(n) = name.filter(|s| !s.trim().is_empty()) {
        params.insert("name".into(), json!(n.trim()));
    }
    if let Some(sp) = space_id.filter(|s| !s.trim().is_empty()) {
        params.insert("labels".into(), json!({ "herdr.space": sp.trim() }));
    }
    let val = call_host_rpc_blocking(
        host_id,
        "terminal.run",
        Value::Object(params),
        false,
        RPC_TIMEOUT,
    )?;
    val.get("address")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .ok_or_else(|| "terminal.run reply missing address".to_string())
}

pub fn host_kill_terminal(host_id: &str, terminal_id: &str) -> Result<(), String> {
    let _ = call_host_rpc_blocking(
        host_id,
        "terminal.kill",
        json!({ "terminal": terminal_id }),
        false,
        RPC_TIMEOUT,
    )?;
    Ok(())
}

pub(crate) fn sanitize_put_filename(raw: &str) -> String {
    let base = raw
        .trim()
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("");
    let cleaned: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else if c.is_whitespace() {
                '_'
            } else {
                '-'
            }
        })
        .collect();
    let trimmed = cleaned.trim_start_matches('.').trim_matches(['_', '-']);
    if trimmed.is_empty() {
        return "file".to_string();
    }
    // Only the extension is left of a name without one ASCII letter: do not make it hidden.
    let named = format!("file{trimmed}");
    let trimmed = if trimmed.starts_with('.') { &named } else { trimmed };
    if trimmed.len() <= 64 {
        return trimmed.to_string();
    }
    if let Some((stem, ext)) = trimmed.rsplit_once('.') {
        if !ext.is_empty() && ext.len() <= 10 {
            let max_stem = 63usize.saturating_sub(ext.len()).max(1);
            let stem_cut: String = stem.chars().take(max_stem).collect();
            return format!("{stem_cut}.{ext}");
        }
    }
    trimmed.chars().take(64).collect()
}

/// Uploads raw file bytes (<= 8 MiB) beside a live terminal via `herdr-core`'s `terminal.put` RPC.
/// Returns the remote path as the terminal's machine sees it (types nothing into the PTY).
pub fn host_put_file(
    host_id: &str,
    terminal_id: &str,
    name: &str,
    data: Vec<u8>,
) -> Result<PutFileOutcome, String> {
    if data.is_empty() {
        return Err("Cannot upload empty file".into());
    }
    if data.len() > MAX_PUT_FILE_BYTES {
        return Err(format!(
            "File size {} bytes exceeds 8 MiB limit",
            data.len()
        ));
    }
    let safe_name = sanitize_put_filename(name);
    let encoded = base64::engine::general_purpose::STANDARD.encode(&data);
    let val = call_host_rpc_blocking(
        host_id,
        "terminal.put",
        json!({
            "terminal": terminal_id,
            "name": safe_name,
            "data": encoded,
        }),
        false,
        PUT_RPC_TIMEOUT,
    )?;
    let path = val
        .get("path")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
        .ok_or_else(|| "terminal.put reply missing path".to_string())?;
    let bytes = val
        .get("bytes")
        .and_then(|v| v.as_u64())
        .unwrap_or(data.len() as u64);
    Ok(PutFileOutcome { path, bytes })
}

/// Fetches the host's AI provider usage JSON from `doc.get("rawtty-usage")`.
/// When `force_refresh` is true, asks the host to run `rawtty usage --publish` first.
pub fn host_get_usage(host_id: &str, force_refresh: bool) -> Result<String, String> {
    if force_refresh {
        let res = call_host_rpc_blocking(
            host_id,
            "machine.exec",
            json!({
                "argv": ["rawtty", "usage", "--publish"],
                "timeout": 25.0,
            }),
            false,
            Duration::from_secs(28),
        );
        let should_fallback = match &res {
            Err(msg) => !msg.contains("timed out"),
            // A run that timed out is not repeated: it would take another 25 s.
            Ok(v) => {
                !v.get("timed_out").and_then(|x| x.as_bool()).unwrap_or(false)
                    && v.get("code").and_then(|x| x.as_i64()) != Some(0)
            }
        };
        if should_fallback {
            let _ = call_host_rpc_blocking(
                host_id,
                "machine.exec",
                json!({
                    "line": "\"$HOME/.local/bin/rawtty\" usage --publish",
                    "timeout": 25.0,
                }),
                false,
                Duration::from_secs(28),
            );
        }
    }
    let val = call_host_rpc_blocking(
        host_id,
        "doc.get",
        json!({ "name": "rawtty-usage" }),
        false,
        RPC_TIMEOUT,
    )?;
    let doc: DocGetResultWire =
        serde_json::from_value(val).map_err(|e| format!("Invalid doc.get reply: {e}"))?;
    if doc.value.is_null() {
        return Ok(String::new());
    }
    serde_json::to_string(&doc.value).map_err(|e| format!("Encode usage JSON: {e}"))
}

// =============================================================================
// Supervisor + Multiplexed Connection Engine
// =============================================================================

struct DesiredAttach {
    terminal_id: String,
    cols: u16,
    rows: u16,
    resumed: bool,
    /// Watch only: the host neither takes this viewer's size nor its input.
    observe: bool,
}

async fn run_host_supervisor<F>(
    _host_id: String,
    _reg_id: u64,
    config: HostConfig,
    mut cmd_rx: mpsc::Receiver<HostCmd>,
    input_gate: Arc<AttachInputGate>,
    emit: Arc<F>,
) where
    F: Fn(HostEvent) -> bool + Send + Sync + 'static,
{
    let mut backoff_ms: u64 = 1000;
    let mut desired_attach: Option<DesiredAttach> = None;

    loop {
        input_gate.on_connection_lost();
        if !emit(HostEvent::connection_state(
            "connecting",
            "",
            "Connecting to host...",
        )) {
            return;
        }

        let conn = match connect_raced_strict(&config).await {
            Ok(c) => {
                backoff_ms = 1000;
                c
            }
            Err(SshConnectError::HostKeyMismatch {
                route,
                expected,
                actual,
            }) => {
                let _ = emit(HostEvent::connection_state(
                    "host_key_mismatch",
                    route,
                    format!("Host key changed! Expected {expected}, got {actual}"),
                ));
                // Hard stop until user explicitly triggers Reconnect or Disconnect.
                if !wait_for_manual_retry(&mut cmd_rx, &mut desired_attach).await {
                    return;
                }
                continue;
            }
            Err(SshConnectError::UnpinnedHostKey { route, actual }) => {
                let _ = emit(HostEvent::connection_state(
                    "host_key_mismatch",
                    route,
                    format!("Host key is not pinned (server presented {actual}). Re-pair or verify fingerprint."),
                ));
                if !wait_for_manual_retry(&mut cmd_rx, &mut desired_attach).await {
                    return;
                }
                continue;
            }
            Err(SshConnectError::AuthFailed(msg)) => {
                let _ = emit(HostEvent::connection_state(
                    "auth_failed",
                    "",
                    format!("Authentication rejected ({msg}). Re-pair this device."),
                ));
                // Hard stop: never loop SSH auth against fail2ban/MaxAuthTries!
                if !wait_for_manual_retry(&mut cmd_rx, &mut desired_attach).await {
                    return;
                }
                continue;
            }
            Err(SshConnectError::Transient(msg)) => {
                if !emit(HostEvent::connection_state(
                    "reconnecting",
                    "",
                    format!("{msg} - retrying in {}s", backoff_ms / 1000),
                )) {
                    return;
                }
                let sleep = tokio::time::sleep(Duration::from_millis(backoff_ms));
                tokio::pin!(sleep);
                let mut should_exit = false;
                loop {
                    tokio::select! {
                        _ = &mut sleep => break,
                        cmd = cmd_rx.recv() => match cmd {
                            None | Some(HostCmd::Disconnect) => {
                                should_exit = true;
                                break;
                            }
                            Some(HostCmd::Reconnect) | Some(HostCmd::Ping) => {
                                backoff_ms = 1000;
                                break;
                            }
                            Some(HostCmd::Attach { terminal_id, cols, rows, resumed, observe }) => {
                                desired_attach = Some(DesiredAttach { terminal_id, cols, rows, resumed, observe });
                            }
                            Some(HostCmd::Detach) => {
                                desired_attach = None;
                            }
                            Some(HostCmd::Rpc { reply, .. }) => {
                                let _ = reply.send(Err("Host is offline".into()));
                            }
                            _ => {}
                        }
                    }
                }
                if should_exit {
                    return;
                }
                backoff_ms = (backoff_ms * 2).min(8000);
                continue;
            }
        };

        let route = conn.route.clone();
        // Reject any stale RPCs queued while offline so they never fire on the new connection!
        while let Ok(pending_cmd) = cmd_rx.try_recv() {
            match pending_cmd {
                HostCmd::Disconnect => {
                    let _ = emit(HostEvent::connection_state("disconnected", route, "Disconnected"));
                    return;
                }
                HostCmd::Attach { terminal_id, cols, rows, resumed, observe } => {
                    desired_attach = Some(DesiredAttach { terminal_id, cols, rows, resumed, observe });
                }
                HostCmd::Detach => {
                    desired_attach = None;
                }
                HostCmd::Resize { terminal_id, cols, rows, .. } => {
                    if let Some(ref mut d) = desired_attach {
                        if d.terminal_id == terminal_id {
                            d.cols = cols;
                            d.rows = rows;
                        }
                    }
                }
                HostCmd::Rpc { reply, .. } => {
                    let _ = reply.send(Err("Host was offline".into()));
                }
                _ => {}
            }
        }
        let outcome = run_connected_host(
            conn,
            &mut cmd_rx,
            &mut desired_attach,
            Arc::clone(&input_gate),
            Arc::clone(&emit),
        )
        .await;

        input_gate.on_connection_lost();
        match outcome {
            ConnectedExit::DisconnectedByUser => {
                let _ = emit(HostEvent::connection_state(
                    "disconnected",
                    route,
                    "Disconnected",
                ));
                return;
            }
            ConnectedExit::ReconnectImmediate(reason) => {
                if !emit(HostEvent::connection_state("reconnecting", route, reason)) {
                    return;
                }
                backoff_ms = 1000;
            }
            ConnectedExit::TransientDrop(reason) => {
                if !emit(HostEvent::connection_state("reconnecting", route.clone(), reason)) {
                    return;
                }
                let sleep = tokio::time::sleep(Duration::from_millis(backoff_ms));
                tokio::pin!(sleep);
                let mut should_exit = false;
                loop {
                    tokio::select! {
                        _ = &mut sleep => break,
                        cmd = cmd_rx.recv() => match cmd {
                            None | Some(HostCmd::Disconnect) => {
                                should_exit = true;
                                break;
                            }
                            Some(HostCmd::Reconnect) | Some(HostCmd::Ping) => {
                                backoff_ms = 1000;
                                break;
                            }
                            Some(HostCmd::Attach { terminal_id, cols, rows, resumed, observe }) => {
                                desired_attach = Some(DesiredAttach { terminal_id, cols, rows, resumed, observe });
                            }
                            Some(HostCmd::Detach) => {
                                desired_attach = None;
                            }
                            Some(HostCmd::Resize { terminal_id, cols, rows, .. }) => {
                                if let Some(ref mut d) = desired_attach {
                                    if d.terminal_id == terminal_id {
                                        d.cols = cols;
                                        d.rows = rows;
                                    }
                                }
                            }
                            Some(HostCmd::Rpc { reply, .. }) => {
                                let _ = reply.send(Err("Host is offline".into()));
                            }
                            _ => {}
                        }
                    }
                }
                if should_exit {
                    let _ = emit(HostEvent::connection_state("disconnected", route, "Disconnected"));
                    return;
                }
                backoff_ms = (backoff_ms * 2).min(8000);
            }
        }
    }
}

async fn wait_for_manual_retry(
    cmd_rx: &mut mpsc::Receiver<HostCmd>,
    desired_attach: &mut Option<DesiredAttach>,
) -> bool {
    while let Some(cmd) = cmd_rx.recv().await {
        match cmd {
            HostCmd::Disconnect => return false,
            HostCmd::Reconnect => return true,
            HostCmd::Attach {
                terminal_id,
                cols,
                rows,
                resumed,
                observe,
            } => {
                *desired_attach = Some(DesiredAttach {
                    terminal_id,
                    cols,
                    rows,
                    resumed,
                    observe,
                });
            }
            HostCmd::Detach => *desired_attach = None,
            HostCmd::Rpc { reply, .. } => {
                let _ = reply.send(Err("Host requires re-authentication or fingerprint verification".into()));
            }
            _ => {}
        }
    }
    false
}

enum ConnectedExit {
    DisconnectedByUser,
    ReconnectImmediate(String),
    TransientDrop(String),
}

fn is_transport_error(msg: &str) -> bool {
    msg.contains("timed out")
        || msg.contains("Connection closed")
        || msg.contains("Writer queue saturated")
        || msg.contains("RPC channel dropped")
}

/// Offset from the tick base of the next free-running frame-coalesce tick: the first
/// multiple of `FRAME_COALESCE_INTERVAL` strictly after `elapsed`.
pub(crate) fn next_frame_offset(elapsed: Duration) -> Duration {
    let period = FRAME_COALESCE_INTERVAL.as_nanos();
    Duration::from_nanos(((elapsed.as_nanos() / period + 1) * period) as u64)
}

pub(crate) fn try_flush_credit(
    high_tx: &mpsc::Sender<Frame>,
    channel: u32,
    unacked: &mut u32,
) -> bool {
    if channel == 0 || *unacked == 0 {
        return false;
    }
    if high_tx.try_send(Frame::credit(channel, *unacked)).is_ok() {
        *unacked = 0;
        true
    } else {
        false
    }
}

pub(crate) fn drain_utf8_lines(buf: &mut Vec<u8>, chunk: &[u8]) -> Result<Vec<String>, String> {
    if buf.len().saturating_add(chunk.len()) > MAX_EVENT_LINE_BUF_BYTES {
        buf.clear();
        return Err("Event line buffer exceeded 4 MiB limit".into());
    }
    buf.extend_from_slice(chunk);
    let mut lines = Vec::new();
    while let Some(nl) = buf.iter().position(|&b| b == b'\n') {
        let raw_line: Vec<u8> = buf.drain(..=nl).collect();
        let line = String::from_utf8_lossy(&raw_line[..raw_line.len() - 1])
            .trim()
            .to_string();
        if !line.is_empty() {
            lines.push(line);
        }
    }
    Ok(lines)
}

fn parse_spaces_doc(val: &Value) -> Vec<HostSpaceInfo> {
    let mut out = Vec::new();
    let Some(arr) = val.get("spaces").and_then(|v| v.as_array()) else {
        return out;
    };
    for item in arr {
        let Some(id) = item.get("id").and_then(|v| v.as_str()) else {
            continue;
        };
        let name = item
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or(id)
            .to_string();
        let folder = item
            .get("folder")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        out.push(HostSpaceInfo {
            id: id.to_string(),
            name,
            folder,
        });
    }
    out
}

async fn run_connected_host<F>(
    conn: crate::ssh::SshExecConnection,
    cmd_rx: &mut mpsc::Receiver<HostCmd>,
    desired_attach: &mut Option<DesiredAttach>,
    input_gate: Arc<AttachInputGate>,
    emit: Arc<F>,
) -> ConnectedExit
where
    F: Fn(HostEvent) -> bool + Send + Sync + 'static,
{
    let route = conn.route.clone();
    let (mut reader, mut writer) = tokio::io::split(conn.stream);

    // 1. Plain JSON-RPC `hello` -> switches to framed binary mode.
    let hello = match timeout(RPC_TIMEOUT, handshake_framed(&mut reader, &mut writer)).await {
        Ok(Ok(h)) => h,
        Ok(Err(e)) => return ConnectedExit::TransientDrop(format!("Handshake failed: {e}")),
        Err(_) => return ConnectedExit::TransientDrop("Handshake timed out".into()),
    };
    let core_id = hello.core.id.clone();
    let core_name = if hello.core.name.is_empty() {
        route.clone()
    } else {
        hello.core.name.clone()
    };
    let hello_supports_auto_input = hello.supports_automatic_input();
    let conn_epoch = input_gate.on_connection_open();

    // 2. Prioritized writer task (high_rx always beats norm_rx).
    let (high_tx, mut high_rx) = mpsc::channel::<Frame>(HIGH_WRITER_CAP);
    // No limit: a large upload holds the writer for tens of seconds, and a key dropped meanwhile
    // would let a later Enter run a line with letters missing. Keepalives end a dead link.
    let (norm_tx, mut norm_rx) = mpsc::unbounded_channel::<Frame>();
    let (io_err_tx, mut io_err_rx) = mpsc::channel::<String>(4);

    let io_err_tx_w = io_err_tx.clone();
    let writer_task = tokio::spawn(async move {
        loop {
            let frame = tokio::select! {
                biased;
                Some(f) = high_rx.recv() => f,
                Some(f) = norm_rx.recv() => f,
                else => break,
            };
            if let Err(e) = write_frame(&mut writer, &frame).await {
                let _ = io_err_tx_w.try_send(format!("Write error: {e}"));
                break;
            }
        }
    });

    // 3. Dedicated non-blocking demux reader task.
    // All non-zero frames are forwarded in strict FIFO order via `frame_tx` so frames arriving
    // right behind an `events.subscribe` or `terminal.attach` RPC reply are NEVER dropped!
    let pending_rpcs: Arc<Mutex<HashMap<u64, oneshot::Sender<Result<Value, ProtocolError>>>>> =
        Arc::new(Mutex::new(HashMap::new()));
    let (frame_tx, mut frame_rx) = mpsc::channel::<Frame>(DEMUX_FRAME_QUEUE_CAP);

    let pending_rpcs_r = Arc::clone(&pending_rpcs);
    let io_err_tx_r = io_err_tx.clone();
    let reader_task = tokio::spawn(async move {
        loop {
            let frame = match read_frame(&mut reader).await {
                Ok(f) => f,
                Err(e) => {
                    let _ = io_err_tx_r.try_send(format!("Read error: {e}"));
                    break;
                }
            };
            if frame.channel == 0 {
                if frame.kind == FrameKind::Data {
                    if let Ok(resp) = serde_json::from_slice::<JsonRpcResponse>(&frame.payload) {
                        if let Some(id) = resp.id {
                            let tx = pending_rpcs_r
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .remove(&id);
                            if let Some(tx) = tx {
                                let _ = tx.send(resp.into_result());
                            }
                        }
                    }
                }
                continue;
            }

            if frame_tx.try_send(frame).is_err() {
                let _ = io_err_tx_r
                    .try_send("Inbound frame queue overflow; reconnecting for fresh snapshot".into());
                break;
            }
        }
        // Fail any in-flight RPCs immediately on reader EOF/error so callers never stall until timeout.
        let leftover: Vec<_> = pending_rpcs_r
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .drain()
            .collect();
        for (_, tx) in leftover {
            let _ = tx.send(Err(ProtocolError::Protocol("Connection closed".into())));
        }
    });

    // Helper closure to send async Channel-0 JSON-RPC without blocking the reader.
    let next_rpc_id = Arc::new(AtomicU64::new(2));
    let send_rpc = |method: String,
                    params: Value,
                    priority: bool,
                    dur: Duration|
     -> oneshot::Receiver<Result<Value, String>> {
        let id = next_rpc_id.fetch_add(1, Ordering::Relaxed);
        let req = JsonRpcRequest::new(id, method, params);
        let (done_tx, done_rx) = oneshot::channel();
        let bytes = match serde_json::to_vec(&req) {
            Ok(b) => b,
            Err(e) => {
                let _ = done_tx.send(Err(format!("RPC encode failed: {e}")));
                return done_rx;
            }
        };
        let (wire_tx, wire_rx) = oneshot::channel();
        pending_rpcs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, wire_tx);
        let frame = Frame::data(0, bytes);
        let enqueue_ok = if priority {
            high_tx.try_send(frame).is_ok()
        } else {
            norm_tx.send(frame).is_ok()
        };
        if !enqueue_ok {
            pending_rpcs
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&id);
            let _ = done_tx.send(Err("Writer queue saturated".into()));
            return done_rx;
        }
        let pending_clone = Arc::clone(&pending_rpcs);
        tokio::spawn(async move {
            let res = match timeout(dur, wire_rx).await {
                Ok(Ok(Ok(v))) => Ok(v),
                Ok(Ok(Err(e))) => Err(e.to_string()),
                Ok(Err(_)) => Err("Connection closed while RPC in flight".into()),
                Err(_) => {
                    pending_clone
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .remove(&id);
                    Err("RPC timed out".into())
                }
            };
            let _ = done_tx.send(res);
        });
        done_rx
    };

    // 4. Subscribe to `events.subscribe` (authoritative terminal snapshot + live stream).
    let sub_val = match send_rpc("events.subscribe".into(), json!({}), true, RPC_TIMEOUT).await {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => {
            reader_task.abort();
            writer_task.abort();
            return ConnectedExit::TransientDrop(format!("events.subscribe failed: {e}"));
        }
        Err(_) => {
            reader_task.abort();
            writer_task.abort();
            return ConnectedExit::TransientDrop("events.subscribe cancelled".into());
        }
    };
    let events_ch = sub_val
        .get("channel")
        .and_then(|v| v.as_u64())
        .map(|c| c as u32)
        .unwrap_or(0);

    // Parse terminal records defensively per-entry so one unexpected wire record never triggers an endless reconnect loop.
    let mut terminals_map: HashMap<String, HostTerminalInfo> = HashMap::new();
    if let Some(arr) = sub_val.get("terminals").and_then(|v| v.as_array()) {
        for item in arr {
            if let Ok(rec) = serde_json::from_value::<TerminalRecordWire>(item.clone()) {
                terminals_map.insert(rec.address.clone(), HostTerminalInfo::from(&rec));
            }
        }
    }

    // 5. Fetch `doc.get("herdr-app")` for Spaces (best-effort; empty list if never written).
    let mut spaces: Vec<HostSpaceInfo> = Vec::new();
    if let Ok(Ok(doc_val)) = send_rpc(
        "doc.get".into(),
        json!({ "name": "herdr-app" }),
        false,
        RPC_TIMEOUT,
    )
    .await
    {
        if let Ok(doc) = serde_json::from_value::<DocGetResultWire>(doc_val) {
            spaces = parse_spaces_doc(&doc.value);
        }
    }

    if !emit(HostEvent::connection_state(
        "connected",
        route.clone(),
        format!("Connected via {route}"),
    )) {
        reader_task.abort();
        writer_task.abort();
        return ConnectedExit::DisconnectedByUser;
    }
    let _ = emit(HostEvent::state_sync(
        core_id.clone(),
        core_name.clone(),
        terminals_map.values().cloned().collect(),
        spaces.clone(),
    ));

    // 5b. Non-blocking best-effort fetch of `doc.get("rawtty-usage")` for AI quota meters.
    {
        let rx = send_rpc("doc.get".into(), json!({ "name": "rawtty-usage" }), false, RPC_TIMEOUT);
        let emit_u = Arc::clone(&emit);
        tokio::spawn(async move {
            if let Ok(Ok(uval)) = rx.await {
                if let Ok(doc) = serde_json::from_value::<DocGetResultWire>(uval) {
                    if !doc.value.is_null() {
                        if let Ok(s) = serde_json::to_string(&doc.value) {
                            let _ = emit_u(HostEvent::usage_sync(s));
                        }
                    }
                }
            }
        });
    }

    // Active attach state (monotonic generation, fresh VtEngine per attach)
    struct ActiveAttach {
        terminal_id: String,
        channel: u32,
        attach_gen: u64,
        vt: VtEngine,
        use_auto_input: bool,
        unacked_credit: u32,
        dirty_pending: bool,
        /// The next snapshot is sent whole, also when nothing changed.
        full_pending: bool,
    }
    let mut active_attach: Option<ActiveAttach> = None;
    let mut events_unacked_credit: u32 = 0;
    let mut pending_spaces_refresh = false;
    let mut pending_resize: Option<(u64, u64, String, u16, u16, Instant)> = None;
    let mut ev_line_buf: Vec<u8> = Vec::new();

    // Auto-reattach to desired terminal after reconnect (with resumed=true so desktop isn't disrupted).
    let mut initial_reattach = desired_attach.as_ref().map(|d| DesiredAttach {
        terminal_id: d.terminal_id.clone(),
        cols: d.cols,
        rows: d.rows,
        resumed: true,
        observe: d.observe,
    });

    // Armed only while there is something to flush (see the loop head), so an idle
    // connection never wakes the CPU.
    let frame_tick_base = Instant::now();
    let mut frame_tick = tokio::time::interval(FRAME_COALESCE_INTERVAL);
    frame_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut frame_tick_armed = false;

    let mut spaces_tick = tokio::time::interval(Duration::from_millis(600));
    spaces_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    let mut usage_tick = tokio::time::interval(Duration::from_secs(180));
    usage_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    usage_tick.tick().await; // skip immediate tick (already fetched on connect)

    let (doc_refresh_tx, mut doc_refresh_rx) = mpsc::channel::<Vec<HostSpaceInfo>>(4);
    let (ping_fail_tx, mut ping_fail_rx) = mpsc::channel::<String>(2);

    let exit_reason = loop {
        // Perform queued initial reattach immediately once connected.
        if let Some(req) = initial_reattach.take() {
            if let Some(old) = active_attach.take() {
                input_gate.clear_attach();
                let _ = high_tx.try_send(Frame::close(old.channel));
            }
            let (ep, gen) = input_gate.begin_attach(req.terminal_id.clone());
            match send_rpc(
                "terminal.attach".into(),
                json!({
                    "terminal": req.terminal_id,
                    "cols": req.cols,
                    "rows": req.rows,
                    "resumed": req.resumed,
                    "observe": req.observe,
                    "resize_notifications": req.observe,
                    "history": ATTACH_HISTORY_LINES,
                }),
                true,
                RPC_TIMEOUT,
            )
            .await
            {
                Ok(Ok(att_val)) => {
                    if let Ok(att) = serde_json::from_value::<AttachResultWire>(att_val) {
                        // The terminal's size as the host reports it; another viewer may own it.
                        let (vc, vr) = if att.terminal.cols > 0 && att.terminal.rows > 0 {
                            (att.terminal.cols, att.terminal.rows)
                        } else {
                            (req.cols, req.rows)
                        };
                        match VtEngine::new(vc, vr) {
                            Ok(vt) => {
                                let _ = high_tx.try_send(Frame::focus(att.channel, true));
                                input_gate.mark_attach_ready(ep, gen);
                                let _ = emit(HostEvent::attach_ready(req.terminal_id.clone(), gen, req.observe));
                                active_attach = Some(ActiveAttach {
                                    terminal_id: req.terminal_id,
                                    channel: att.channel,
                                    attach_gen: gen,
                                    vt,
                                    use_auto_input: hello_supports_auto_input && att.automatic_input,
                                    unacked_credit: 0,
                                    dirty_pending: true,
                                    full_pending: false,
                                });
                            }
                            Err(e) => {
                                let _ = high_tx.try_send(Frame::close(att.channel));
                                let _ = emit(HostEvent::terminal_ended(
                                    req.terminal_id,
                                    gen,
                                    None,
                                    format!("VT init failed: {e}"),
                                ));
                            }
                        }
                    }
                }
                Ok(Err(e)) => {
                    if is_transport_error(&e) {
                        break ConnectedExit::TransientDrop(e);
                    }
                    let _ = emit(HostEvent::terminal_ended(req.terminal_id, gen, None, e));
                }
                Err(_) => break ConnectedExit::TransientDrop("Reattach cancelled".into()),
            }
        }

        // Arming restarts the timer on its free-running 8 ms phase, so bytes arriving
        // after an idle gap coalesce exactly as they did under an always-on interval.
        let frame_work = pending_resize.is_some()
            || events_unacked_credit > 0
            || active_attach
                .as_ref()
                .is_some_and(|a| a.dirty_pending || a.unacked_credit > 0);
        if frame_work && !frame_tick_armed {
            frame_tick.reset_at(frame_tick_base + next_frame_offset(frame_tick_base.elapsed()));
        }
        frame_tick_armed = frame_work;

        tokio::select! {
            Some(err) = io_err_rx.recv() => {
                break ConnectedExit::TransientDrop(err);
            }
            Some(err) = ping_fail_rx.recv() => {
                break ConnectedExit::ReconnectImmediate(err);
            }
            Some(new_spaces) = doc_refresh_rx.recv() => {
                spaces = new_spaces;
                let _ = emit(HostEvent::state_sync(
                    core_id.clone(),
                    core_name.clone(),
                    terminals_map.values().cloned().collect(),
                    spaces.clone(),
                ));
            }
            Some(frame) = frame_rx.recv() => {
                if events_ch != 0 && frame.channel == events_ch {
                    match frame.kind {
                        FrameKind::Close => {
                            break ConnectedExit::TransientDrop("Event channel closed by host".into());
                        }
                        FrameKind::Data => {
                            let ev_bytes = frame.payload;
                            events_unacked_credit = events_unacked_credit.saturating_add(ev_bytes.len() as u32);
                            if events_unacked_credit >= CREDIT_BATCH_THRESHOLD {
                                let _ = try_flush_credit(&high_tx, events_ch, &mut events_unacked_credit);
                            }
                            let lines = match drain_utf8_lines(&mut ev_line_buf, &ev_bytes) {
                                Ok(l) => l,
                                Err(e) => break ConnectedExit::TransientDrop(e),
                            };
                            let mut state_dirty = false;
                            let mut need_resubscribe = false;

                            for line in lines {
                                let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                                    continue;
                                };
                                let method = msg.get("method").and_then(|v| v.as_str()).unwrap_or("");
                                if method == "missed" {
                                    need_resubscribe = true;
                                    break;
                                }
                                if method != "event" {
                                    continue;
                                }
                                let Some(params) = msg.get("params") else {
                                    continue;
                                };
                                let ev_type = params.get("type").and_then(|v| v.as_str()).unwrap_or("");
                                let tid = params.get("terminal").and_then(|v| v.as_str()).unwrap_or("");
                                let data = params.get("data").unwrap_or(&Value::Null);

                                match ev_type {
                                    "created" => {
                                        if let Ok(rec) = serde_json::from_value::<TerminalRecordWire>(data.clone()) {
                                            let info = HostTerminalInfo::from(&rec);
                                            if let Some(ref sp) = info.space_id {
                                                if !spaces.iter().any(|s| &s.id == sp) {
                                                    pending_spaces_refresh = true;
                                                }
                                            }
                                            terminals_map.insert(info.address.clone(), info);
                                            state_dirty = true;
                                        }
                                    }
                                    "status" => {
                                        if let Some(t) = terminals_map.get_mut(tid) {
                                            t.reported = true;
                                            if let Some(ms) = data.get("status_ms").and_then(|v| v.as_u64()) {
                                                t.status_ms = Some(ms);
                                            }
                                            if let Some(turn) = data.get("turn").and_then(|v| v.as_u64()) {
                                                t.turn = turn;
                                            }
                                            // Every status event carries all records; the map is empty
                                            // once the last task has ended.
                                            if let Some(recs) = data.get("records") {
                                                t.tasks = tasks_from_records(&records_from_value(recs));
                                            }
                                            // Only update status fields if `status` key or explicit `state` field is present.
                                            let explicit_status = data.get("status").or_else(|| {
                                                if data.get("state").is_some() { Some(data) } else { None }
                                            });
                                            if let Some(st_val) = explicit_status {
                                                if st_val.is_null() {
                                                    t.status_state = None;
                                                    t.status_kind = None;
                                                    t.status_msg = None;
                                                    t.status_progress = None;
                                                } else if let Ok(st) = serde_json::from_value::<TerminalStatusWire>(st_val.clone()) {
                                                    t.status_state = st.state.clone();
                                                    t.status_kind = st.kind.clone();
                                                    if st.app.is_some() {
                                                        t.status_app = st.app.clone();
                                                    }
                                                    if st.title.is_some() {
                                                        t.status_title = st.title.clone();
                                                    }
                                                    t.status_msg = st.msg.clone();
                                                    t.status_progress = st.progress;
                                                    let _ = emit(HostEvent::activity(
                                                        tid.to_string(),
                                                        st.state.unwrap_or_else(|| "idle".into()),
                                                        st.msg.or(st.title).unwrap_or_default(),
                                                        t.turn,
                                                    ));
                                                }
                                            }
                                            state_dirty = true;
                                        }
                                    }
                        "turn" => {
                            if let Some(t) = terminals_map.get_mut(tid) {
                                if let Some(turn) = data.get("turn").and_then(|v| v.as_u64()).or_else(|| data.as_u64()) {
                                    t.turn = turn;
                                    state_dirty = true;
                                }
                            }
                        }
                        "title" => {
                            if let Some(t) = terminals_map.get_mut(tid) {
                                if let Some(title) = data.get("title").and_then(|v| v.as_str()).or_else(|| data.as_str()) {
                                    t.title = title.to_string();
                                    state_dirty = true;
                                }
                            }
                        }
                        "labels" => {
                            if let Some(t) = terminals_map.get_mut(tid) {
                                let lbls = data.get("labels").unwrap_or(data);
                                if let Some(obj) = lbls.as_object() {
                                    if let Some(v) = obj.get("herdr.seen").and_then(|v| v.as_str()) {
                                        if let Ok(n) = v.trim().parse::<u64>() {
                                            t.seen_turn = n;
                                        }
                                    }
                                    if let Some(v) = obj.get("herdr.space") {
                                        t.space_id = v.as_str().map(|s| s.to_string());
                                        if let Some(ref sp) = t.space_id {
                                            if !spaces.iter().any(|s| &s.id == sp) {
                                                pending_spaces_refresh = true;
                                            }
                                        }
                                    }
                                    if let Some(v) = obj.get("herdr.tab") {
                                        t.tab_id = v.as_str().map(|s| s.to_string());
                                    }
                                    if let Some(v) = obj.get("where") {
                                        t.where_label = v.as_str().map(|s| s.to_string());
                                    }
                                    state_dirty = true;
                                }
                            }
                        }
                        "keep" => {
                            if let Some(t) = terminals_map.get_mut(tid) {
                                if let Some(k) = data.get("keep").and_then(|v| v.as_bool()).or_else(|| data.as_bool()) {
                                    t.keep = k;
                                    state_dirty = true;
                                }
                            }
                        }
                        "size" => {
                            if let Some(t) = terminals_map.get_mut(tid) {
                                if let Some(c) = data.get("cols").and_then(|v| v.as_u64()) {
                                    t.cols = c as u16;
                                }
                                if let Some(r) = data.get("rows").and_then(|v| v.as_u64()) {
                                    t.rows = r as u16;
                                }
                                state_dirty = true;
                                // The host sizes a terminal for its last active viewer and does
                                // not tell the others on the stream. Follow it, or this screen
                                // wraps output the program drew for another width.
                                if let Some(ref mut att) = active_attach {
                                    if att.terminal_id == tid
                                        && t.cols > 0
                                        && t.rows > 0
                                        && att.vt.size() != (t.cols, t.rows)
                                    {
                                        let _ = att.vt.resize(t.cols, t.rows, 8, 16);
                                        att.dirty_pending = true;
                                    }
                                }
                            }
                        }
                        "finished" | "lost" => {
                            let exit_code = data.get("exit_code").and_then(|v| v.as_i64()).map(|n| n as i32);
                            let reason = data
                                .get("reason")
                                .and_then(|v| v.as_str())
                                .unwrap_or(ev_type)
                                .to_string();
                            if let Some(t) = terminals_map.get_mut(tid) {
                                t.state = if ev_type == "lost" { "lost".into() } else { "finished".into() };
                                t.exit_code = exit_code;
                                t.reason = Some(reason.clone());
                                t.finished_ms = data.get("finished_ms").and_then(|v| v.as_u64());
                                state_dirty = true;
                            }
                            if let Some(ref att) = active_attach {
                                if att.terminal_id == tid {
                                    let _ = emit(HostEvent::terminal_ended(
                                        tid.to_string(),
                                        att.attach_gen,
                                        exit_code,
                                        reason,
                                    ));
                                }
                            }
                        }
                        "restarted" => {
                            if let Some(t) = terminals_map.get_mut(tid) {
                                t.state = "live".into();
                                t.exit_code = None;
                                t.finished_ms = None;
                                t.reason = None;
                                state_dirty = true;
                            }
                        }
                        "removed" => {
                            if terminals_map.remove(tid).is_some() {
                                state_dirty = true;
                            }
                        }
                        "doc" => {
                            if data.get("name").and_then(|v| v.as_str()) == Some("herdr-app") {
                                pending_spaces_refresh = true;
                            }
                        }
                        _ => {}
                    }
                }
                            if need_resubscribe {
                                break ConnectedExit::ReconnectImmediate("Event stream missed; resyncing".into());
                            }
                            if state_dirty {
                                if !emit(HostEvent::state_sync(
                                    core_id.clone(),
                                    core_name.clone(),
                                    terminals_map.values().cloned().collect(),
                                    spaces.clone(),
                                )) {
                                    break ConnectedExit::DisconnectedByUser;
                                }
                            }
                        }
                        _ => {}
                    }
                } else if let Some(ref mut att) = active_attach {
                    if att.channel == frame.channel {
                        match frame.kind {
                            FrameKind::Data => {
                                let payload = frame.payload;
                                att.vt.write_bytes(&payload);
                                let replies = att.vt.drain_pty_replies();
                                if !replies.is_empty() {
                                    let f = if att.use_auto_input {
                                        Frame::automatic_input(att.channel, replies)
                                    } else {
                                        Frame::data(att.channel, replies)
                                    };
                                    let _ = norm_tx.send(f);
                                }
                                if let Some(copied) = att.vt.take_clipboard() {
                                    if !emit(HostEvent::clipboard(
                                        att.terminal_id.clone(),
                                        att.attach_gen,
                                        copied,
                                    )) {
                                        break ConnectedExit::DisconnectedByUser;
                                    }
                                }
                                att.dirty_pending = true;
                                att.unacked_credit = att.unacked_credit.saturating_add(payload.len() as u32);
                                // Grant CREDIT strictly AFTER vt.write_bytes has consumed the payload!
                                if att.unacked_credit >= CREDIT_BATCH_THRESHOLD {
                                    let _ = try_flush_credit(&high_tx, att.channel, &mut att.unacked_credit);
                                }
                            }
                            FrameKind::Resize if frame.payload.len() >= 4 => {
                                let cols = u16::from_le_bytes([frame.payload[0], frame.payload[1]]);
                                let rows = u16::from_le_bytes([frame.payload[2], frame.payload[3]]);
                                if cols > 0 && rows > 0 {
                                    let _ = att.vt.resize(cols, rows, 8, 16);
                                    att.dirty_pending = true;
                                }
                            }
                            FrameKind::Close => {
                                let tid = att.terminal_id.clone();
                                let gen = att.attach_gen;
                                let payload = frame.payload;
                                input_gate.clear_attach();
                                active_attach = None;
                                let (exit_code, reason) = if let Ok(v) = serde_json::from_slice::<Value>(&payload) {
                                    (
                                        v.get("exit_code").and_then(|x| x.as_i64()).map(|n| n as i32),
                                        v.get("reason").and_then(|x| x.as_str()).unwrap_or("closed").to_string(),
                                    )
                                } else {
                                    (None, "closed".to_string())
                                };
                                let _ = emit(HostEvent::terminal_ended(tid, gen, exit_code, reason));
                            }
                            _ => {}
                        }
                    }
                }
            }
            _ = frame_tick.tick(), if frame_tick_armed => {
                // Flush debounced RESIZE once geometry settles (~120 ms).
                if let Some((ep, _, _, _, _, deadline)) = pending_resize {
                    if Instant::now() >= deadline {
                        let (_, gen_v, tid_v, cols_v, rows_v, _) = pending_resize.take().unwrap();
                        if let Some(ref mut att) = active_attach {
                            if ep == conn_epoch && att.attach_gen == gen_v && att.terminal_id == tid_v {
                                let _ = att.vt.resize(cols_v, rows_v, 8, 16);
                                let _ = norm_tx.send(Frame::resize(att.channel, cols_v, rows_v));
                                att.dirty_pending = true;
                            }
                        }
                    }
                }
                // Emit coalesced dirty-row VT snapshot + drain any small residual credit.
                if let Some(ref mut att) = active_attach {
                    if att.unacked_credit > 0 {
                        let _ = try_flush_credit(&high_tx, att.channel, &mut att.unacked_credit);
                    }
                    // While DEC 2026 holds the render, keep the frame pending. Otherwise one
                    // attempt settles it: `None` means the bytes changed nothing visible.
                    if att.dirty_pending && !att.vt.is_render_held() {
                        if let Ok(snap) = att.vt.take_snapshot(att.full_pending) {
                            att.dirty_pending = false;
                            att.full_pending = false;
                            if let Some(snap) = snap {
                                if !emit(HostEvent::terminal_snapshot(
                                    att.terminal_id.clone(),
                                    att.attach_gen,
                                    snap,
                                )) {
                                    break ConnectedExit::DisconnectedByUser;
                                }
                            }
                        }
                    }
                }
                if events_ch != 0 && events_unacked_credit > 0 {
                    let _ = try_flush_credit(&high_tx, events_ch, &mut events_unacked_credit);
                }
            }
            _ = spaces_tick.tick() => {
                if pending_spaces_refresh {
                    pending_spaces_refresh = false;
                    let rx = send_rpc("doc.get".into(), json!({ "name": "herdr-app" }), false, RPC_TIMEOUT);
                    let tx = doc_refresh_tx.clone();
                    tokio::spawn(async move {
                        if let Ok(Ok(val)) = rx.await {
                            if let Ok(doc) = serde_json::from_value::<DocGetResultWire>(val) {
                                let _ = tx.try_send(parse_spaces_doc(&doc.value));
                            }
                        }
                    });
                }
            }
            _ = usage_tick.tick() => {
                let rx = send_rpc("doc.get".into(), json!({ "name": "rawtty-usage" }), false, RPC_TIMEOUT);
                let emit_u = Arc::clone(&emit);
                tokio::spawn(async move {
                    if let Ok(Ok(val)) = rx.await {
                        if let Ok(doc) = serde_json::from_value::<DocGetResultWire>(val) {
                            if !doc.value.is_null() {
                                if let Ok(s) = serde_json::to_string(&doc.value) {
                                    let _ = emit_u(HostEvent::usage_sync(s));
                                }
                            }
                        }
                    }
                });
            }
            cmd = cmd_rx.recv() => match cmd {
                None | Some(HostCmd::Disconnect) => {
                    if let Some(old) = active_attach.take() {
                        let _ = high_tx.try_send(Frame::close(old.channel));
                        // Brief yield so the prioritized writer can flush CLOSE before teardown.
                        tokio::time::sleep(Duration::from_millis(25)).await;
                    }
                    break ConnectedExit::DisconnectedByUser;
                }
                Some(HostCmd::Reconnect) => {
                    break ConnectedExit::ReconnectImmediate("Manual reconnect".into());
                }
                Some(HostCmd::Ping) => {
                    let rx = send_rpc("server.status".into(), json!({}), true, PING_TIMEOUT);
                    let fail_tx = ping_fail_tx.clone();
                    tokio::spawn(async move {
                        if !matches!(rx.await, Ok(Ok(_))) {
                            let _ = fail_tx.try_send("Connection liveness probe failed".into());
                        }
                    });
                }
                Some(HostCmd::Attach { terminal_id, cols, rows, resumed, observe }) => {
                    *desired_attach = Some(DesiredAttach {
                        terminal_id: terminal_id.clone(),
                        cols,
                        rows,
                        resumed,
                        observe,
                    });
                    pending_resize = None;
                    // Close previous attach channel cleanly; never reuse its ID or VT state.
                    if let Some(old) = active_attach.take() {
                        input_gate.clear_attach();
                        let _ = high_tx.try_send(Frame::close(old.channel));
                    }
                    let (ep, gen) = input_gate.begin_attach(terminal_id.clone());
                    let attach_rpc = send_rpc(
                        "terminal.attach".into(),
                        json!({
                            "terminal": terminal_id,
                            "cols": cols,
                            "rows": rows,
                            "resumed": resumed,
                            // A watching viewer is told the size on its stream; the others
                            // only get the `size` event.
                            "observe": observe,
                            "resize_notifications": observe,
                            "history": ATTACH_HISTORY_LINES,
                        }),
                        true,
                        RPC_TIMEOUT,
                    );
                    // An app shown again attaches at once, often on a socket that died while it
                    // was hidden. This loop reads no commands while the attach is awaited, so the
                    // attach carries its own probe with the liveness timeout.
                    let mut attach_rpc = attach_rpc;
                    let mut probe = send_rpc("server.status".into(), json!({}), true, PING_TIMEOUT);
                    let mut probing = true;
                    let attach_res = loop {
                        tokio::select! {
                            res = &mut attach_rpc => break Some(res),
                            res = &mut probe, if probing => {
                                if !matches!(res, Ok(Ok(_))) {
                                    break None;
                                }
                                probing = false;
                            }
                        }
                    };
                    let Some(attach_res) = attach_res else {
                        break ConnectedExit::ReconnectImmediate(
                            "Connection liveness probe failed".into(),
                        );
                    };
                    match attach_res {
                        Ok(Ok(att_val)) => {
                            if let Ok(att) = serde_json::from_value::<AttachResultWire>(att_val) {
                                // The terminal's size as the host reports it; another viewer may own it.
                                let (vc, vr) = if att.terminal.cols > 0 && att.terminal.rows > 0 {
                                    (att.terminal.cols, att.terminal.rows)
                                } else {
                                    (cols, rows)
                                };
                                match VtEngine::new(vc, vr) {
                                    Ok(vt) => {
                                        let _ = high_tx.try_send(Frame::focus(att.channel, true));
                                        input_gate.mark_attach_ready(ep, gen);
                                        let _ = emit(HostEvent::attach_ready(terminal_id.clone(), gen, observe));
                                        active_attach = Some(ActiveAttach {
                                            terminal_id,
                                            channel: att.channel,
                                            attach_gen: gen,
                                            vt,
                                            use_auto_input: hello_supports_auto_input && att.automatic_input,
                                            unacked_credit: 0,
                                            dirty_pending: true,
                                            full_pending: false,
                                        });
                                    }
                                    Err(e) => {
                                        let _ = high_tx.try_send(Frame::close(att.channel));
                                        let _ = emit(HostEvent::terminal_ended(
                                            terminal_id,
                                            gen,
                                            None,
                                            format!("VT init failed: {e}"),
                                        ));
                                    }
                                }
                            }
                        }
                        Ok(Err(e)) => {
                            if is_transport_error(&e) {
                                break ConnectedExit::TransientDrop(e);
                            }
                            let _ = emit(HostEvent::terminal_ended(terminal_id, gen, None, e));
                        }
                        Err(_) => break ConnectedExit::TransientDrop("Attach cancelled".into()),
                    }
                }
                Some(HostCmd::Detach) => {
                    *desired_attach = None;
                    pending_resize = None;
                    if let Some(old) = active_attach.take() {
                        input_gate.clear_attach();
                        let _ = high_tx.try_send(Frame::close(old.channel));
                    }
                }
                Some(HostCmd::Input { conn_epoch: ep, attach_gen: gen, terminal_id, data }) => {
                    if let Some(ref mut att) = active_attach {
                        if ep == conn_epoch && att.attach_gen == gen && att.terminal_id == terminal_id {
                            // Typing snaps a scrolled-back view to the live screen; repaint
                            // even when the key itself echoes nothing.
                            att.vt.scroll_to_bottom();
                            att.dirty_pending = true;
                            let _ = norm_tx.send(Frame::data(att.channel, data));
                        }
                    }
                }
                Some(HostCmd::Resize { conn_epoch: ep, attach_gen: gen, terminal_id, cols, rows }) => {
                    if let Some(ref mut d) = desired_attach {
                        if d.terminal_id == terminal_id {
                            d.cols = cols;
                            d.rows = rows;
                        }
                    }
                    pending_resize = Some((
                        ep,
                        gen,
                        terminal_id,
                        cols,
                        rows,
                        Instant::now() + RESIZE_DEBOUNCE_INTERVAL,
                    ));
                }
                Some(HostCmd::SelectionText {
                    conn_epoch: ep,
                    attach_gen: gen,
                    terminal_id,
                    epoch,
                    start,
                    end,
                    reply,
                }) => {
                    if let Some(ref mut att) = active_attach {
                        if ep == conn_epoch && att.attach_gen == gen && att.terminal_id == terminal_id {
                            let _ = reply.send(att.vt.selection_text(epoch, start, end));
                        }
                    }
                }
                Some(HostCmd::Scroll {
                    conn_epoch: ep,
                    attach_gen: gen,
                    terminal_id,
                    delta_lines,
                    history_only,
                }) => {
                    if let Some(ref mut att) = active_attach {
                        if ep == conn_epoch && att.attach_gen == gen && att.terminal_id == terminal_id {
                            if history_only && delta_lines == i32::MAX {
                                // Back to the live screen. The app offers no answer to a prompt
                                // until it is painted, so a snapshot has to follow.
                                att.vt.scroll_to_bottom();
                                att.dirty_pending = true;
                                att.full_pending = true;
                            } else if history_only {
                                att.dirty_pending |= att.vt.scroll_history(delta_lines as isize);
                            } else if let Some(bytes) = att.vt.encode_scroll_bytes(delta_lines) {
                                if !bytes.is_empty() {
                                    let _ = norm_tx.send(Frame::data(att.channel, bytes));
                                }
                            } else {
                                att.vt.scroll_viewport(delta_lines as isize);
                                att.dirty_pending = true;
                            }
                        }
                    }
                }
                Some(HostCmd::Rpc { method, params, priority, timeout_dur, reply }) => {
                    let rx = send_rpc(method, params, priority, timeout_dur);
                    tokio::spawn(async move {
                        let res = match rx.await {
                            Ok(r) => r,
                            Err(_) => Err("RPC channel dropped".into()),
                        };
                        let _ = reply.send(res);
                    });
                }
            }
        }
    };

    reader_task.abort();
    writer_task.abort();
    // Fail any remaining pending RPCs immediately.
    let leftover: Vec<_> = pending_rpcs
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .drain()
        .collect();
    for (_, tx) in leftover {
        let _ = tx.send(Err(ProtocolError::Protocol("Connection closed".into())));
    }
    exit_reason
}
