//! Safe wrapper around `libghostty-vt` producing compact run-batched dirty-row snapshots.

use crate::vt_ffi::*;
use flutter_rust_bridge::frb;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

/// Upper bound on how long DEC mode 2026 synchronized output may defer a repaint.
const SYNC_HOLD_MAX_DURATION: Duration = Duration::from_millis(150);

/// Style bitmask sent to Flutter (matches Impeller Canvas painter expectations).
pub const RUN_FLAG_BOLD: u16 = 1 << 0;
pub const RUN_FLAG_ITALIC: u16 = 1 << 1;
pub const RUN_FLAG_FAINT: u16 = 1 << 2;
pub const RUN_FLAG_UNDERLINE: u16 = 1 << 3;
pub const RUN_FLAG_STRIKETHROUGH: u16 = 1 << 4;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalRun {
    pub start_col: u16,
    pub col_span: u16,
    pub text: String,
    pub fg_argb: u32,
    pub bg_argb: u32,
    pub flags: u16,
    pub is_wide: bool,
}

/// A hyperlink the program attached to cells `[start_col..=end_col]` of a row (OSC 8).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RowLink {
    pub start_col: u16,
    pub end_col: u16,
    pub uri: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirtyRow {
    pub y: u16,
    pub runs: Vec<TerminalRun>,
    /// None when the row has no hyperlinks.
    pub links: Option<Vec<RowLink>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CursorSnapshot {
    pub x: u16,
    pub y: u16,
    pub visible: bool,
    /// 0 = bar, 1 = block, 2 = underline, 3 = hollow block
    pub style: u8,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProgramStatusSnapshot {
    pub state: String,
    pub kind: String,
    pub message: String,
    pub title: String,
}

/// The defaults keep snapshots built in Dart (tests) free of the row numbers.
#[frb]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalSnapshot {
    pub full_redraw: bool,
    pub cols: u16,
    pub rows: u16,
    pub default_fg_argb: u32,
    pub default_bg_argb: u32,
    pub cursor: CursorSnapshot,
    pub dirty_rows: Vec<DirtyRow>,
    pub title: String,
    pub program_status: Option<ProgramStatusSnapshot>,
    pub alt_screen: bool,
    pub bracketed_paste: bool,
    pub app_cursor_keys: bool,
    /// The number of the main-screen row at the top of the view. A line of text keeps its
    /// number (this plus its row in the view) through output, scrolling and the loss of old
    /// history, for as long as `history_epoch` stays the same.
    #[frb(default = 0)]
    pub history_top: u32,
    /// Changes whenever row numbers from before cannot be compared with those after. No two
    /// engines share a value, so numbers from an earlier attach never match by chance.
    #[frb(default = 0)]
    pub history_epoch: u32,
}

static NEXT_HISTORY_EPOCH: AtomicU32 = AtomicU32::new(1);

struct CallbackState {
    pty_replies: Vec<u8>,
    render_held: bool,
    render_hold_since: Option<Instant>,
    title_dirty: bool,
    meta_dirty: bool,
    program_status: Option<ProgramStatusSnapshot>,
    clipboard: Option<ClipboardText>,
}

/// Text a program asked to put on the clipboard (OSC 52 and the like).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClipboardText {
    Text(String),
    /// More than [`MAX_CLIPBOARD_BYTES`]; the text is not kept.
    TooLarge,
}

/// Android passes the clipboard between processes in about 1 MB, as UTF-16.
const MAX_CLIPBOARD_BYTES: usize = 256 * 1024;

/// Takes plain text for the standard clipboard. Anything else, clearing it included, is
/// denied. Reads by the host have no callback, so they are never answered.
extern "C" fn on_clipboard_write(
    _terminal: GhosttyTerminal,
    userdata: *mut c_void,
    write: *const GhosttyClipboardWrite,
) {
    if userdata.is_null() || write.is_null() {
        return;
    }
    let state = unsafe { &mut *(userdata as *mut CallbackState) };
    let write_ref = unsafe { &*write };
    let taken = clipboard_text(write_ref);
    let result = match taken {
        Some(ClipboardText::Text(_)) => GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS,
        _ => GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED,
    };
    if taken.is_some() {
        state.clipboard = taken;
    }
    let reply = GhosttyClipboardWriteReply {
        size: std::mem::size_of::<GhosttyClipboardWriteReply>(),
        result,
        remember: false,
    };
    (write_ref.reply)(write, &reply);
}

fn clipboard_text(write: &GhosttyClipboardWrite) -> Option<ClipboardText> {
    if write.location != GHOSTTY_CLIPBOARD_LOCATION_STANDARD
        || write.contents.is_null()
        || write.contents_len == 0
    {
        return None;
    }
    let bytes_of = |s: &GhosttyString| -> &[u8] {
        if s.ptr.is_null() || s.len == 0 {
            return &[];
        }
        unsafe { std::slice::from_raw_parts(s.ptr, s.len) }
    };
    let contents = unsafe { std::slice::from_raw_parts(write.contents, write.contents_len) };
    let data = contents
        .iter()
        .find(|c| bytes_of(&c.mime).starts_with(b"text/plain"))
        .map(|c| bytes_of(&c.data))?;
    if data.len() > MAX_CLIPBOARD_BYTES {
        return Some(ClipboardText::TooLarge);
    }
    // Control characters could end a bracketed paste early and run the rest of the text when
    // it is pasted into a terminal.
    let text: String = std::str::from_utf8(data)
        .ok()?
        .chars()
        .filter(|c| matches!(c, '\n' | '\t') || !c.is_control())
        .collect();
    (!text.is_empty()).then_some(ClipboardText::Text(text))
}

extern "C" fn on_write_pty(
    _terminal: GhosttyTerminal,
    userdata: *mut c_void,
    data: *const u8,
    len: usize,
) {
    if userdata.is_null() || data.is_null() || len == 0 {
        return;
    }
    let state = unsafe { &mut *(userdata as *mut CallbackState) };
    let slice = unsafe { std::slice::from_raw_parts(data, len) };
    if state.pty_replies.len().saturating_add(slice.len()) <= 64 * 1024 {
        state.pty_replies.extend_from_slice(slice);
    }
}

extern "C" fn on_render_hold(_terminal: GhosttyTerminal, userdata: *mut c_void, held: bool) {
    if userdata.is_null() {
        return;
    }
    let state = unsafe { &mut *(userdata as *mut CallbackState) };
    // Only stamp the start time on a false -> true transition so repeated CSI ?2026h
    // cannot extend the bounded safety timeout indefinitely.
    if held && !state.render_held {
        state.render_hold_since = Some(Instant::now());
    } else if !held {
        state.render_hold_since = None;
    }
    state.render_held = held;
}

extern "C" fn on_title_changed(_terminal: GhosttyTerminal, userdata: *mut c_void) {
    if userdata.is_null() {
        return;
    }
    let state = unsafe { &mut *(userdata as *mut CallbackState) };
    state.title_dirty = true;
    state.meta_dirty = true;
}

fn ghostty_string_to_owned(s: GhosttyString) -> String {
    if s.ptr.is_null() || s.len == 0 {
        return String::new();
    }
    let slice = unsafe { std::slice::from_raw_parts(s.ptr, s.len) };
    String::from_utf8_lossy(slice).into_owned()
}

extern "C" fn on_program_status(
    _terminal: GhosttyTerminal,
    userdata: *mut c_void,
    report: *const GhosttyTerminalProgramStatus,
) {
    if userdata.is_null() || report.is_null() {
        return;
    }
    let state = unsafe { &mut *(userdata as *mut CallbackState) };
    let rep = unsafe { &*report };
    // Track root record (empty id) for the compact M0 1-line status strip.
    if rep.id.len != 0 {
        return;
    }
    state.meta_dirty = true;
    if rep.state == GHOSTTY_PROGRAM_STATUS_STATE_CLEAR {
        state.program_status = None;
        return;
    }
    let state_str = match rep.state {
        GHOSTTY_PROGRAM_STATUS_STATE_IDLE => "idle",
        GHOSTTY_PROGRAM_STATUS_STATE_WORKING => "working",
        GHOSTTY_PROGRAM_STATUS_STATE_DONE => "done",
        GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED => "blocked",
        GHOSTTY_PROGRAM_STATUS_STATE_ERROR => "error",
        _ => "unknown",
    };
    let kind_str = match rep.kind {
        GHOSTTY_PROGRAM_STATUS_KIND_PERMISSION => "permission",
        GHOSTTY_PROGRAM_STATUS_KIND_QUESTION => "question",
        GHOSTTY_PROGRAM_STATUS_KIND_AUTH => "auth",
        _ => "",
    };
    state.program_status = Some(ProgramStatusSnapshot {
        state: state_str.to_string(),
        kind: kind_str.to_string(),
        message: ghostty_string_to_owned(rep.message),
        title: ghostty_string_to_owned(rep.title),
    });
}

fn screen_point(x: u16, y: u32) -> GhosttyPoint {
    GhosttyPoint {
        tag: GHOSTTY_POINT_TAG_SCREEN,
        value: GhosttyPointValue { coordinate: GhosttyPointCoordinate { x, y } },
    }
}

fn format_selection(
    formatter: GhosttyFormatter,
    selection: &GhosttySelection,
) -> Result<String, String> {
    let failed = |rc: GhosttyResult| Err(format!("Could not read the selected text ({rc})"));
    let yes = true;
    let options = [
        (GHOSTTY_FORMATTER_OPT_UNWRAP, (&yes as *const bool).cast()),
        (GHOSTTY_FORMATTER_OPT_TRIM, (&yes as *const bool).cast()),
        (GHOSTTY_FORMATTER_OPT_SELECTION, (selection as *const GhosttySelection).cast()),
    ];
    for (option, value) in options {
        let rc = unsafe { ghostty_formatter_set(formatter, option, value) };
        if rc != GHOSTTY_SUCCESS {
            return failed(rc);
        }
    }
    let mut len: usize = 0;
    // Asks for the size only. Success here means there is no text.
    let rc = unsafe { ghostty_formatter_format_buf(formatter, ptr::null_mut(), 0, &mut len) };
    if rc == GHOSTTY_SUCCESS {
        return Ok(String::new());
    }
    if rc != GHOSTTY_OUT_OF_SPACE {
        return failed(rc);
    }
    if len > MAX_CLIPBOARD_BYTES {
        return Err(format!(
            "The selection is too long to copy (the limit is {} KB)",
            MAX_CLIPBOARD_BYTES / 1024
        ));
    }
    let mut buf = vec![0u8; len];
    let rc = unsafe { ghostty_formatter_format_buf(formatter, buf.as_mut_ptr(), len, &mut len) };
    if rc != GHOSTTY_SUCCESS {
        return failed(rc);
    }
    buf.truncate(len);
    String::from_utf8(buf).map_err(|_| "Could not read the selected text".into())
}

#[inline]
fn rgb_to_argb(c: GhosttyColorRgb) -> u32 {
    0xFF00_0000 | ((c.r as u32) << 16) | ((c.g as u32) << 8) | (c.b as u32)
}

pub struct VtEngine {
    terminal: GhosttyTerminal,
    render_state: GhosttyRenderState,
    row_iter: GhosttyRenderStateRowIterator,
    row_cells: GhosttyRenderStateRowCells,
    // Raw pointer from Box::into_raw avoids Rust Stacked Borrows aliasing UB with
    // the raw `userdata` pointer stored inside Ghostty. Reclaimed in Drop.
    cb_state: *mut CallbackState,
    cols: u16,
    rows: u16,
    cached_title: String,
    last_modes: (bool, bool, bool),
    last_cursor: Option<CursorSnapshot>,
    utf8_buf: Vec<u8>,
    /// Sub-tick remainder of finger-drag lines while the TUI owns mouse wheel input.
    wheel_accum: i32,
    /// Follows one main-screen row between calls of `sync_history`, to see how many rows
    /// were thrown away above it.
    tracked_row: GhosttyTrackedGridRef,
    tracked_y: u32,
    /// The number of the oldest row still kept.
    first_row: u32,
    history_epoch: u32,
    numbered_cols: u16,
    numbered_alt: bool,
    last_history: (u32, u32),
}

/// Drag lines per wheel event sent to a TUI that owns the mouse. Claude Code 2.1.341 scrolls
/// one line per wheel event (measured; faster only when events arrive under ~30 ms apart and
/// its `wheelScrollAccelerationEnabled` is on), so 1 keeps the text under the finger. At 3 the
/// text moved a third as far as the finger.
const LINES_PER_WHEEL_TICK: i32 = 1;

// SAFETY: VtEngine owns all Ghostty handles and cb_state exclusively and never shares them across threads.
unsafe impl Send for VtEngine {}

impl VtEngine {
    pub fn new(cols: u16, rows: u16) -> Result<Self, String> {
        let cols = cols.max(1);
        let rows = rows.max(1);

        let mut terminal: GhosttyTerminal = ptr::null_mut();
        let rc = unsafe { ghostty_terminal_new(ptr::null(), &mut terminal, cols, rows) };
        if rc != GHOSTTY_SUCCESS || terminal.is_null() {
            return Err(format!("ghostty_terminal_new failed ({rc})"));
        }

        let mut render_state: GhosttyRenderState = ptr::null_mut();
        let rc = unsafe { ghostty_render_state_new(ptr::null(), &mut render_state) };
        if rc != GHOSTTY_SUCCESS || render_state.is_null() {
            unsafe { ghostty_terminal_free(terminal) };
            return Err(format!("ghostty_render_state_new failed ({rc})"));
        }

        let mut row_iter: GhosttyRenderStateRowIterator = ptr::null_mut();
        let rc = unsafe { ghostty_render_state_row_iterator_new(ptr::null(), &mut row_iter) };
        if rc != GHOSTTY_SUCCESS || row_iter.is_null() {
            unsafe {
                ghostty_render_state_free(render_state);
                ghostty_terminal_free(terminal);
            }
            return Err(format!("ghostty_render_state_row_iterator_new failed ({rc})"));
        }

        let mut row_cells: GhosttyRenderStateRowCells = ptr::null_mut();
        let rc = unsafe { ghostty_render_state_row_cells_new(ptr::null(), &mut row_cells) };
        if rc != GHOSTTY_SUCCESS || row_cells.is_null() {
            unsafe {
                ghostty_render_state_row_iterator_free(row_iter);
                ghostty_render_state_free(render_state);
                ghostty_terminal_free(terminal);
            }
            return Err(format!("ghostty_render_state_row_cells_new failed ({rc})"));
        }

        let cb_state = Box::into_raw(Box::new(CallbackState {
            pty_replies: Vec::new(),
            render_held: false,
            render_hold_since: None,
            title_dirty: false,
            meta_dirty: false,
            program_status: None,
            clipboard: None,
        }));

        let default_bg = GhosttyColorRgb { r: 12, g: 14, b: 18 };
        let default_fg = GhosttyColorRgb {
            r: 230,
            g: 234,
            b: 240,
        };
        let scrollback_bytes: usize = 2 * 1024 * 1024;

        unsafe {
            let checks = [
                ("USERDATA", ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, cb_state.cast())),
                ("WRITE_PTY", ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, on_write_pty as *const c_void)),
                ("RENDER_HOLD", ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, on_render_hold as *const c_void)),
                ("TITLE_CHANGED", ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, on_title_changed as *const c_void)),
                ("PROGRAM_STATUS", ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, on_program_status as *const c_void)),
                ("CLIPBOARD_WRITE", ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, on_clipboard_write as *const c_void)),
            ];
            for (name, rc) in checks {
                if rc != GHOSTTY_SUCCESS {
                    ghostty_render_state_row_cells_free(row_cells);
                    ghostty_render_state_row_iterator_free(row_iter);
                    ghostty_render_state_free(render_state);
                    ghostty_terminal_free(terminal);
                    drop(Box::from_raw(cb_state));
                    return Err(format!("ghostty_terminal_set({name}) failed: {rc}"));
                }
            }
            let _ = ghostty_terminal_set(
                terminal,
                GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND,
                (&default_bg as *const GhosttyColorRgb).cast(),
            );
            let _ = ghostty_terminal_set(
                terminal,
                GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND,
                (&default_fg as *const GhosttyColorRgb).cast(),
            );
            let _ = ghostty_terminal_set(
                terminal,
                GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                (&scrollback_bytes as *const usize).cast(),
            );
        }

        Ok(Self {
            terminal,
            render_state,
            row_iter,
            row_cells,
            cb_state,
            cols,
            rows,
            cached_title: String::new(),
            last_modes: (false, false, false),
            last_cursor: None,
            utf8_buf: vec![0u8; 64],
            wheel_accum: 0,
            tracked_row: ptr::null_mut(),
            tracked_y: 0,
            first_row: 0,
            history_epoch: 0,
            numbered_cols: 0,
            numbered_alt: false,
            last_history: (0, 0),
        })
    }

    pub fn write_bytes(&mut self, data: &[u8]) {
        if data.is_empty() {
            return;
        }
        unsafe {
            ghostty_terminal_vt_write(self.terminal, data.as_ptr(), data.len());
        }
        let title_dirty = unsafe {
            let st = &mut *self.cb_state;
            let d = st.title_dirty;
            st.title_dirty = false;
            d
        };
        if title_dirty {
            let mut title = GhosttyString {
                ptr: ptr::null(),
                len: 0,
            };
            let rc = unsafe {
                ghostty_terminal_get(
                    self.terminal,
                    GHOSTTY_TERMINAL_DATA_TITLE,
                    (&mut title as *mut GhosttyString).cast(),
                )
            };
            if rc == GHOSTTY_SUCCESS {
                self.cached_title = ghostty_string_to_owned(title);
            }
        }
    }

    pub fn size(&self) -> (u16, u16) {
        (self.cols, self.rows)
    }

    pub fn resize(
        &mut self,
        cols: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
    ) -> Result<(), String> {
        let rc = unsafe {
            ghostty_terminal_resize(
                self.terminal,
                cols.max(1),
                rows.max(1),
                cell_width_px.max(1),
                cell_height_px.max(1),
            )
        };
        if rc != GHOSTTY_SUCCESS {
            return Err(format!("ghostty_terminal_resize failed ({rc})"));
        }
        self.cols = cols.max(1);
        self.rows = rows.max(1);
        self.sync_history();
        Ok(())
    }

    /// Brings the row numbers up to date with the terminal and returns the view's place in
    /// it: the row at `offset` has the number `first_row + offset`.
    fn sync_history(&mut self) -> GhosttyTerminalScrollbar {
        let mut bar = GhosttyTerminalScrollbar::default();
        let mut cols: u16 = 0;
        let mut at = GhosttyPointCoordinate { x: 0, y: 0 };
        let alt = self.is_alt_screen();
        let followed = unsafe {
            let _ = ghostty_terminal_get(
                self.terminal,
                GHOSTTY_TERMINAL_DATA_SCROLLBAR,
                (&mut bar as *mut GhosttyTerminalScrollbar).cast(),
            );
            let _ = ghostty_terminal_get(
                self.terminal,
                GHOSTTY_TERMINAL_DATA_COLS,
                (&mut cols as *mut u16).cast(),
            );
            // Fails when the row was thrown away, erased or reset.
            ghostty_tracked_grid_ref_point(self.tracked_row, GHOSTTY_POINT_TAG_SCREEN, &mut at)
                == GHOSTTY_SUCCESS
        };
        let same_screen = cols == self.numbered_cols && alt == self.numbered_alt;
        if same_screen && alt {
            // No history here: the rows keep the numbers they have.
        } else if same_screen && followed {
            self.first_row = self.first_row.wrapping_add(self.tracked_y.saturating_sub(at.y));
        } else {
            self.first_row = 0;
            self.history_epoch = NEXT_HISTORY_EPOCH.fetch_add(1, Ordering::Relaxed);
        }
        self.numbered_cols = cols;
        self.numbered_alt = alt;
        if !alt {
            self.tracked_y = at.y;
            // The newest row of the history: the last one there to be thrown away, and unlike
            // a row of the live screen no scroll region can move it.
            let y = bar.total.saturating_sub(bar.len).saturating_sub(1) as u32;
            let point = screen_point(0, y);
            let rc = unsafe {
                if self.tracked_row.is_null() {
                    ghostty_terminal_grid_ref_track(self.terminal, point, &mut self.tracked_row)
                } else {
                    ghostty_tracked_grid_ref_set(self.tracked_row, self.terminal, point)
                }
            };
            if rc == GHOSTTY_SUCCESS {
                self.tracked_y = y;
            }
        }
        bar
    }

    /// The text from one cell to another, both included, with the rows given by number (see
    /// [`TerminalSnapshot::history_top`]). Lines the terminal wrapped are joined. Never
    /// answers with other or less text than asked for: that is an error.
    pub fn selection_text(
        &mut self,
        epoch: u32,
        start: (u32, u16),
        end: (u32, u16),
    ) -> Result<String, String> {
        const GONE: &str = "The selected text is no longer in the history";
        self.sync_history();
        if epoch != self.history_epoch || self.numbered_alt {
            return Err(GONE.into());
        }
        let cell = |(row, col): (u32, u16)| {
            let mut grid_ref = GhosttyGridRef { node: ptr::null_mut(), x: 0, y: 0 };
            let y = row.checked_sub(self.first_row).ok_or(GONE)?;
            let rc = unsafe {
                ghostty_terminal_grid_ref(self.terminal, screen_point(col, y), &mut grid_ref)
            };
            if rc == GHOSTTY_SUCCESS { Ok(grid_ref) } else { Err(GONE) }
        };
        let selection = GhosttySelection { start: cell(start)?, end: cell(end)?, rectangle: false };

        let mut formatter: GhosttyFormatter = ptr::null_mut();
        let rc = unsafe { ghostty_formatter_terminal_new(ptr::null(), &mut formatter, self.terminal) };
        if rc != GHOSTTY_SUCCESS {
            return Err(format!("Could not read the selected text ({rc})"));
        }
        let text = format_selection(formatter, &selection);
        unsafe { ghostty_formatter_free(formatter) };
        text
    }

    /// Encodes remote scroll input when the running TUI (e.g. Claude Code, tmux, vim, less)
    /// owns its own viewport via mouse tracking (`?1000h`/`?1002h`/`?1003h` + `?1006h`)
    /// or the alternate screen buffer (`?1049h`). Returns `None` on normal primary-screen
    /// shells so the caller scrolls local libghostty-vt scrollback instead.
    ///
    /// Under mouse tracking, drag lines accumulate until a full wheel tick
    /// (`LINES_PER_WHEEL_TICK`) is reached; a sub-tick drag returns `Some(vec![])` so the
    /// caller neither sends bytes nor falls through to local scrollback.
    pub fn encode_scroll_bytes(&mut self, delta_lines: i32) -> Option<Vec<u8>> {
        if delta_lines == 0 {
            return None;
        }
        let mouse_tracking = self.query_mode(GHOSTTY_MODE_MOUSE_EVENT_NORMAL)
            || self.query_mode(GHOSTTY_MODE_MOUSE_EVENT_BUTTON)
            || self.query_mode(GHOSTTY_MODE_MOUSE_EVENT_ANY);

        let scroll_up = delta_lines < 0;

        if mouse_tracking {
            if self.wheel_accum != 0 && self.wheel_accum.signum() != delta_lines.signum() {
                self.wheel_accum = 0;
            }
            self.wheel_accum += delta_lines;
            let ticks = self.wheel_accum / LINES_PER_WHEEL_TICK;
            self.wheel_accum -= ticks * LINES_PER_WHEEL_TICK;
            if ticks == 0 {
                return Some(Vec::new());
            }
            let count = ticks.unsigned_abs().clamp(1, 20) as usize;
            let cx = (self.cols / 2).max(1);
            let cy = (self.rows / 2).max(1);
            let btn: u8 = if scroll_up { 64 } else { 65 };
            let mut out = Vec::with_capacity(count * 14);
            if self.query_mode(GHOSTTY_MODE_MOUSE_FORMAT_SGR) {
                let seq = format!("\x1b[<{btn};{cx};{cy}M");
                for _ in 0..count {
                    out.extend_from_slice(seq.as_bytes());
                }
            } else {
                let x_enc = (32u16 + cx.min(223)) as u8;
                let y_enc = (32u16 + cy.min(223)) as u8;
                let seq = [0x1b, b'[', b'M', 32 + btn, x_enc, y_enc];
                for _ in 0..count {
                    out.extend_from_slice(&seq);
                }
            }
            return Some(out);
        }

        self.wheel_accum = 0;

        if self.is_alt_screen() {
            let count = delta_lines.unsigned_abs().clamp(1, 10) as usize;
            let app_cursor = self.query_mode(GHOSTTY_MODE_CURSOR_KEYS);
            let key: &[u8] = match (scroll_up, app_cursor) {
                (true, true) => b"\x1bOA",
                (true, false) => b"\x1b[A",
                (false, true) => b"\x1bOB",
                (false, false) => b"\x1b[B",
            };
            let mut out = Vec::with_capacity(count * 3);
            for _ in 0..count {
                out.extend_from_slice(key);
            }
            return Some(out);
        }

        None
    }

    pub fn scroll_viewport(&mut self, delta: isize) {
        let behavior = GhosttyTerminalScrollViewport {
            tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
            value: GhosttyTerminalScrollViewportValue { delta },
        };
        unsafe {
            let _ = ghostty_terminal_scroll_viewport(self.terminal, behavior);
        }
    }

    /// Scrolls the local history only. Returns false, having done nothing, where scrolling is
    /// the program's business: on the alternate screen and while it tracks the mouse.
    pub fn scroll_history(&mut self, delta: isize) -> bool {
        let mut mouse_tracking = false;
        unsafe {
            let _ = ghostty_terminal_get(
                self.terminal,
                GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING,
                (&mut mouse_tracking as *mut bool).cast(),
            );
        }
        if mouse_tracking || self.is_alt_screen() {
            return false;
        }
        self.scroll_viewport(delta);
        true
    }

    pub fn scroll_to_bottom(&mut self) {
        let behavior = GhosttyTerminalScrollViewport {
            tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM,
            value: GhosttyTerminalScrollViewportValue { delta: 0 },
        };
        unsafe {
            let _ = ghostty_terminal_scroll_viewport(self.terminal, behavior);
        }
    }

    pub fn drain_pty_replies(&mut self) -> Vec<u8> {
        unsafe { std::mem::take(&mut (*self.cb_state).pty_replies) }
    }

    /// The last clipboard write since the previous call.
    pub fn take_clipboard(&mut self) -> Option<ClipboardText> {
        unsafe { (*self.cb_state).clipboard.take() }
    }

    pub fn clear_pending_replies(&mut self) {
        unsafe {
            (*self.cb_state).pty_replies.clear();
        }
    }

    pub fn is_render_held(&self) -> bool {
        let (held, since) = unsafe { ((*self.cb_state).render_held, (*self.cb_state).render_hold_since) };
        if !held {
            return false;
        }
        match since {
            Some(t) => t.elapsed() < SYNC_HOLD_MAX_DURATION,
            None => false,
        }
    }

    fn query_mode(&self, mode: GhosttyMode) -> bool {
        let mut cfg = GhosttyTerminalModeConfig { mode, value: false };
        let rc = unsafe {
            ghostty_terminal_get(
                self.terminal,
                GHOSTTY_TERMINAL_DATA_MODE,
                (&mut cfg as *mut GhosttyTerminalModeConfig).cast(),
            )
        };
        rc == GHOSTTY_SUCCESS && cfg.value
    }

    /// The OSC 8 hyperlink URI of the viewport cell at (`col`, `row`), if it has one.
    /// Addresses longer than the buffer are dropped; real links are far shorter.
    fn hyperlink_uri_at(&self, col: u16, row: u16) -> Option<String> {
        let point = GhosttyPoint {
            tag: GHOSTTY_POINT_TAG_VIEWPORT,
            value: GhosttyPointValue {
                coordinate: GhosttyPointCoordinate { x: col, y: u32::from(row) },
            },
        };
        let mut grid_ref = GhosttyGridRef { node: ptr::null_mut(), x: 0, y: 0 };
        let mut buf = [0u8; 4096];
        let mut written: usize = 0;
        unsafe {
            if ghostty_terminal_grid_ref(self.terminal, point, &mut grid_ref) != GHOSTTY_SUCCESS {
                return None;
            }
            if ghostty_grid_ref_hyperlink_uri(&grid_ref, buf.as_mut_ptr(), buf.len(), &mut written)
                != GHOSTTY_SUCCESS
                || written == 0
                || written > buf.len()
            {
                return None;
            }
        }
        std::str::from_utf8(&buf[..written]).ok().map(str::to_owned)
    }

    pub fn is_alt_screen(&self) -> bool {
        let mut screen: i32 = 0;
        let rc = unsafe {
            ghostty_terminal_get(
                self.terminal,
                GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN,
                (&mut screen as *mut i32).cast(),
            )
        };
        rc == GHOSTTY_SUCCESS && screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    /// Extracts trimmed visible screen lines from a snapshot for the Chat/Activity view.
    pub fn snapshot_visible_lines(snap: &TerminalSnapshot) -> Vec<String> {
        let mut lines = Vec::with_capacity(snap.dirty_rows.len());
        for row in &snap.dirty_rows {
            let mut s = String::new();
            let mut col: u16 = 0;
            for run in &row.runs {
                while col < run.start_col {
                    s.push(' ');
                    col += 1;
                }
                s.push_str(&run.text);
                col = run.start_col.saturating_add(run.col_span);
            }
            lines.push(s.trim_end().to_string());
        }
        while lines.last().is_some_and(|l| l.is_empty()) {
            lines.pop();
        }
        lines
    }

    fn read_cell_utf8(&mut self) -> &str {
        let mut buf = GhosttyBuffer {
            ptr: self.utf8_buf.as_mut_ptr(),
            cap: self.utf8_buf.len(),
            len: 0,
        };
        let mut rc = unsafe {
            ghostty_render_state_row_cells_get(
                self.row_cells,
                GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8,
                (&mut buf as *mut GhosttyBuffer).cast(),
            )
        };
        if rc == GHOSTTY_OUT_OF_SPACE && buf.len > self.utf8_buf.len() {
            self.utf8_buf.resize(buf.len, 0);
            buf.ptr = self.utf8_buf.as_mut_ptr();
            buf.cap = self.utf8_buf.len();
            rc = unsafe {
                ghostty_render_state_row_cells_get(
                    self.row_cells,
                    GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8,
                    (&mut buf as *mut GhosttyBuffer).cast(),
                )
            };
        }
        if rc != GHOSTTY_SUCCESS || buf.len == 0 {
            return "";
        }
        std::str::from_utf8(&self.utf8_buf[..buf.len]).unwrap_or(" ")
    }

    /// Produces a compact dirty-row snapshot (or `None` when clean and no metadata changed,
    /// or while held by DEC mode 2026 within the bounded timeout).
    pub fn take_snapshot(&mut self, force_full: bool) -> Result<Option<TerminalSnapshot>, String> {
        if !force_full && self.is_render_held() {
            return Ok(None);
        }

        let rc = unsafe { ghostty_render_state_update(self.render_state, self.terminal) };
        if rc != GHOSTTY_SUCCESS {
            return Err(format!("ghostty_render_state_update failed ({rc})"));
        }

        let alt_screen = self.is_alt_screen();
        let bracketed_paste = self.query_mode(GHOSTTY_MODE_BRACKETED_PASTE);
        let app_cursor_keys = self.query_mode(GHOSTTY_MODE_CURSOR_KEYS);
        let modes = (alt_screen, bracketed_paste, app_cursor_keys);
        let meta_changed = unsafe { (*self.cb_state).meta_dirty } || modes != self.last_modes;

        let mut dirty: i32 = GHOSTTY_RENDER_STATE_DIRTY_FALSE;
        let mut cursor = GhosttyRenderStateCursor::default();
        unsafe {
            ghostty_render_state_get(
                self.render_state,
                GHOSTTY_RENDER_STATE_DATA_DIRTY,
                (&mut dirty as *mut i32).cast(),
            );
            let _ = ghostty_render_state_get(
                self.render_state,
                GHOSTTY_RENDER_STATE_DATA_CURSOR,
                (&mut cursor as *mut GhosttyRenderStateCursor).cast(),
            );
        }

        let cursor_snap = CursorSnapshot {
            x: if cursor.viewport_has_value {
                cursor.viewport_x
            } else {
                0
            },
            y: if cursor.viewport_has_value {
                cursor.viewport_y
            } else {
                0
            },
            visible: cursor.visible && cursor.viewport_has_value,
            style: cursor.visual_style.clamp(0, 3) as u8,
        };
        let cursor_changed = match &self.last_cursor {
            None => true,
            Some(prev) => {
                if !prev.visible && !cursor_snap.visible {
                    false
                } else {
                    prev != &cursor_snap
                }
            }
        };

        let bar = self.sync_history();
        let history = (self.first_row.wrapping_add(bar.offset as u32), self.history_epoch);

        // libghostty-vt leaves GHOSTTY_RENDER_STATE_DATA_DIRTY == FALSE for pure cursor
        // moves/visibility/style changes (e.g. diff-based TUIs emitting CUP/CUF on Space
        // or CUB/BS on Left/Right arrows).
        if !force_full
            && dirty == GHOSTTY_RENDER_STATE_DIRTY_FALSE
            && !meta_changed
            && !cursor_changed
            && history == self.last_history
        {
            return Ok(None);
        }

        let full_redraw = force_full || dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL;

        let mut cols: u16 = 0;
        let mut rows: u16 = 0;
        let mut colors = GhosttyRenderStateColors::default();
        unsafe {
            let rc_cols = ghostty_render_state_get(
                self.render_state,
                GHOSTTY_RENDER_STATE_DATA_COLS,
                (&mut cols as *mut u16).cast(),
            );
            let rc_rows = ghostty_render_state_get(
                self.render_state,
                GHOSTTY_RENDER_STATE_DATA_ROWS,
                (&mut rows as *mut u16).cast(),
            );
            if rc_cols != GHOSTTY_SUCCESS || rc_rows != GHOSTTY_SUCCESS {
                return Err(format!("render_state_get cols/rows failed: {rc_cols}/{rc_rows}"));
            }
            let _ = ghostty_render_state_get(
                self.render_state,
                GHOSTTY_RENDER_STATE_DATA_COLORS,
                (&mut colors as *mut GhosttyRenderStateColors).cast(),
            );
            let rc_iter = ghostty_render_state_get(
                self.render_state,
                GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                (&mut self.row_iter as *mut GhosttyRenderStateRowIterator).cast(),
            );
            if rc_iter != GHOSTTY_SUCCESS {
                return Err(format!("render_state_get row_iterator failed: {rc_iter}"));
            }
        }

        let default_fg_argb = rgb_to_argb(colors.foreground);
        let default_bg_argb = rgb_to_argb(colors.background);

        let mut dirty_rows = Vec::new();
        let mut skipped_row = false;
        let mut y: u16 = 0;

        loop {
            let has_row = if full_redraw {
                unsafe { ghostty_render_state_row_iterator_next(self.row_iter) }
            } else {
                unsafe { ghostty_render_state_row_iterator_next_dirty(self.row_iter, &mut y) }
            };
            if !has_row {
                break;
            }
            let row_y = y;
            if full_redraw {
                y = y.saturating_add(1);
            }

            let rc = unsafe {
                ghostty_render_state_row_get(
                    self.row_iter,
                    GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                    (&mut self.row_cells as *mut GhosttyRenderStateRowCells).cast(),
                )
            };
            if rc != GHOSTTY_SUCCESS {
                skipped_row = true;
                continue;
            }

            let mut runs: Vec<TerminalRun> = Vec::new();
            let mut links: Vec<RowLink> = Vec::new();
            let mut col: u16 = 0;

            while unsafe { ghostty_render_state_row_cells_next(self.row_cells) } {
                let cur_col = col;
                col = col.saturating_add(1);

                let mut raw_cell: GhosttyCell = 0;
                let mut wide: i32 = GHOSTTY_CELL_WIDE_NARROW;
                unsafe {
                    if ghostty_render_state_row_cells_get(
                        self.row_cells,
                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW,
                        (&mut raw_cell as *mut GhosttyCell).cast(),
                    ) == GHOSTTY_SUCCESS
                    {
                        let _ = ghostty_cell_get(
                            raw_cell,
                            GHOSTTY_CELL_DATA_WIDE,
                            (&mut wide as *mut i32).cast(),
                        );
                        let mut has_link = false;
                        let _ = ghostty_cell_get(
                            raw_cell,
                            GHOSTTY_CELL_DATA_HAS_HYPERLINK,
                            (&mut has_link as *mut bool).cast(),
                        );
                        if has_link {
                            if let Some(uri) = self.hyperlink_uri_at(cur_col, row_y) {
                                match links.last_mut() {
                                    Some(last)
                                        if last.end_col.saturating_add(1) == cur_col
                                            && last.uri == uri =>
                                    {
                                        last.end_col = cur_col;
                                    }
                                    _ => links.push(RowLink {
                                        start_col: cur_col,
                                        end_col: cur_col,
                                        uri,
                                    }),
                                }
                            }
                        }
                    }
                }

                if wide == GHOSTTY_CELL_WIDE_SPACER_TAIL {
                    continue;
                }

                let is_wide = wide == GHOSTTY_CELL_WIDE_WIDE;
                let cell_span: u16 = if is_wide { 2 } else { 1 };

                let mut fg_rgb = GhosttyColorRgb::default();
                let fg_rc = unsafe {
                    ghostty_render_state_row_cells_get(
                        self.row_cells,
                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR,
                        (&mut fg_rgb as *mut GhosttyColorRgb).cast(),
                    )
                };
                let mut fg_argb = if fg_rc == GHOSTTY_SUCCESS {
                    rgb_to_argb(fg_rgb)
                } else {
                    default_fg_argb
                };

                let mut bg_rgb = GhosttyColorRgb::default();
                let bg_rc = unsafe {
                    ghostty_render_state_row_cells_get(
                        self.row_cells,
                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR,
                        (&mut bg_rgb as *mut GhosttyColorRgb).cast(),
                    )
                };
                let mut bg_argb = if bg_rc == GHOSTTY_SUCCESS {
                    rgb_to_argb(bg_rgb)
                } else {
                    default_bg_argb
                };

                let mut has_styling = false;
                unsafe {
                    let _ = ghostty_render_state_row_cells_get(
                        self.row_cells,
                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING,
                        (&mut has_styling as *mut bool).cast(),
                    );
                }

                let mut out_flags: u16 = 0;
                let mut invisible = false;
                if has_styling {
                    let mut style = GhosttyStyle::default();
                    let s_rc = unsafe {
                        ghostty_render_state_row_cells_get(
                            self.row_cells,
                            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
                            (&mut style as *mut GhosttyStyle).cast(),
                        )
                    };
                    if s_rc == GHOSTTY_SUCCESS {
                        if style.flags & GHOSTTY_STYLE_FLAG_INVERSE != 0 {
                            std::mem::swap(&mut fg_argb, &mut bg_argb);
                        }
                        if style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE != 0 {
                            invisible = true;
                        }
                        if style.flags & GHOSTTY_STYLE_FLAG_BOLD != 0 {
                            out_flags |= RUN_FLAG_BOLD;
                        }
                        if style.flags & GHOSTTY_STYLE_FLAG_ITALIC != 0 {
                            out_flags |= RUN_FLAG_ITALIC;
                        }
                        if style.flags & GHOSTTY_STYLE_FLAG_FAINT != 0 {
                            out_flags |= RUN_FLAG_FAINT;
                        }
                        if style.flags & GHOSTTY_STYLE_UNDERLINE_MASK != 0 {
                            out_flags |= RUN_FLAG_UNDERLINE;
                        }
                        if style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH != 0 {
                            out_flags |= RUN_FLAG_STRIKETHROUGH;
                        }
                    }
                }

                let text_slice = if invisible || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD {
                    " "
                } else {
                    let s = self.read_cell_utf8();
                    if s.is_empty() { " " } else { s }
                };

                if !is_wide {
                    if let Some(last) = runs.last_mut() {
                        if !last.is_wide
                            && last.start_col + last.col_span == cur_col
                            && last.fg_argb == fg_argb
                            && last.bg_argb == bg_argb
                            && last.flags == out_flags
                        {
                            last.text.push_str(text_slice);
                            last.col_span = last.col_span.saturating_add(1);
                            continue;
                        }
                    }
                }

                runs.push(TerminalRun {
                    start_col: cur_col,
                    col_span: cell_span,
                    text: text_slice.to_string(),
                    fg_argb,
                    bg_argb,
                    flags: out_flags,
                    is_wide,
                });
            }

            while let Some(last) = runs.last() {
                if last.bg_argb == default_bg_argb
                    && last.flags == 0
                    && !last.is_wide
                    && last.text.bytes().all(|b| b == b' ')
                {
                    runs.pop();
                } else {
                    break;
                }
            }

            dirty_rows.push(DirtyRow {
                y: row_y,
                runs,
                links: if links.is_empty() { None } else { Some(links) },
            });
        }

        unsafe {
            if !skipped_row {
                let _ = ghostty_render_state_clean(self.render_state);
            }
            (*self.cb_state).meta_dirty = false;
        }
        self.last_modes = modes;
        self.last_cursor = Some(cursor_snap.clone());
        self.last_history = history;

        let program_status = unsafe { (*self.cb_state).program_status.clone() };

        Ok(Some(TerminalSnapshot {
            full_redraw,
            cols,
            rows,
            default_fg_argb,
            default_bg_argb,
            cursor: cursor_snap,
            dirty_rows,
            title: self.cached_title.clone(),
            program_status,
            alt_screen,
            bracketed_paste,
            app_cursor_keys,
            history_top: history.0,
            history_epoch: history.1,
        }))
    }
}

impl Drop for VtEngine {
    fn drop(&mut self) {
        unsafe {
            ghostty_terminal_set(self.terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, ptr::null());
            ghostty_terminal_set(self.terminal, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, ptr::null());
            ghostty_terminal_set(
                self.terminal,
                GHOSTTY_TERMINAL_OPT_TITLE_CHANGED,
                ptr::null(),
            );
            ghostty_terminal_set(
                self.terminal,
                GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS,
                ptr::null(),
            );
            ghostty_terminal_set(
                self.terminal,
                GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
                ptr::null(),
            );
            ghostty_terminal_set(self.terminal, GHOSTTY_TERMINAL_OPT_USERDATA, ptr::null());
            ghostty_render_state_row_cells_free(self.row_cells);
            ghostty_render_state_row_iterator_free(self.row_iter);
            ghostty_render_state_free(self.render_state);
            ghostty_tracked_grid_ref_free(self.tracked_row);
            ghostty_terminal_free(self.terminal);
            drop(Box::from_raw(self.cb_state));
        }
    }
}

/// Phase 1 smoke check: allocates an 80x24 VT, feeds `"rawtty ok\r\n"`, and returns row 0 text.
pub fn vt_smoke_check() -> Result<String, String> {
    let mut vt = VtEngine::new(80, 24)?;
    vt.write_bytes(b"rawtty ok\r\n");
    let snap = vt
        .take_snapshot(true)?
        .ok_or_else(|| "expected non-empty snapshot".to_string())?;
    let row0 = snap
        .dirty_rows
        .iter()
        .find(|r| r.y == 0)
        .map(|r| {
            r.runs
                .iter()
                .map(|run| run.text.as_str())
                .collect::<String>()
        })
        .unwrap_or_default();
    Ok(row0.trim_end().to_string())
}
