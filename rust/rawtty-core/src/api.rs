//! Public API exposed to Flutter via `flutter_rust_bridge`.

use crate::frb_generated::StreamSink;
use crate::session::{self, RemoteTerminalInfo, TerminalEvent};
use crate::ssh::HostConfig;
use crate::vt;

pub use crate::session::{RemoteTerminalInfo as FrbTerminalInfo, TerminalEvent as FrbTerminalEvent};
pub use crate::ssh::HostConfig as FrbHostConfig;
pub use crate::vt::{
    CursorSnapshot, DirtyRow, ProgramStatusSnapshot, TerminalRun, TerminalSnapshot,
};

/// Phase 1 smoke check: allocates an 80x24 libghostty-vt instance, feeds `"rawtty ok\r\n"`,
/// and returns row 0 text (`"rawtty ok"`).
pub fn vt_smoke_check() -> Result<String, String> {
    vt::vt_smoke_check()
}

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
