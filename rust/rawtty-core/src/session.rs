//! Active framed `herdr-core` terminal session manager with bounded receive queue,
//! atomic-epoch reconnect-safe input discarding, priority control/interrupt channel,
//! and `libghostty-vt` rendering.

use crate::protocol::{
    handshake_framed, read_frame, write_frame, AttachResultWire, Frame, FrameKind, InputEpochGate,
    JsonRpcRequest, JsonRpcResponse, ListResultWire, ProtocolError, CREDIT_BATCH_THRESHOLD,
};
use crate::ssh::{connect_raced, HostConfig};
use crate::vt::{TerminalSnapshot, VtEngine};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::runtime::Runtime;
use tokio::sync::mpsc;
use tokio::time::timeout;

const PTY_RECV_QUEUE_CAPACITY: usize = 256;
const CMD_QUEUE_CAPACITY: usize = 128;
const FRAME_COALESCE_INTERVAL: Duration = Duration::from_millis(16);
const RPC_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Debug, Clone)]
pub struct RemoteTerminalInfo {
    pub address: String,
    pub name: Option<String>,
    pub title: String,
    pub cwd: String,
    pub state: String,
    pub cols: u16,
    pub rows: u16,
    pub status_state: Option<String>,
    pub status_kind: Option<String>,
    pub status_message: Option<String>,
}

#[derive(Debug, Clone)]
pub struct TerminalEvent {
    /// One of: "snapshot", "connection_status", "error", "closed".
    pub kind: String,
    pub snapshot: Option<TerminalSnapshot>,
    pub state: Option<String>,
    pub route: Option<String>,
    pub detail: Option<String>,
}

impl TerminalEvent {
    pub fn snapshot(snap: TerminalSnapshot) -> Self {
        Self {
            kind: "snapshot".into(),
            snapshot: Some(snap),
            state: None,
            route: None,
            detail: None,
        }
    }

    pub fn connection_status(
        state: impl Into<String>,
        route: impl Into<String>,
        detail: impl Into<String>,
    ) -> Self {
        Self {
            kind: "connection_status".into(),
            snapshot: None,
            state: Some(state.into()),
            route: Some(route.into()),
            detail: Some(detail.into()),
        }
    }

    pub fn error(message: impl Into<String>) -> Self {
        Self {
            kind: "error".into(),
            snapshot: None,
            state: None,
            route: None,
            detail: Some(message.into()),
        }
    }

    pub fn closed(reason: impl Into<String>) -> Self {
        Self {
            kind: "closed".into(),
            snapshot: None,
            state: None,
            route: None,
            detail: Some(reason.into()),
        }
    }
}

enum SessionCmd {
    Input { epoch: u64, data: Vec<u8> },
    Resize { cols: u16, rows: u16 },
    Interrupt,
    Scroll { epoch: u64, delta: i32 },
    Reconnect,
    Disconnect,
}

#[derive(Clone)]
struct SessionEntry {
    reg_id: u64,
    cmd_tx: mpsc::Sender<SessionCmd>,
    input_gate: Arc<InputEpochGate>,
}

static NEXT_REG_ID: AtomicU64 = AtomicU64::new(1);
static RUNTIME: OnceLock<Runtime> = OnceLock::new();
static SESSIONS: OnceLock<Mutex<HashMap<String, SessionEntry>>> = OnceLock::new();

pub fn runtime() -> &'static Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("create rawtty tokio runtime")
    })
}

fn sessions_map() -> &'static Mutex<HashMap<String, SessionEntry>> {
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Run a single JSON-RPC call on channel 0 with bounded timeout, preserving `ProtocolError`.
async fn call_rpc_once<R, W>(
    reader: &mut R,
    writer: &mut W,
    id: u64,
    method: &str,
    params: Value,
) -> Result<Value, ProtocolError>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let fut = async {
        let req = JsonRpcRequest::new(id, method, params);
        let payload = serde_json::to_vec(&req)?;
        write_frame(writer, &Frame::data(0, payload)).await?;

        loop {
            let frame = read_frame(reader).await?;
            if frame.channel == 0 && frame.kind == FrameKind::Data {
                let resp: JsonRpcResponse = serde_json::from_slice(&frame.payload)?;
                if resp.id == Some(id) {
                    return resp.into_result();
                }
            }
        }
    };
    timeout(RPC_TIMEOUT, fut)
        .await
        .map_err(|_| ProtocolError::Io(std::io::Error::new(std::io::ErrorKind::TimedOut, "RPC timeout")))?
}

pub fn list_remote_terminals(config: HostConfig) -> Result<Vec<RemoteTerminalInfo>, String> {
    runtime().block_on(async move {
        let conn = connect_raced(&config).await?;
        let (mut reader, mut writer) = tokio::io::split(conn.stream);
        let _hello = timeout(RPC_TIMEOUT, handshake_framed(&mut reader, &mut writer))
            .await
            .map_err(|_| "herdr-core hello timed out".to_string())?
            .map_err(|e| e.to_string())?;

        let val = call_rpc_once(
            &mut reader,
            &mut writer,
            2,
            "terminal.list",
            serde_json::json!({ "all": false }),
        )
        .await
        .map_err(|e| e.to_string())?;
        let list: ListResultWire =
            serde_json::from_value(val).map_err(|e| format!("decode terminal.list: {e}"))?;

        Ok(list
            .terminals
            .into_iter()
            .map(|t| RemoteTerminalInfo {
                address: t.address,
                name: t.name,
                title: t.title,
                cwd: t.cwd,
                state: t.state,
                cols: t.cols,
                rows: t.rows,
                status_state: t.status.as_ref().and_then(|s| s.state.clone()),
                status_kind: t.status.as_ref().and_then(|s| s.kind.clone()),
                status_message: t.status.as_ref().and_then(|s| s.msg.clone()),
            })
            .collect())
    })
}

pub fn start_session<F>(
    session_id: String,
    config: HostConfig,
    terminal_id: String,
    cols: u16,
    rows: u16,
    emit: F,
) -> Result<(), String>
where
    F: Fn(TerminalEvent) -> bool + Send + Sync + 'static,
{
    if session_id.trim().is_empty() {
        return Err("session_id must not be empty".to_string());
    }
    let reg_id = NEXT_REG_ID.fetch_add(1, Ordering::Relaxed);
    let (cmd_tx, cmd_rx) = mpsc::channel::<SessionCmd>(CMD_QUEUE_CAPACITY);
    let input_gate = Arc::new(InputEpochGate::new());
    let entry = SessionEntry {
        reg_id,
        cmd_tx,
        input_gate: Arc::clone(&input_gate),
    };
    let replaced = {
        let mut map = sessions_map()
            .lock()
            .map_err(|_| "session map poisoned".to_string())?;
        map.insert(session_id.clone(), entry)
    };
    if let Some(old) = replaced {
        old.input_gate.on_disconnected();
        let _ = old.cmd_tx.try_send(SessionCmd::Disconnect);
    }

    let sid = session_id;
    let emit = Arc::new(emit);
    runtime().spawn(async move {
        run_session_loop(config, terminal_id, cols, rows, cmd_rx, input_gate, emit).await;
        if let Ok(mut map) = sessions_map().lock() {
            // Only remove our own registration so a reused session_id is never clobbered.
            if map.get(&sid).is_some_and(|existing| existing.reg_id == reg_id) {
                map.remove(&sid);
            }
        }
    });

    Ok(())
}

pub fn send_input(session_id: &str, data: Vec<u8>) -> Result<(), String> {
    if data.is_empty() {
        return Ok(());
    }
    let entry = lookup_session(session_id)?;
    // Hard safety invariant: drop immediately if currently disconnected/reconnecting.
    let Some(epoch) = entry.input_gate.stamp_for_send() else {
        return Ok(());
    };
    entry
        .cmd_tx
        .try_send(SessionCmd::Input { epoch, data })
        .map_err(|_| "input queue full".to_string())
}

pub fn send_resize(session_id: &str, cols: u16, rows: u16) -> Result<(), String> {
    send_cmd(session_id, SessionCmd::Resize { cols, rows })
}

pub fn send_interrupt(session_id: &str) -> Result<(), String> {
    send_cmd(session_id, SessionCmd::Interrupt)
}

pub fn scroll_terminal(session_id: &str, delta_lines: i32) -> Result<(), String> {
    let entry = lookup_session(session_id)?;
    let Some(epoch) = entry.input_gate.stamp_for_send() else {
        return Ok(());
    };
    let _ = entry.cmd_tx.try_send(SessionCmd::Scroll { epoch, delta: delta_lines });
    Ok(())
}

pub fn reconnect_terminal(session_id: &str) -> Result<(), String> {
    send_cmd(session_id, SessionCmd::Reconnect)
}

pub fn disconnect_terminal(session_id: &str) -> Result<(), String> {
    send_cmd(session_id, SessionCmd::Disconnect)
}

fn lookup_session(session_id: &str) -> Result<SessionEntry, String> {
    let map = sessions_map()
        .lock()
        .map_err(|_| "session map poisoned".to_string())?;
    map.get(session_id)
        .cloned()
        .ok_or_else(|| format!("unknown session_id {session_id}"))
}

fn send_cmd(session_id: &str, cmd: SessionCmd) -> Result<(), String> {
    let entry = lookup_session(session_id)?;
    entry
        .cmd_tx
        .try_send(cmd)
        .map_err(|e| format!("session command queue full or closed: {e}"))
}

enum PtyInbound {
    Data(Vec<u8>),
    Resize(u16, u16),
    Closed(String),
    Overflow,
    TransportError(String),
}

async fn sleep_backoff_cancellable(
    ms: u64,
    cmd_rx: &mut mpsc::Receiver<SessionCmd>,
    cur_cols: &mut u16,
    cur_rows: &mut u16,
    vt: &mut VtEngine,
) -> bool {
    let sleep = tokio::time::sleep(Duration::from_millis(ms));
    tokio::pin!(sleep);
    loop {
        tokio::select! {
            _ = &mut sleep => return true,
            cmd = cmd_rx.recv() => {
                match cmd {
                    None | Some(SessionCmd::Disconnect) => return false,
                    Some(SessionCmd::Resize { cols, rows }) => {
                        *cur_cols = cols.max(2);
                        *cur_rows = rows.max(2);
                        let _ = vt.resize(*cur_cols, *cur_rows, 8, 16);
                    }
                    Some(SessionCmd::Reconnect) => return true,
                    Some(SessionCmd::Input { .. }) | Some(SessionCmd::Interrupt) => {
                        // Safety invariant: discard keystrokes during reconnect backoff.
                    }
                    _ => {}
                }
            }
        }
    }
}

async fn run_session_loop<F>(
    config: HostConfig,
    terminal_id: String,
    initial_cols: u16,
    initial_rows: u16,
    mut cmd_rx: mpsc::Receiver<SessionCmd>,
    input_gate: Arc<InputEpochGate>,
    emit: Arc<F>,
) where
    F: Fn(TerminalEvent) -> bool + Send + Sync + 'static,
{
    let mut cur_cols = initial_cols.max(2);
    let mut cur_rows = initial_rows.max(2);
    let mut vt = match VtEngine::new(cur_cols, cur_rows) {
        Ok(v) => v,
        Err(e) => {
            let _ = emit(TerminalEvent::error(e));
            let _ = emit(TerminalEvent::closed("vt_init_failed"));
            return;
        }
    };

    let mut is_resumed = false;
    let mut backoff_ms: u64 = 500;

    loop {
        input_gate.on_disconnected();
        vt.clear_pending_replies();

        if !emit(TerminalEvent::connection_status(
            if is_resumed {
                "reconnecting"
            } else {
                "connecting"
            },
            "",
            format!("Connecting to {terminal_id}..."),
        )) {
            return;
        }

        // Allow Disconnect while racing SSH connect so UI never hangs waiting on a dead host.
        let conn = {
            let connect_fut = connect_raced(&config);
            tokio::pin!(connect_fut);
            let result = loop {
                tokio::select! {
                    res = &mut connect_fut => break res,
                    cmd = cmd_rx.recv() => {
                        match cmd {
                            None | Some(SessionCmd::Disconnect) => {
                                let _ = emit(TerminalEvent::closed("disconnected"));
                                return;
                            }
                            Some(SessionCmd::Resize { cols, rows }) => {
                                cur_cols = cols.max(2);
                                cur_rows = rows.max(2);
                                let _ = vt.resize(cur_cols, cur_rows, 8, 16);
                            }
                            Some(SessionCmd::Input { .. }) | Some(SessionCmd::Interrupt) => {
                                // Safety invariant: discard keystrokes during connect/reconnect.
                            }
                            _ => {}
                        }
                    }
                }
            };
            match result {
                Ok(c) => c,
                Err(err) => {
                    if !emit(TerminalEvent::connection_status("reconnecting", "", err)) {
                        return;
                    }
                    if !sleep_backoff_cancellable(
                        backoff_ms,
                        &mut cmd_rx,
                        &mut cur_cols,
                        &mut cur_rows,
                        &mut vt,
                    )
                    .await
                    {
                        let _ = emit(TerminalEvent::closed("disconnected"));
                        return;
                    }
                    backoff_ms = (backoff_ms * 2).min(4000);
                    is_resumed = true;
                    continue;
                }
            }
        };

        let route = conn.route.clone();
        let _keep_handle = conn._handle;
        let (mut reader, mut writer) = tokio::io::split(conn.stream);

        let hello = match timeout(RPC_TIMEOUT, handshake_framed(&mut reader, &mut writer)).await {
            Ok(Ok(h)) => h,
            Ok(Err(e)) => {
                if !emit(TerminalEvent::connection_status(
                    "reconnecting",
                    route,
                    format!("handshake failed: {e}"),
                )) {
                    return;
                }
                is_resumed = true;
                if !sleep_backoff_cancellable(
                    backoff_ms,
                    &mut cmd_rx,
                    &mut cur_cols,
                    &mut cur_rows,
                    &mut vt,
                )
                .await
                {
                    let _ = emit(TerminalEvent::closed("disconnected"));
                    return;
                }
                backoff_ms = (backoff_ms * 2).min(4000);
                continue;
            }
            Err(_) => {
                if !emit(TerminalEvent::connection_status(
                    "reconnecting",
                    route,
                    "handshake timed out",
                )) {
                    return;
                }
                is_resumed = true;
                if !sleep_backoff_cancellable(
                    backoff_ms,
                    &mut cmd_rx,
                    &mut cur_cols,
                    &mut cur_rows,
                    &mut vt,
                )
                .await
                {
                    let _ = emit(TerminalEvent::closed("disconnected"));
                    return;
                }
                backoff_ms = (backoff_ms * 2).min(4000);
                continue;
            }
        };

        let attach_val = match call_rpc_once(
            &mut reader,
            &mut writer,
            2,
            "terminal.attach",
            serde_json::json!({
                "terminal": terminal_id,
                "cols": cur_cols,
                "rows": cur_rows,
                "resumed": is_resumed,
                "history": 2000
            }),
        )
        .await
        {
            Ok(v) => v,
            Err(ProtocolError::Rpc { code, message }) => {
                let msg = format!("terminal.attach rejected ({code}): {message}");
                let _ = emit(TerminalEvent::error(msg.clone()));
                let _ = emit(TerminalEvent::closed(msg));
                return;
            }
            Err(transient) => {
                // I/O drop or timeout during attach -> reconnect rather than closing permanently.
                if !emit(TerminalEvent::connection_status(
                    "reconnecting",
                    route,
                    format!("attach interrupted: {transient}"),
                )) {
                    return;
                }
                is_resumed = true;
                if !sleep_backoff_cancellable(
                    backoff_ms,
                    &mut cmd_rx,
                    &mut cur_cols,
                    &mut cur_rows,
                    &mut vt,
                )
                .await
                {
                    let _ = emit(TerminalEvent::closed("disconnected"));
                    return;
                }
                backoff_ms = (backoff_ms * 2).min(4000);
                continue;
            }
        };

        let attach: AttachResultWire = match serde_json::from_value(attach_val) {
            Ok(a) => a,
            Err(e) => {
                let msg = format!("invalid attach reply: {e}");
                let _ = emit(TerminalEvent::error(msg.clone()));
                let _ = emit(TerminalEvent::closed(msg));
                return;
            }
        };

        let attach_channel = attach.channel;
        let use_automatic_input = hello.supports_automatic_input() && attach.automatic_input;

        // Drain any commands queued while connect/handshake/attach were in flight:
        // discard Input/Interrupt unconditionally, apply Resize, honor Disconnect.
        let mut pending_resize_after_attach: Option<(u16, u16)> = None;
        while let Ok(stale_cmd) = cmd_rx.try_recv() {
            match stale_cmd {
                SessionCmd::Disconnect => {
                    let _ = write_frame(&mut writer, &Frame::close(attach_channel)).await;
                    let _ = emit(TerminalEvent::closed("disconnected"));
                    return;
                }
                SessionCmd::Resize { cols, rows } => {
                    let c = cols.max(2);
                    let r = rows.max(2);
                    if c != cur_cols || r != cur_rows {
                        cur_cols = c;
                        cur_rows = r;
                        let _ = vt.resize(cur_cols, cur_rows, 8, 16);
                        pending_resize_after_attach = Some((c, r));
                    }
                }
                SessionCmd::Input { .. } | SessionCmd::Interrupt => {
                    // Hard safety invariant: discard pre-attach keystrokes.
                }
                _ => {}
            }
        }

        // Open a brand-new input epoch only after attach succeeds and stale commands are drained.
        let active_epoch = input_gate.on_connected();
        backoff_ms = 500;

        if !emit(TerminalEvent::connection_status(
            "connected",
            route.clone(),
            format!("Attached to {} ({route})", attach.terminal.address),
        )) {
            return;
        }

        // Separate high-priority control channel (`ctrl_tx`: CREDIT, RESIZE, INTERRUPT, CLOSE)
        // from data channel (`data_tx`: keystrokes/pastes) so pastes never block Ctrl-C or credits.
        let (pty_tx, mut pty_rx) = mpsc::channel::<PtyInbound>(PTY_RECV_QUEUE_CAPACITY);
        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<Frame>(64);
        let (data_tx, mut data_rx) = mpsc::channel::<Frame>(128);

        if let Some((c, r)) = pending_resize_after_attach {
            let _ = ctrl_tx.try_send(Frame::resize(attach_channel, c, r));
        }

        let writer_task = tokio::spawn(async move {
            loop {
                let frame = tokio::select! {
                    biased;
                    f = ctrl_rx.recv() => match f {
                        Some(frame) => frame,
                        None => break,
                    },
                    f = data_rx.recv() => match f {
                        Some(frame) => frame,
                        None => {
                            // Drain any remaining control frames (such as CLOSE) without sending data.
                            while let Some(cf) = ctrl_rx.recv().await {
                                let is_close = cf.kind == FrameKind::Close;
                                if write_frame(&mut writer, &cf).await.is_err() || is_close {
                                    return;
                                }
                            }
                            break;
                        }
                    },
                };
                let is_close = frame.kind == FrameKind::Close;
                if write_frame(&mut writer, &frame).await.is_err() || is_close {
                    break;
                }
            }
        });

        let reader_task = tokio::spawn(async move {
            loop {
                match read_frame(&mut reader).await {
                    Ok(frame) => {
                        if frame.channel == 0 {
                            continue;
                        }
                        if frame.channel != attach_channel {
                            continue;
                        }
                        match frame.kind {
                            FrameKind::Data => {
                                // Bounded receive queue: on overflow, drop stream & reattach
                                // instead of blocking channel 0 / terminal.interrupt!
                                if pty_tx.try_send(PtyInbound::Data(frame.payload)).is_err() {
                                    let _ = pty_tx.send(PtyInbound::Overflow).await;
                                    break;
                                }
                            }
                            FrameKind::Resize | FrameKind::SizeControl => {
                                if frame.payload.len() >= 4 {
                                    let c = u16::from_le_bytes([frame.payload[0], frame.payload[1]]);
                                    let r = u16::from_le_bytes([frame.payload[2], frame.payload[3]]);
                                    if pty_tx.try_send(PtyInbound::Resize(c, r)).is_err() {
                                        let _ = pty_tx.send(PtyInbound::Overflow).await;
                                        break;
                                    }
                                }
                            }
                            FrameKind::Close => {
                                let reason = String::from_utf8_lossy(&frame.payload).into_owned();
                                let _ = pty_tx.send(PtyInbound::Closed(reason)).await;
                                break;
                            }
                            _ => {}
                        }
                    }
                    Err(e) => {
                        let _ = pty_tx
                            .send(PtyInbound::TransportError(e.to_string()))
                            .await;
                        break;
                    }
                }
            }
        });

        let mut next_rpc_id: u64 = 10;
        let mut uncredited_bytes: u32 = 0;
        let mut needs_flush = true;
        let mut force_full_next = true;
        let mut flush_tick = tokio::time::interval(FRAME_COALESCE_INTERVAL);
        flush_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

        let mut should_reconnect = false;
        let mut immediate_reconnect = false;
        let mut final_close_reason: Option<String> = None;

        loop {
            tokio::select! {
                inbound = pty_rx.recv() => {
                    match inbound {
                        Some(PtyInbound::Data(bytes)) => {
                            let n = bytes.len() as u32;
                            vt.write_bytes(&bytes);
                            let replies = vt.drain_pty_replies();
                            if !replies.is_empty() {
                                let reply_frame = if use_automatic_input {
                                    Frame::automatic_input(attach_channel, replies)
                                } else {
                                    Frame::data(attach_channel, replies)
                                };
                                let _ = ctrl_tx.try_send(reply_frame);
                            }
                            uncredited_bytes = uncredited_bytes.saturating_add(n);
                            if uncredited_bytes >= CREDIT_BATCH_THRESHOLD
                                && ctrl_tx.try_send(Frame::credit(attach_channel, uncredited_bytes)).is_ok()
                            {
                                uncredited_bytes = 0;
                            }
                            needs_flush = true;
                        }
                        Some(PtyInbound::Resize(c, r)) => {
                            if c > 0 && r > 0 {
                                cur_cols = c;
                                cur_rows = r;
                                let _ = vt.resize(cur_cols, cur_rows, 8, 16);
                                force_full_next = true;
                                needs_flush = true;
                            }
                        }
                        Some(PtyInbound::Overflow) => {
                            let _ = ctrl_tx.try_send(Frame::close(attach_channel));
                            should_reconnect = true;
                            break;
                        }
                        Some(PtyInbound::Closed(reason)) => {
                            let is_final = serde_json::from_str::<Value>(&reason)
                                .ok()
                                .and_then(|v| v.get("reason").and_then(|r| r.as_str()).map(String::from))
                                .is_some_and(|r| r == "exited" || r == "killed");
                            if is_final {
                                final_close_reason = Some(reason);
                            } else {
                                should_reconnect = true;
                            }
                            break;
                        }
                        Some(PtyInbound::TransportError(err)) => {
                            if !emit(TerminalEvent::connection_status(
                                "reconnecting",
                                route.clone(),
                                format!("Transport dropped: {err}"),
                            )) {
                                break;
                            }
                            should_reconnect = true;
                            break;
                        }
                        None => {
                            should_reconnect = true;
                            break;
                        }
                    }
                }
                cmd = cmd_rx.recv() => {
                    match cmd {
                        None | Some(SessionCmd::Disconnect) => {
                            let _ = ctrl_tx.try_send(Frame::close(attach_channel));
                            final_close_reason = Some("disconnected".into());
                            break;
                        }
                        Some(SessionCmd::Input { epoch, data }) => {
                            // Only accept input stamped for this exact active attach epoch.
                            if epoch == active_epoch && input_gate.is_current(epoch) {
                                vt.scroll_to_bottom();
                                if data_tx.try_send(Frame::data(attach_channel, data)).is_err() {
                                    // Never silently drop mid-paste chunks and let a later `\r` execute.
                                    input_gate.on_disconnected();
                                    let _ = emit(TerminalEvent::error(
                                        "Outbound input queue full; reconnecting to prevent truncated input",
                                    ));
                                    let _ = ctrl_tx.try_send(Frame::close(attach_channel));
                                    should_reconnect = true;
                                    break;
                                }
                            }
                        }
                        Some(SessionCmd::Resize { cols, rows }) => {
                            let cols = cols.max(2);
                            let rows = rows.max(2);
                            if (cols != cur_cols || rows != cur_rows)
                                && ctrl_tx.try_send(Frame::resize(attach_channel, cols, rows)).is_ok()
                            {
                                cur_cols = cols;
                                cur_rows = rows;
                                let _ = vt.resize(cur_cols, cur_rows, 8, 16);
                                force_full_next = true;
                                needs_flush = true;
                            }
                        }
                        Some(SessionCmd::Interrupt) => {
                            let id = next_rpc_id;
                            next_rpc_id += 1;
                            let req = JsonRpcRequest::new(
                                id,
                                "terminal.interrupt",
                                serde_json::json!({ "terminal": terminal_id, "timeout": 3.0 }),
                            );
                            if let Ok(payload) = serde_json::to_vec(&req) {
                                let _ = ctrl_tx.try_send(Frame::data(0, payload));
                            }
                        }
                        Some(SessionCmd::Scroll { epoch, delta }) => {
                            if epoch == active_epoch && input_gate.is_current(epoch) {
                                if let Some(bytes) = vt.encode_scroll_bytes(delta) {
                                    if !bytes.is_empty() {
                                        let _ = data_tx.try_send(Frame::data(attach_channel, bytes));
                                    }
                                } else {
                                    vt.scroll_viewport(delta as isize);
                                    force_full_next = true;
                                    needs_flush = true;
                                }
                            }
                        }
                        Some(SessionCmd::Reconnect) => {
                            let _ = ctrl_tx.try_send(Frame::close(attach_channel));
                            should_reconnect = true;
                            immediate_reconnect = true;
                            break;
                        }
                    }
                }
                _ = flush_tick.tick() => {
                    if uncredited_bytes > 0
                        && ctrl_tx.try_send(Frame::credit(attach_channel, uncredited_bytes)).is_ok()
                    {
                        uncredited_bytes = 0;
                    }
                    if needs_flush {
                        if let Ok(Some(snap)) = vt.take_snapshot(force_full_next) {
                            if !emit(TerminalEvent::snapshot(snap)) {
                                let _ = ctrl_tx.try_send(Frame::close(attach_channel));
                                break;
                            }
                            needs_flush = false;
                            force_full_next = false;
                        }
                    }
                }
            }
        }

        // Unconditionally close input gate and drop stale replies before teardown.
        input_gate.on_disconnected();
        vt.clear_pending_replies();
        reader_task.abort();
        drop(data_tx);
        drop(ctrl_tx);
        // Give writer a brief window to flush CLOSE cleanly before aborting.
        let _ = timeout(Duration::from_millis(200), writer_task).await;

        if let Some(reason) = final_close_reason {
            let _ = emit(TerminalEvent::closed(reason));
            return;
        }
        if !should_reconnect {
            return;
        }
        is_resumed = true;
        if !immediate_reconnect {
            if !sleep_backoff_cancellable(
                backoff_ms,
                &mut cmd_rx,
                &mut cur_cols,
                &mut cur_rows,
                &mut vt,
            )
            .await
            {
                let _ = emit(TerminalEvent::closed("disconnected"));
                return;
            }
            backoff_ms = (backoff_ms * 2).min(4000);
        } else {
            backoff_ms = 500;
        }
    }
}
