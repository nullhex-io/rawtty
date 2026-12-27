//! Public API exposed to Flutter via `flutter_rust_bridge`.

use crate::frb_generated::StreamSink;
use crate::host::{self, HostEvent, PromptSendOutcome, PutFileOutcome, RemoteTemplateInfo};
use crate::session::{self, RemoteTerminalInfo, TerminalEvent};
use crate::ssh::{
    self, GeneratedSshKeypair, HostConfig, ProbedRouteKey,
};
use crate::tunnel;
use crate::vt;
use std::time::Duration;

pub use crate::host::{
    HostEvent as FrbHostEvent, HostSpaceInfo as FrbHostSpaceInfo,
    HostTerminalInfo as FrbHostTerminalInfo, PromptSendOutcome as FrbPromptSendOutcome,
    PutFileOutcome as FrbPutFileOutcome, RemoteTemplateInfo as FrbRemoteTemplateInfo,
};
pub use crate::session::{RemoteTerminalInfo as FrbTerminalInfo, TerminalEvent as FrbTerminalEvent};
pub use crate::ssh::{
    GeneratedSshKeypair as FrbGeneratedSshKeypair, HostConfig as FrbHostConfig,
    ProbedRouteKey as FrbProbedRouteKey,
};
pub use crate::vt::{
    CursorSnapshot, DirtyRow, ProgramStatusSnapshot, TerminalRun, TerminalSnapshot,
};

/// Phase 1 smoke check: allocates an 80x24 libghostty-vt instance, feeds `"rawtty ok\r\n"`,
/// and returns row 0 text (`"rawtty ok"`).
pub fn vt_smoke_check() -> Result<String, String> {
    vt::vt_smoke_check()
}

// =============================================================================
// Milestone 1: Multiplexed Host Connection, Spaces/Events, Pairing & SSH Helpers
// =============================================================================

/// Opens a persistent multiplexed framed `herdr-core connect` connection for `host_id`
/// carrying Channel 0 RPCs, Channel E `events.subscribe`, and Channel A `terminal.attach`.
pub fn connect_host(
    host_id: String,
    config: HostConfig,
    sink: StreamSink<HostEvent>,
) -> Result<(), String> {
    host::connect_host(host_id, config, move |ev| sink.add(ev).is_ok())
}

pub fn disconnect_host(host_id: String) -> Result<(), String> {
    host::disconnect_host(&host_id)
}

pub fn ping_host(host_id: String) -> Result<(), String> {
    host::ping_host(&host_id)
}

pub fn reconnect_host(host_id: String) -> Result<(), String> {
    host::reconnect_host(&host_id)
}

pub fn attach_host_terminal(
    host_id: String,
    terminal_id: String,
    cols: u16,
    rows: u16,
    resumed: bool,
    observe: bool,
) -> Result<(), String> {
    host::attach_host_terminal(&host_id, terminal_id, cols, rows, resumed, observe)
}

pub fn detach_host_terminal(host_id: String) -> Result<(), String> {
    host::detach_host_terminal(&host_id)
}

pub fn host_send_input(
    host_id: String,
    terminal_id: String,
    attach_gen: u64,
    data: Vec<u8>,
) -> Result<(), String> {
    host::host_send_input(&host_id, terminal_id, attach_gen, data)
}

pub fn host_send_resize(
    host_id: String,
    terminal_id: String,
    attach_gen: u64,
    cols: u16,
    rows: u16,
) -> Result<(), String> {
    host::host_send_resize(&host_id, terminal_id, attach_gen, cols, rows)
}

pub fn host_scroll_terminal(host_id: String, delta_lines: i32) -> Result<(), String> {
    host::host_scroll_terminal(&host_id, delta_lines, false)
}

/// Scrolls the history kept on the phone. Does nothing where the program does its own
/// scrolling, and never sends anything to the host.
pub fn host_scroll_history(host_id: String, delta_lines: i32) -> Result<(), String> {
    host::host_scroll_terminal(&host_id, delta_lines, true)
}

/// The text of the attached terminal between two cells, both included. Rows are the numbers
/// of `TerminalSnapshot::history_top`, valid for `epoch` only.
pub fn host_selection_text(
    host_id: String,
    epoch: u32,
    start_row: u32,
    start_col: u16,
    end_row: u32,
    end_col: u16,
) -> Result<String, String> {
    host::host_selection_text(&host_id, epoch, (start_row, start_col), (end_row, end_col))
}

pub fn host_send_prompt(
    host_id: String,
    terminal_id: String,
    text: String,
) -> Result<PromptSendOutcome, String> {
    host::host_send_prompt(&host_id, &terminal_id, &text)
}

pub fn host_interrupt_terminal(host_id: String, terminal_id: String) -> Result<String, String> {
    host::host_interrupt_terminal(&host_id, &terminal_id)
}

pub fn host_mark_seen(host_id: String, terminal_id: String, turn: u64) -> Result<(), String> {
    host::host_mark_seen(&host_id, &terminal_id, turn)
}

pub fn host_read_terminal_text(
    host_id: String,
    terminal_id: String,
    lines: u32,
) -> Result<String, String> {
    host::host_read_terminal_text(&host_id, &terminal_id, lines)
}

/// The uncommitted work in `cwd` on the host: `git status --short` and `git diff HEAD`.
pub fn host_git_changes(host_id: String, cwd: String) -> Result<host::HostGitChanges, String> {
    host::host_git_changes(&host_id, &cwd)
}

/// Reads a file on the host, at most 8 MB. `cwd` is the folder a relative `path` starts from.
pub fn host_read_file(host_id: String, cwd: String, path: String) -> Result<host::HostFile, String> {
    host::host_read_file(&host_id, &cwd, &path)
}

pub fn host_list_templates(host_id: String) -> Result<Vec<RemoteTemplateInfo>, String> {
    host::host_list_templates(&host_id)
}

pub fn host_create_terminal(
    host_id: String,
    command_or_template: String,
    cwd: Option<String>,
    name: Option<String>,
    space_id: Option<String>,
) -> Result<String, String> {
    host::host_create_terminal(&host_id, &command_or_template, cwd, name, space_id)
}

pub fn host_kill_terminal(host_id: String, terminal_id: String) -> Result<(), String> {
    host::host_kill_terminal(&host_id, &terminal_id)
}

pub fn host_put_file(
    host_id: String,
    terminal_id: String,
    name: String,
    data: Vec<u8>,
) -> Result<PutFileOutcome, String> {
    host::host_put_file(&host_id, &terminal_id, &name, data)
}

pub fn host_get_usage(host_id: String, force_refresh: bool) -> Result<String, String> {
    host::host_get_usage(&host_id, force_refresh)
}

/// Generates a fresh Ed25519 SSH keypair for on-device Keychain/Keystore storage.
pub fn generate_ssh_keypair(comment: String) -> Result<GeneratedSshKeypair, String> {
    ssh::generate_ed25519_keypair(&comment)
}

/// Probes SSH host key SHA-256 fingerprints across routes for interactive TOFU confirmation.
pub fn probe_ssh_host_keys(routes: Vec<String>) -> Result<Vec<ProbedRouteKey>, String> {
    Ok(session::runtime().block_on(ssh::probe_host_keys(&routes)))
}

/// Computes the deterministic 6-digit pairing SAS (`NNN-NNN`) shared with `rawtty pair`.
pub fn compute_pairing_sas(
    pair_secret_b64: String,
    nonce: String,
    ssh_pubkey: String,
) -> Result<String, String> {
    rawtty_crypto::derive_pairing_sas(&pair_secret_b64, &nonce, &ssh_pubkey)
        .map_err(|e| e.to_string())
}

/// Completes 1B QR pairing over SSH port 22 using the single-use bootstrap key & pinned host key.
pub fn enroll_via_qr_ssh(
    routes: Vec<String>,
    username: String,
    bootstrap_key_pem: String,
    expected_host_key_sha256: String,
    nonce: String,
    enroll_json: String,
) -> Result<String, String> {
    let cfg = HostConfig {
        routes,
        username,
        private_key_pem: bootstrap_key_pem,
        passphrase: None,
        expected_host_key_sha256: Some(expected_host_key_sha256),
        remote_command: String::new(),
    };
    session::runtime()
        .block_on(ssh::exec_one_shot_stdin(
            &cfg,
            &format!("enroll {nonce}"),
            enroll_json.as_bytes(),
            // Longer than `rawtty-gate` waits for the host's answer (at most 151 s).
            Duration::from_secs(160),
        ))
        .map_err(|e| e.to_string())
}

/// Updates an already-enrolled phone's APNs/FCM token over its restricted `rawtty-gate` SSH key.
pub fn update_push_over_ssh(config: HostConfig, update_json: String) -> Result<String, String> {
    session::runtime()
        .block_on(ssh::exec_one_shot_stdin(
            &config,
            "update-push",
            update_json.as_bytes(),
            Duration::from_secs(15),
        ))
        .map_err(|e| e.to_string())
}

/// Serves `port` of the host's loopback on the same port of this phone's, until
/// `close_host_tunnel` or the loss of the SSH connection. Replaces an open tunnel.
pub fn open_host_tunnel(config: HostConfig, port: u16) -> Result<(), String> {
    tunnel::open_host_tunnel(config, port)
}

/// Also ends an `open_host_tunnel` that is still waiting; that call then returns an error.
pub fn close_host_tunnel() {
    tunnel::close_host_tunnel()
}

// =============================================================================
// Legacy Milestone 0 Single-Session Functions (preserved for spike/test parity)
// =============================================================================

/// Lists live terminals from `herdr-core` over direct SSH with Happy Eyeballs route racing.
pub fn list_remote_terminals(config: HostConfig) -> Result<Vec<RemoteTerminalInfo>, String> {
    session::list_remote_terminals(config)
}

/// Attaches to `terminal_id` over framed SSH and streams dirty-row `libghostty-vt` snapshots.
pub fn connect_terminal(
    session_id: String,
    config: HostConfig,
    terminal_id: String,
    cols: u16,
    rows: u16,
    sink: StreamSink<TerminalEvent>,
) -> Result<(), String> {
    session::start_session(session_id, config, terminal_id, cols, rows, move |ev| {
        sink.add(ev).is_ok()
    })
}

pub fn send_input(session_id: String, data: Vec<u8>) -> Result<(), String> {
    session::send_input(&session_id, data)
}

pub fn send_resize(session_id: String, cols: u16, rows: u16) -> Result<(), String> {
    session::send_resize(&session_id, cols, rows)
}

pub fn send_interrupt(session_id: String) -> Result<(), String> {
    session::send_interrupt(&session_id)
}

pub fn scroll_terminal(session_id: String, delta_lines: i32) -> Result<(), String> {
    session::scroll_terminal(&session_id, delta_lines)
}

pub fn reconnect_terminal(session_id: String) -> Result<(), String> {
    session::reconnect_terminal(&session_id)
}

pub fn disconnect_terminal(session_id: String) -> Result<(), String> {
    session::disconnect_terminal(&session_id)
}
