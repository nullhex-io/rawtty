//! `herdr-core` framed binary wire codec and reconnect-safe pending input guard.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::sync::atomic::{AtomicU64, Ordering};
use thiserror::Error;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const FRAME_HEADER_LEN: usize = 9;
pub const MAX_FRAME_PAYLOAD: usize = 16 * 1024 * 1024;
pub const INITIAL_ATTACH_CREDIT: u32 = 256 * 1024;
pub const CREDIT_BATCH_THRESHOLD: u32 = 32 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameKind {
    Data = 0,
    Credit = 1,
    Close = 2,
    Resize = 3,
    Focus = 4,
    Facts = 5,
    AutomaticInput = 6,
    SizeControl = 7,
}

impl TryFrom<u8> for FrameKind {
    type Error = ProtocolError;

    fn try_from(v: u8) -> Result<Self, Self::Error> {
        match v {
            0 => Ok(Self::Data),
            1 => Ok(Self::Credit),
            2 => Ok(Self::Close),
            3 => Ok(Self::Resize),
            4 => Ok(Self::Focus),
            5 => Ok(Self::Facts),
            6 => Ok(Self::AutomaticInput),
            7 => Ok(Self::SizeControl),
            other => Err(ProtocolError::UnknownFrameKind(other)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub channel: u32,
    pub kind: FrameKind,
    pub payload: Vec<u8>,
}

#[derive(Debug, Error)]
pub enum ProtocolError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("frame payload {0} exceeds max {MAX_FRAME_PAYLOAD}")]
    FrameTooLarge(usize),
    #[error("unknown frame kind: {0}")]
    UnknownFrameKind(u8),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("RPC error {code}: {message}")]
    Rpc { code: i64, message: String },
    #[error("protocol error: {0}")]
    Protocol(String),
}

impl Frame {
    pub fn data(channel: u32, payload: Vec<u8>) -> Self {
        Self {
            channel,
            kind: FrameKind::Data,
            payload,
        }
    }

    pub fn automatic_input(channel: u32, payload: Vec<u8>) -> Self {
        Self {
            channel,
            kind: FrameKind::AutomaticInput,
            payload,
        }
    }

    pub fn credit(channel: u32, consumed_bytes: u32) -> Self {
        Self {
            channel,
            kind: FrameKind::Credit,
            payload: consumed_bytes.to_le_bytes().to_vec(),
        }
    }

    pub fn resize(channel: u32, cols: u16, rows: u16) -> Self {
        let mut buf = Vec::with_capacity(4);
        buf.extend_from_slice(&cols.to_le_bytes());
        buf.extend_from_slice(&rows.to_le_bytes());
        Self {
            channel,
            kind: FrameKind::Resize,
            payload: buf,
        }
    }

    pub fn focus(channel: u32, focused: bool) -> Self {
        Self {
            channel,
            kind: FrameKind::Focus,
            payload: vec![u8::from(focused)],
        }
    }

    pub fn close(channel: u32) -> Self {
        Self {
            channel,
            kind: FrameKind::Close,
            payload: Vec::new(),
        }
    }

    pub fn encode_into(&self, out: &mut Vec<u8>) -> Result<(), ProtocolError> {
        if self.payload.len() > MAX_FRAME_PAYLOAD {
            return Err(ProtocolError::FrameTooLarge(self.payload.len()));
        }
        out.reserve(FRAME_HEADER_LEN + self.payload.len());
        out.extend_from_slice(&self.channel.to_le_bytes());
        out.push(self.kind as u8);
        out.extend_from_slice(&(self.payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&self.payload);
        Ok(())
    }

    pub fn encode(&self) -> Result<Vec<u8>, ProtocolError> {
        let mut out = Vec::with_capacity(FRAME_HEADER_LEN + self.payload.len());
        self.encode_into(&mut out)?;
        Ok(out)
    }

    pub fn decode_slice(bytes: &[u8]) -> Result<(Self, usize), ProtocolError> {
        if bytes.len() < FRAME_HEADER_LEN {
            return Err(ProtocolError::Protocol("truncated frame header".into()));
        }
        let channel = u32::from_le_bytes(bytes[0..4].try_into().unwrap());
        let kind = FrameKind::try_from(bytes[4])?;
        let len = u32::from_le_bytes(bytes[5..9].try_into().unwrap()) as usize;
        if len > MAX_FRAME_PAYLOAD {
            return Err(ProtocolError::FrameTooLarge(len));
        }
        if bytes.len() < FRAME_HEADER_LEN + len {
            return Err(ProtocolError::Protocol("truncated frame payload".into()));
        }
        Ok((
            Self {
                channel,
                kind,
                payload: bytes[FRAME_HEADER_LEN..FRAME_HEADER_LEN + len].to_vec(),
            },
            FRAME_HEADER_LEN + len,
        ))
    }
}

pub async fn write_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    frame: &Frame,
) -> Result<(), ProtocolError> {
    let encoded = frame.encode()?;
    writer.write_all(&encoded).await?;
    writer.flush().await?;
    Ok(())
}

pub async fn read_frame<R: AsyncRead + Unpin>(reader: &mut R) -> Result<Frame, ProtocolError> {
    let mut hdr = [0u8; FRAME_HEADER_LEN];
    reader.read_exact(&mut hdr).await?;
    let channel = u32::from_le_bytes(hdr[0..4].try_into().unwrap());
    let kind = FrameKind::try_from(hdr[4])?;
    let len = u32::from_le_bytes(hdr[5..9].try_into().unwrap()) as usize;
    if len > MAX_FRAME_PAYLOAD {
        return Err(ProtocolError::FrameTooLarge(len));
    }
    let mut payload = vec![0u8; len];
    if len > 0 {
        reader.read_exact(&mut payload).await?;
    }
    Ok(Frame {
        channel,
        kind,
        payload,
    })
}

/// Perform the initial plain-mode JSON-RPC `hello` handshake requesting framed mode.
pub async fn handshake_framed<R, W>(
    reader: &mut R,
    writer: &mut W,
) -> Result<HelloResult, ProtocolError>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let req = serde_json::json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "hello",
        "params": {
            "framed": true,
            "generation": 1
        }
    });
    let mut line = serde_json::to_vec(&req)?;
    line.push(b'\n');
    writer.write_all(&line).await?;
    writer.flush().await?;

    // Read a single newline-delimited JSON-RPC reply without buffering past the newline,
    // because binary frames begin on the very next byte!
    let mut reply_buf = Vec::with_capacity(512);
    let mut byte = [0u8; 1];
    loop {
        reader.read_exact(&mut byte).await?;
        if byte[0] == b'\n' {
            break;
        }
        reply_buf.push(byte[0]);
        if reply_buf.len() > 256 * 1024 {
            return Err(ProtocolError::Protocol("hello reply exceeded 256 KiB".into()));
        }
    }

    let resp: JsonRpcResponse = serde_json::from_slice(&reply_buf)?;
    let result_val = resp.into_result()?;
    let hello: HelloResult = serde_json::from_value(result_val)?;
    if !hello.framed {
        return Err(ProtocolError::Protocol(
            "herdr-core did not enable framed mode".into(),
        ));
    }
    Ok(hello)
}

#[derive(Debug, Serialize)]
pub struct JsonRpcRequest {
    pub jsonrpc: &'static str,
    pub id: u64,
    pub method: String,
    pub params: Value,
}

impl JsonRpcRequest {
    pub fn new(id: u64, method: impl Into<String>, params: Value) -> Self {
        Self {
            jsonrpc: "2.0",
            id,
            method: method.into(),
            params,
        }
    }
}

#[derive(Debug, Deserialize)]
pub struct JsonRpcErrorObj {
    pub code: i64,
    pub message: String,
}

#[derive(Debug, Deserialize)]
pub struct JsonRpcResponse {
    pub id: Option<u64>,
    pub result: Option<Value>,
    pub error: Option<JsonRpcErrorObj>,
}

impl JsonRpcResponse {
    pub fn into_result(self) -> Result<Value, ProtocolError> {
        if let Some(err) = self.error {
            return Err(ProtocolError::Rpc {
                code: err.code,
                message: err.message,
            });
        }
        self.result
            .ok_or_else(|| ProtocolError::Protocol("missing JSON-RPC result".into()))
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct HelloResult {
    pub framed: bool,
    pub generation: u32,
    #[serde(default)]
    pub features: Vec<String>,
    #[serde(default)]
    pub version: String,
}

impl HelloResult {
    pub fn supports_automatic_input(&self) -> bool {
        self.features.iter().any(|f| f == "automatic_input")
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct TerminalStatusWire {
    pub state: Option<String>,
    pub kind: Option<String>,
    pub message: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TerminalRecordWire {
    pub address: String,
    pub name: Option<String>,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub cwd: String,
    pub state: String,
    pub cols: u16,
    pub rows: u16,
    pub status: Option<TerminalStatusWire>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ListResultWire {
    pub terminals: Vec<TerminalRecordWire>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AttachResultWire {
    pub channel: u32,
    #[serde(default)]
    pub automatic_input: bool,
    #[serde(default)]
    pub resize_notifications: bool,
    pub terminal: TerminalRecordWire,
}

/// Hard safety invariant: atomic connection-epoch gate shared between `send_input`
/// and the session loop so keystrokes typed during connect/reconnect or belonging
/// to a prior connection epoch are discarded immediately and NEVER replayed.
#[derive(Debug, Default)]
pub struct InputEpochGate {
    /// `0` means disconnected/connecting; nonzero values identify an active attach epoch.
    active_epoch: AtomicU64,
    next_epoch: AtomicU64,
}

impl InputEpochGate {
    pub fn new() -> Self {
        Self {
            active_epoch: AtomicU64::new(0),
            next_epoch: AtomicU64::new(1),
        }
    }

    pub fn on_connected(&self) -> u64 {
        let ep = self.next_epoch.fetch_add(1, Ordering::AcqRel);
        let ep = if ep == 0 {
            self.next_epoch.fetch_add(1, Ordering::AcqRel)
        } else {
            ep
        };
        self.active_epoch.store(ep, Ordering::Release);
        ep
    }

    pub fn on_disconnected(&self) {
        self.active_epoch.store(0, Ordering::Release);
    }

    /// Returns `Some(epoch)` only while attached; returns `None` while offline/reconnecting.
    pub fn stamp_for_send(&self) -> Option<u64> {
        let ep = self.active_epoch.load(Ordering::Acquire);
        if ep == 0 { None } else { Some(ep) }
    }

    /// Returns true only if `epoch` matches the currently active attach epoch.
    pub fn is_current(&self, epoch: u64) -> bool {
        epoch != 0 && self.active_epoch.load(Ordering::Acquire) == epoch
    }
}
