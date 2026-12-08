# herdr-core Framed Wire Protocol (Ground-Truth Spec)

Verified on 2026-12-08 against:
- Local `herdr-core 0.1.20` (`~/.local/bin/herdr-core connect` and `~/.local/bin/herdr-core schema`)
- Upstream Apache-2.0 specification (`herdrdev/herdr-core`, `schema/README.md`)

## 1. Transport & Handshake

- Executed over SSH exec channel: `~/.local/bin/herdr-core connect` (explicit path required because non-interactive SSH does not add `~/.local/bin` to `PATH`).
- Connection starts in **plain mode**: newline-delimited JSON-RPC 2.0 on stdin/stdout.
- Client sends:
  ```json
  {"jsonrpc":"2.0","id":1,"method":"hello","params":{"framed":true,"generation":1}}
  ```
- Core responds with a single plain JSON-RPC line containing:
  - `result.framed: true`
  - `result.generation: 1`
  - `result.features`: e.g. `["framed","attach","events","status","shell","resize_notifications","automatic_input","restart_environment"]`
- Immediately after reading the `hello` reply newline, both directions switch to **framed mode**.

## 2. Binary Frame Layout

Every frame has a 9-byte little-endian header followed by `len` payload bytes:

```text
+------------------+----------+--------------+-------------------+
| channel (u32 LE) | kind (u8)| len (u32 LE) | payload (len B)   |
+------------------+----------+--------------+-------------------+
```

- Maximum payload length: `16 MiB` (`16 * 1024 * 1024`). Reject larger frames immediately.
- Channel `0` carries multiplexed JSON-RPC 2.0 requests, responses, and notifications (`DATA` frames, one JSON message per frame, no trailing newline required).
- Non-zero channels carry `terminal.attach` streams or `events.subscribe` streams.

## 3. Frame Kinds

| `kind` | Name | Direction | Payload |
|---:|---|---|---|
| `0` | `DATA` | Bidirectional | Channel 0: JSON-RPC 2.0 UTF-8 message. Attach channel: raw PTY output (core -> viewer) or user keystrokes (viewer -> core). |
| `1` | `CREDIT` | Viewer -> Core | `u32 LE`: number of `DATA` bytes consumed by the viewer (flow control). |
| `2` | `CLOSE` | Bidirectional | Viewer -> Core: empty payload to detach. Core -> Viewer: empty payload or JSON reason (`{"reason":"exited","exit_code":0,"signal":null}`). |
| `3` | `RESIZE` | Bidirectional | `u16 LE cols`, `u16 LE rows` (4 bytes). |
| `4` | `FOCUS` | Viewer -> Core | 1 byte: `1` (gained focus), `0` (lost focus). |
| `5` | `FACTS` | Viewer -> Core | UTF-8 JSON `Display` object (`fg`, `bg`, `cursor`, `cell`, optional `size`). |
| `6` | `AUTOMATIC_INPUT` | Viewer -> Core | Terminal-generated query responses (DA, DSR, mode 2048, OSC 7501 query reply). Requires both `hello.features` containing `"automatic_input"` AND `terminal.attach` reply `automatic_input: true`; otherwise fall back to `DATA`. |
| `7` | `SIZE_CONTROL` | Core -> Viewer | `u16 LE cols`, `u16 LE rows`, `u8 flags` (bit 0 = this viewer leads). |

## 4. Flow Control & Attach Semantics

- Each attach stream starts with **256 KiB** of `DATA` credit from core to viewer.
- The viewer sends `CREDIT` frames reporting bytes consumed; `rawtty-core` batches credits at >= 32 KiB (or immediately after draining a burst) so the stream never stalls.
- A viewer that falls > 4 MiB behind receives a fresh repaint from core instead of unbounded backlog; a stalled attach stream never blocks channel 0 (`terminal.interrupt` remains responsive).
- `terminal.attach` params: `{"terminal": "<id>", "cols": <u16>, "rows": <u16>, "resumed": <bool>}`.
  - Pass `resumed: true` on reconnect so the client does not disrupt another active desktop viewer until the user types/resizes.
- `terminal.interrupt` params: `{"terminal": "<id>", "timeout": 3.0}`. Runs on channel 0.
- **Safety invariant:** Never auto-replay unsent or in-flight user keystrokes across a disconnect/reconnect boundary.
