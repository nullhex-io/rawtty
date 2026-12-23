//! Minimal C ABI bindings for libghostty-vt 1.0.2.
//! Layouts and enum discriminants match `include/ghostty/vt/*.h` verbatim.

#![allow(dead_code, non_camel_case_types)]

use std::ffi::c_void;

pub type GhosttyResult = i32;
pub const GHOSTTY_SUCCESS: GhosttyResult = 0;
pub const GHOSTTY_OUT_OF_SPACE: GhosttyResult = -3;
pub const GHOSTTY_NO_VALUE: GhosttyResult = -4;

pub type GhosttyTerminal = *mut c_void;
pub type GhosttyTrackedGridRef = *mut c_void;
pub type GhosttyFormatter = *mut c_void;
pub type GhosttyRenderState = *mut c_void;
pub type GhosttyRenderStateRowIterator = *mut c_void;
pub type GhosttyRenderStateRowCells = *mut c_void;
pub type GhosttyCell = u64;
pub type GhosttyMode = u16;

// GhosttyTerminalOption
pub const GHOSTTY_TERMINAL_OPT_USERDATA: i32 = 1;
pub const GHOSTTY_TERMINAL_OPT_WRITE_PTY: i32 = 2;
pub const GHOSTTY_TERMINAL_OPT_TITLE_CHANGED: i32 = 6;
pub const GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND: i32 = 12;
pub const GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND: i32 = 13;
pub const GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE: i32 = 27;
pub const GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES: i32 = 28;
pub const GHOSTTY_TERMINAL_OPT_RENDER_HOLD: i32 = 42;
pub const GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS: i32 = 47;

// GhosttyFormatterOption
pub const GHOSTTY_FORMATTER_OPT_UNWRAP: i32 = 2;
pub const GHOSTTY_FORMATTER_OPT_TRIM: i32 = 3;
pub const GHOSTTY_FORMATTER_OPT_SELECTION: i32 = 4;

// GhosttyTerminalData
pub const GHOSTTY_TERMINAL_DATA_COLS: i32 = 1;
pub const GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN: i32 = 6;
pub const GHOSTTY_TERMINAL_DATA_SCROLLBAR: i32 = 9;
pub const GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING: i32 = 11;
pub const GHOSTTY_TERMINAL_DATA_TITLE: i32 = 12;
pub const GHOSTTY_TERMINAL_DATA_MODE: i32 = 37;

// GhosttyTerminalScreen
pub const GHOSTTY_TERMINAL_SCREEN_ALTERNATE: i32 = 1;

// GhosttyRenderStateDirty
pub const GHOSTTY_RENDER_STATE_DIRTY_FALSE: i32 = 0;
pub const GHOSTTY_RENDER_STATE_DIRTY_PARTIAL: i32 = 1;
pub const GHOSTTY_RENDER_STATE_DIRTY_FULL: i32 = 2;

// GhosttyRenderStateData
pub const GHOSTTY_RENDER_STATE_DATA_COLS: i32 = 1;
pub const GHOSTTY_RENDER_STATE_DATA_ROWS: i32 = 2;
pub const GHOSTTY_RENDER_STATE_DATA_DIRTY: i32 = 3;
pub const GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR: i32 = 4;
pub const GHOSTTY_RENDER_STATE_DATA_CURSOR: i32 = 18;
pub const GHOSTTY_RENDER_STATE_DATA_COLORS: i32 = 19;

// GhosttyRenderStateRowData
pub const GHOSTTY_RENDER_STATE_ROW_DATA_CELLS: i32 = 3;

// GhosttyRenderStateRowCellsData
pub const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW: i32 = 1;
pub const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE: i32 = 2;
pub const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR: i32 = 5;
pub const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR: i32 = 6;
pub const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING: i32 = 8;
pub const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8: i32 = 9;

// GhosttyCellData
pub const GHOSTTY_CELL_DATA_WIDE: i32 = 3;
pub const GHOSTTY_CELL_DATA_HAS_HYPERLINK: i32 = 7;
pub const GHOSTTY_POINT_TAG_VIEWPORT: i32 = 1;
pub const GHOSTTY_POINT_TAG_SCREEN: i32 = 2;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct GhosttyPointCoordinate {
    pub x: u16,
    pub y: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub union GhosttyPointValue {
    pub coordinate: GhosttyPointCoordinate,
    pub _padding: [u64; 2],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct GhosttyPoint {
    pub tag: i32,
    pub value: GhosttyPointValue,
}

#[repr(C)]
pub struct GhosttyGridRef {
    pub node: *mut c_void,
    pub x: u16,
    pub y: u16,
}

/// Layout frozen by libghostty-vt: 40 bytes on 64-bit targets.
#[repr(C)]
pub struct GhosttySelection {
    pub start: GhosttyGridRef,
    pub end: GhosttyGridRef,
    pub rectangle: bool,
}

#[cfg(target_pointer_width = "64")]
const _: () = assert!(std::mem::size_of::<GhosttySelection>() == 40);

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct GhosttyTerminalScrollbar {
    pub total: u64,
    pub offset: u64,
    pub len: u64,
}

// GhosttyCellWide
pub const GHOSTTY_CELL_WIDE_NARROW: i32 = 0;
pub const GHOSTTY_CELL_WIDE_WIDE: i32 = 1;
pub const GHOSTTY_CELL_WIDE_SPACER_TAIL: i32 = 2;
pub const GHOSTTY_CELL_WIDE_SPACER_HEAD: i32 = 3;

// GhosttyStyleFlags
pub const GHOSTTY_STYLE_FLAG_BOLD: u16 = 1 << 0;
pub const GHOSTTY_STYLE_FLAG_ITALIC: u16 = 1 << 1;
pub const GHOSTTY_STYLE_FLAG_FAINT: u16 = 1 << 2;
pub const GHOSTTY_STYLE_FLAG_BLINK: u16 = 1 << 3;
pub const GHOSTTY_STYLE_FLAG_INVERSE: u16 = 1 << 4;
pub const GHOSTTY_STYLE_FLAG_INVISIBLE: u16 = 1 << 5;
pub const GHOSTTY_STYLE_FLAG_STRIKETHROUGH: u16 = 1 << 6;
pub const GHOSTTY_STYLE_FLAG_OVERLINE: u16 = 1 << 7;
pub const GHOSTTY_STYLE_UNDERLINE_MASK: u16 = 0x7 << 8;

// GhosttyTerminalScrollViewportTag
pub const GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP: i32 = 0;
pub const GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM: i32 = 1;
pub const GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA: i32 = 2;

// GhosttyProgramStatusState
pub const GHOSTTY_PROGRAM_STATUS_STATE_IDLE: i32 = 0;
pub const GHOSTTY_PROGRAM_STATUS_STATE_WORKING: i32 = 1;
pub const GHOSTTY_PROGRAM_STATUS_STATE_DONE: i32 = 2;
pub const GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED: i32 = 3;
pub const GHOSTTY_PROGRAM_STATUS_STATE_ERROR: i32 = 4;
pub const GHOSTTY_PROGRAM_STATUS_STATE_CLEAR: i32 = 5;

// GhosttyProgramStatusKind
pub const GHOSTTY_PROGRAM_STATUS_KIND_NONE: i32 = 0;
pub const GHOSTTY_PROGRAM_STATUS_KIND_PERMISSION: i32 = 1;
pub const GHOSTTY_PROGRAM_STATUS_KIND_QUESTION: i32 = 2;
pub const GHOSTTY_PROGRAM_STATUS_KIND_AUTH: i32 = 3;

#[inline]
pub const fn ghostty_mode_new(value: u16, ansi: bool) -> GhosttyMode {
    (value & 0x7FFF) | ((ansi as u16) << 15)
}

pub const GHOSTTY_MODE_CURSOR_KEYS: GhosttyMode = ghostty_mode_new(1, false);
pub const GHOSTTY_MODE_MOUSE_EVENT_NORMAL: GhosttyMode = ghostty_mode_new(1000, false);
pub const GHOSTTY_MODE_MOUSE_EVENT_BUTTON: GhosttyMode = ghostty_mode_new(1002, false);
pub const GHOSTTY_MODE_MOUSE_EVENT_ANY: GhosttyMode = ghostty_mode_new(1003, false);
pub const GHOSTTY_MODE_MOUSE_FORMAT_SGR: GhosttyMode = ghostty_mode_new(1006, false);
pub const GHOSTTY_MODE_BRACKETED_PASTE: GhosttyMode = ghostty_mode_new(2004, false);
pub const GHOSTTY_MODE_SYNCHRONIZED_OUTPUT: GhosttyMode = ghostty_mode_new(2026, false);

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct GhosttyColorRgb {
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct GhosttyString {
    pub ptr: *const u8,
    pub len: usize,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct GhosttyBuffer {
    pub ptr: *mut u8,
    pub cap: usize,
    pub len: usize,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct GhosttyStyleColor {
    pub tag: u8,
    pub value: [u8; 3],
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct GhosttyStyle {
    pub fg_color: GhosttyStyleColor,
    pub bg_color: GhosttyStyleColor,
    pub underline_color: GhosttyStyleColor,
    pub flags: u16,
    pub reserved: u16,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct GhosttyTerminalModeConfig {
    pub mode: GhosttyMode,
    pub value: bool,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct GhosttyRenderStateCursor {
    pub size: usize,
    pub viewport_has_value: bool,
    pub viewport_x: u16,
    pub viewport_y: u16,
    pub wide_tail: bool,
    pub visible: bool,
    pub blinking: bool,
    pub password_input: bool,
    pub visual_style: i32,
}

impl Default for GhosttyRenderStateCursor {
    fn default() -> Self {
        Self {
            size: std::mem::size_of::<Self>(),
            viewport_has_value: false,
            viewport_x: 0,
            viewport_y: 0,
            wide_tail: false,
            visible: true,
            blinking: false,
            password_input: false,
            visual_style: 1,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct GhosttyRenderStateColors {
    pub size: usize,
    pub background: GhosttyColorRgb,
    pub foreground: GhosttyColorRgb,
    pub cursor: GhosttyColorRgb,
    pub cursor_has_value: bool,
    pub palette: [GhosttyColorRgb; 256],
}

impl Default for GhosttyRenderStateColors {
    fn default() -> Self {
        Self {
            size: std::mem::size_of::<Self>(),
            background: GhosttyColorRgb { r: 12, g: 14, b: 18 },
            foreground: GhosttyColorRgb {
                r: 230,
                g: 234,
                b: 240,
            },
            cursor: GhosttyColorRgb {
                r: 230,
                g: 234,
                b: 240,
            },
            cursor_has_value: false,
            palette: [GhosttyColorRgb::default(); 256],
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub union GhosttyTerminalScrollViewportValue {
    pub delta: isize,
    pub row: usize,
    pub _padding: [u64; 2],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct GhosttyTerminalScrollViewport {
    pub tag: i32,
    pub value: GhosttyTerminalScrollViewportValue,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct GhosttyTerminalProgramStatus {
    pub state: i32,
    pub kind: i32,
    pub progress: i8,
    pub id: GhosttyString,
    pub app: GhosttyString,
    pub title: GhosttyString,
    pub message: GhosttyString,
}

pub const GHOSTTY_CLIPBOARD_LOCATION_STANDARD: i32 = 0;
pub const GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS: i32 = 0;
pub const GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED: i32 = 1;

#[repr(C)]
pub struct GhosttyClipboardContent {
    pub mime: GhosttyString,
    pub data: GhosttyString,
}

#[repr(C)]
pub struct GhosttyClipboardWriteReply {
    pub size: usize,
    pub result: i32,
    pub remember: bool,
}

/// Layout frozen by libghostty-vt: 64 bytes on 64-bit targets.
#[repr(C)]
pub struct GhosttyClipboardWrite {
    pub location: i32,
    pub contents: *const GhosttyClipboardContent,
    pub contents_len: usize,
    pub name: GhosttyString,
    pub granted: bool,
    pub can_remember: bool,
    pub ctx: *const c_void,
    pub reply: extern "C" fn(*const GhosttyClipboardWrite, *const GhosttyClipboardWriteReply),
}

#[cfg(target_pointer_width = "64")]
const _: () = assert!(std::mem::size_of::<GhosttyClipboardWrite>() == 64);

pub type GhosttyTerminalClipboardWriteFn = extern "C" fn(
    terminal: GhosttyTerminal,
    userdata: *mut c_void,
    write: *const GhosttyClipboardWrite,
);

pub type GhosttyTerminalWritePtyFn =
    extern "C" fn(terminal: GhosttyTerminal, userdata: *mut c_void, data: *const u8, len: usize);

pub type GhosttyTerminalRenderHoldFn =
    extern "C" fn(terminal: GhosttyTerminal, userdata: *mut c_void, held: bool);

pub type GhosttyTerminalTitleChangedFn =
    extern "C" fn(terminal: GhosttyTerminal, userdata: *mut c_void);

pub type GhosttyTerminalProgramStatusFn = extern "C" fn(
    terminal: GhosttyTerminal,
    userdata: *mut c_void,
    report: *const GhosttyTerminalProgramStatus,
);

extern "C" {
    pub fn ghostty_terminal_grid_ref(
        terminal: GhosttyTerminal,
        point: GhosttyPoint,
        out_ref: *mut GhosttyGridRef,
    ) -> GhosttyResult;
    pub fn ghostty_terminal_grid_ref_track(
        terminal: GhosttyTerminal,
        point: GhosttyPoint,
        out_ref: *mut GhosttyTrackedGridRef,
    ) -> GhosttyResult;
    pub fn ghostty_tracked_grid_ref_free(grid_ref: GhosttyTrackedGridRef);
    pub fn ghostty_tracked_grid_ref_point(
        grid_ref: GhosttyTrackedGridRef,
        tag: i32,
        out_point: *mut GhosttyPointCoordinate,
    ) -> GhosttyResult;
    pub fn ghostty_tracked_grid_ref_set(
        grid_ref: GhosttyTrackedGridRef,
        terminal: GhosttyTerminal,
        point: GhosttyPoint,
    ) -> GhosttyResult;
    pub fn ghostty_formatter_terminal_new(
        allocator: *const c_void,
        formatter: *mut GhosttyFormatter,
        terminal: GhosttyTerminal,
    ) -> GhosttyResult;
    pub fn ghostty_formatter_set(
        formatter: GhosttyFormatter,
        option: i32,
        value: *const c_void,
    ) -> GhosttyResult;
    pub fn ghostty_formatter_format_buf(
        formatter: GhosttyFormatter,
        buf: *mut u8,
        buf_len: usize,
        out_written: *mut usize,
    ) -> GhosttyResult;
    pub fn ghostty_formatter_free(formatter: GhosttyFormatter);
    pub fn ghostty_grid_ref_hyperlink_uri(
        grid_ref: *const GhosttyGridRef,
        buf: *mut u8,
        buf_len: usize,
        out_written: *mut usize,
    ) -> GhosttyResult;
    pub fn ghostty_terminal_new(
        allocator: *const c_void,
        terminal: *mut GhosttyTerminal,
        cols: u16,
        rows: u16,
    ) -> GhosttyResult;
    pub fn ghostty_terminal_free(terminal: GhosttyTerminal);
    pub fn ghostty_terminal_resize(
        terminal: GhosttyTerminal,
        cols: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
    ) -> GhosttyResult;
    pub fn ghostty_terminal_set(
        terminal: GhosttyTerminal,
        option: i32,
        value: *const c_void,
    ) -> GhosttyResult;
    pub fn ghostty_terminal_get(
        terminal: GhosttyTerminal,
        data: i32,
        out: *mut c_void,
    ) -> GhosttyResult;
    pub fn ghostty_terminal_vt_write(terminal: GhosttyTerminal, data: *const u8, len: usize);
    pub fn ghostty_terminal_scroll_viewport(
        terminal: GhosttyTerminal,
        behavior: GhosttyTerminalScrollViewport,
    ) -> GhosttyResult;

    pub fn ghostty_render_state_new(
        allocator: *const c_void,
        state: *mut GhosttyRenderState,
    ) -> GhosttyResult;
    pub fn ghostty_render_state_free(state: GhosttyRenderState);
    pub fn ghostty_render_state_update(
        state: GhosttyRenderState,
        terminal: GhosttyTerminal,
    ) -> GhosttyResult;
    pub fn ghostty_render_state_clean(state: GhosttyRenderState) -> GhosttyResult;
    pub fn ghostty_render_state_get(
        state: GhosttyRenderState,
        data: i32,
        out: *mut c_void,
    ) -> GhosttyResult;

    pub fn ghostty_render_state_row_iterator_new(
        allocator: *const c_void,
        out_iterator: *mut GhosttyRenderStateRowIterator,
    ) -> GhosttyResult;
    pub fn ghostty_render_state_row_iterator_free(iterator: GhosttyRenderStateRowIterator);
    pub fn ghostty_render_state_row_iterator_next(iterator: GhosttyRenderStateRowIterator) -> bool;
    pub fn ghostty_render_state_row_iterator_next_dirty(
        iterator: GhosttyRenderStateRowIterator,
        out_y: *mut u16,
    ) -> bool;
    pub fn ghostty_render_state_row_get(
        iterator: GhosttyRenderStateRowIterator,
        data: i32,
        out: *mut c_void,
    ) -> GhosttyResult;

    pub fn ghostty_render_state_row_cells_new(
        allocator: *const c_void,
        out_cells: *mut GhosttyRenderStateRowCells,
    ) -> GhosttyResult;
    pub fn ghostty_render_state_row_cells_free(cells: GhosttyRenderStateRowCells);
    pub fn ghostty_render_state_row_cells_next(cells: GhosttyRenderStateRowCells) -> bool;
    pub fn ghostty_render_state_row_cells_get(
        cells: GhosttyRenderStateRowCells,
        data: i32,
        out: *mut c_void,
    ) -> GhosttyResult;

    pub fn ghostty_cell_get(cell: GhosttyCell, data: i32, out: *mut c_void) -> GhosttyResult;
}
