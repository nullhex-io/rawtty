pub mod api;
#[allow(clippy::all, dead_code, unused_imports, unused_variables)]
mod frb_generated;
pub mod host;
pub mod protocol;
pub mod session;
pub mod ssh;
mod tunnel;
pub mod vt;
mod vt_ffi;

#[cfg(test)]
mod tests {
    use crate::protocol::{
        handshake_framed, read_frame, write_frame, Frame, FrameKind, InputEpochGate,
    };
    use crate::ssh::HostConfig;
    use crate::vt::{ClipboardText, VtEngine};

    #[test]
    fn vt_smoke_check_returns_rawtty_ok() {
        let out = crate::vt::vt_smoke_check().expect("vt_smoke_check");
        assert_eq!(out, "rawtty ok");
    }

    #[test]
    fn vt_snapshot_carries_osc8_hyperlinks() {
        let mut vt = VtEngine::new(40, 4).expect("VtEngine::new");
        vt.write_bytes(b"go \x1b]8;;https://example.com/x\x1b\\docs\x1b]8;;\x1b\\ now\r\nplain");
        let snap = vt.take_snapshot(true).unwrap().expect("snapshot");
        let row0 = snap.dirty_rows.iter().find(|r| r.y == 0).expect("row 0");
        assert_eq!(
            row0.links,
            Some(vec![crate::vt::RowLink {
                start_col: 3,
                end_col: 6,
                uri: "https://example.com/x".to_string(),
            }])
        );
        let row1 = snap.dirty_rows.iter().find(|r| r.y == 1).expect("row 1");
        assert_eq!(row1.links, None);
    }

    #[test]
    fn vt_mode_2026_and_metadata_only_updates() {
        let mut vt = VtEngine::new(80, 24).expect("VtEngine::new");
        let _ = vt.take_snapshot(true).unwrap();

        // Begin DEC mode 2026 synchronized update: CSI ? 2026 h
        vt.write_bytes(b"\x1b[?2026hHello Sync\r\n");
        assert!(vt.is_render_held());
        assert!(vt.take_snapshot(false).unwrap().is_none());

        // End DEC mode 2026 synchronized update: CSI ? 2026 l
        vt.write_bytes(b"Second Line\x1b[?2026l");
        assert!(!vt.is_render_held());

        let snap = vt
            .take_snapshot(false)
            .unwrap()
            .expect("snapshot emitted after mode 2026 release");
        assert!(snap.dirty_rows.iter().any(|r| r
            .runs
            .iter()
            .map(|run| run.text.as_str())
            .collect::<String>()
            .contains("Hello Sync")));

        // Metadata-only update (bracketed paste mode 2004 with zero row changes) must still emit.
        vt.write_bytes(b"\x1b[?2004h");
        let meta_snap = vt
            .take_snapshot(false)
            .unwrap()
            .expect("mode-only update must emit snapshot");
        assert!(meta_snap.bracketed_paste);
    }

    #[test]
    fn framed_codec_round_trip_and_ipv6_route_normalization() {
        let frames = vec![
            Frame::data(0, br#"{"jsonrpc":"2.0","id":1}"#.to_vec()),
            Frame::data(7, b"ls -la\r".to_vec()),
            Frame::credit(7, 65536),
            Frame::resize(7, 132, 42),
            Frame::focus(7, true),
            Frame::automatic_input(7, b"\x1b[?62;22c".to_vec()),
            Frame::close(7),
        ];

        for f in frames {
            let encoded = f.encode().expect("encode frame");
            let (decoded, consumed) = Frame::decode_slice(&encoded).expect("decode frame");
            assert_eq!(consumed, encoded.len());
            assert_eq!(decoded, f);
        }

        let r = Frame::resize(3, 132, 42);
        assert_eq!(r.kind, FrameKind::Resize);
        assert_eq!(r.payload, vec![132, 0, 42, 0]);

        let cfg = HostConfig {
            routes: vec![
                "192.168.1.5".into(),
                "fd7a:115c:a1e0::5".into(),
                "[fd7a:115c:a1e0::5]:2222".into(),
                "[fd7a:115c:a1e0::5]".into(),
            ],
            username: "u".into(),
            private_key_pem: String::new(),
            passphrase: None,
            expected_host_key_sha256: None,
            remote_command: String::new(),
        };
        assert_eq!(
            cfg.normalized_routes(),
            vec![
                "192.168.1.5:22",
                "[fd7a:115c:a1e0::5]:22",
                "[fd7a:115c:a1e0::5]:2222",
                "[fd7a:115c:a1e0::5]:22"
            ]
        );
    }

    #[test]
    fn input_epoch_gate_discards_blackout_and_prior_epoch_keystrokes() {
        let gate = InputEpochGate::new();

        // Typing while initially disconnected is dropped before enqueueing.
        assert_eq!(gate.stamp_for_send(), None);

        // Epoch 1 active -> keystroke gets stamped epoch 1.
        let ep1 = gate.on_connected();
        assert_eq!(gate.stamp_for_send(), Some(ep1));
        assert!(gate.is_current(ep1));

        // Disconnect clears gate -> blackout typing dropped & ep1 invalidated.
        gate.on_disconnected();
        assert_eq!(gate.stamp_for_send(), None);
        assert!(!gate.is_current(ep1));

        // Reconnect opens epoch 2 -> stale ep1 command is rejected, ep2 accepted.
        let ep2 = gate.on_connected();
        assert_ne!(ep1, ep2);
        assert!(!gate.is_current(ep1));
        assert!(gate.is_current(ep2));
    }

    #[test]
    fn attach_input_gate_blocks_cross_terminal_and_unready_input() {
        use crate::protocol::AttachInputGate;
        let gate = AttachInputGate::new();
        assert_eq!(gate.validate("t1", 1), None);

        let ep1 = gate.on_connection_open();
        let (b_ep, g1) = gate.begin_attach("t1".into());
        assert_eq!(b_ep, ep1);
        // Gate stays closed until attach ack + first paint!
        assert_eq!(gate.validate("t1", g1), None);
        assert!(gate.mark_attach_ready(ep1, g1));
        assert_eq!(gate.validate("t1", g1), Some(ep1));
        // Wrong terminal address or wrong attach gen must be rejected.
        assert_eq!(gate.validate("t2", g1), None);
        assert_eq!(gate.validate("t1", g1 + 1), None);

        // Switching to t2 immediately invalidates t1's attach generation.
        let (_, g2) = gate.begin_attach("t2".into());
        assert_ne!(g1, g2);
        assert_eq!(gate.validate("t1", g1), None);
        assert_eq!(gate.validate("t2", g2), None);
        assert!(gate.mark_attach_ready(ep1, g2));
        assert_eq!(gate.validate("t2", g2), Some(ep1));

        // Connection drop invalidates everything immediately.
        gate.on_connection_lost();
        assert_eq!(gate.validate("t2", g2), None);
    }

    #[test]
    fn generate_ed25519_keypair_produces_valid_openssh_pair() {
        let kp = crate::ssh::generate_ed25519_keypair("rawtty-test").expect("keygen");
        assert!(kp.private_key_pem.contains("BEGIN OPENSSH PRIVATE KEY"));
        assert!(kp.public_key_openssh.starts_with("ssh-ed25519 "));
        assert!(kp.fingerprint_sha256.starts_with("SHA256:"));
        // Must decode cleanly in russh
        russh::keys::decode_secret_key(&kp.private_key_pem, None).expect("decode private key");

        // Compact `seed:<b64url>` bootstrap format must decode deterministically to the same Ed25519 key.
        use base64::Engine;
        let raw_seed = [42u8; 32];
        let encoded = format!(
            "seed:{}",
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(raw_seed)
        );
        let from_seed = crate::ssh::decode_host_private_key(&encoded, None).expect("seed decode");
        let direct = russh::keys::PrivateKey::from(
            russh::keys::ssh_key::private::Ed25519Keypair::from_seed(&raw_seed),
        );
        assert_eq!(
            from_seed.public_key().to_openssh().unwrap(),
            direct.public_key().to_openssh().unwrap()
        );
    }

    #[test]
    fn vt_scroll_to_bottom_repaints_and_a_clean_screen_yields_no_snapshot() {
        let mut vt = VtEngine::new(40, 6).expect("create vt");
        for i in 0..30 {
            vt.write_bytes(format!("line {i}\r\n").as_bytes());
        }
        assert!(vt.take_snapshot(false).unwrap().is_some());
        // Nothing changed since the last snapshot: one attempt is enough.
        assert!(vt.take_snapshot(false).unwrap().is_none());

        vt.scroll_viewport(-10);
        let back = vt.take_snapshot(false).unwrap().expect("scrolled-back repaint");
        assert!(VtEngine::snapshot_visible_lines(&back).iter().any(|l| l == "line 15"));

        vt.scroll_to_bottom();
        let live = vt.take_snapshot(false).unwrap().expect("snap-to-bottom repaint");
        assert!(VtEngine::snapshot_visible_lines(&live).iter().any(|l| l == "line 29"));
    }

    /// The numbered rows of a full snapshot: (number, text).
    fn numbered_rows(vt: &mut VtEngine) -> (u32, Vec<(u32, String)>) {
        let snap = vt.take_snapshot(true).unwrap().expect("snapshot");
        let rows = snap
            .dirty_rows
            .iter()
            .map(|r| {
                let text: String = r.runs.iter().map(|run| run.text.as_str()).collect();
                (snap.history_top + u32::from(r.y), text.trim_end().to_string())
            })
            .collect();
        (snap.history_epoch, rows)
    }

    #[test]
    fn vt_a_line_keeps_its_row_number_until_the_numbers_are_renewed() {
        let mut vt = VtEngine::new(80, 10).expect("vt init");
        let lines = |from: usize, to: usize| -> Vec<u8> {
            (from..to).flat_map(|i| format!("line {i}\r\n").into_bytes()).collect()
        };
        vt.write_bytes(&lines(0, 5));
        let (epoch, _) = numbered_rows(&mut vt);
        // Far more than the history holds, so its oldest rows are thrown away many times.
        for i in (5..20_005).step_by(100) {
            vt.write_bytes(&lines(i, i + 100));
            vt.scroll_viewport(-30);
            let (now, rows) = numbered_rows(&mut vt);
            assert_eq!(now, epoch);
            for (number, text) in rows {
                assert_eq!(text, format!("line {number}"));
            }
            vt.scroll_to_bottom();
        }
        let first_kept = vt.selection_text(epoch, (0, 0), (0, 3));
        assert!(first_kept.is_err(), "row 0 was thrown away: {first_kept:?}");
        assert_eq!(vt.selection_text(epoch, (20_000, 0), (20_000, 79)).unwrap(), "line 20000");

        // Output leaves a scrolled-back view where it is.
        vt.scroll_viewport(-50);
        let before = numbered_rows(&mut vt);
        vt.write_bytes(&lines(20_005, 20_015));
        assert_eq!(numbered_rows(&mut vt), before);

        // A height change moves no text; the others make the old numbers meaningless.
        vt.resize(80, 14, 8, 16).unwrap();
        assert_eq!(numbered_rows(&mut vt).0, epoch);
        let mut last = epoch;
        for change in ["\x1b[3J", "\x1bc", "\x1b[?1049h", "\x1b[?1049l"] {
            vt.write_bytes(change.as_bytes());
            let (now, _) = numbered_rows(&mut vt);
            assert_ne!(now, last, "{change:?}");
            assert!(vt.selection_text(last, (0, 0), (0, 0)).is_err());
            last = now;
            assert_eq!(numbered_rows(&mut vt).0, last);
            vt.write_bytes(&lines(0, 40));
        }
        vt.resize(40, 14, 8, 16).unwrap();
        assert_ne!(numbered_rows(&mut vt).0, last);
        let mut other = VtEngine::new(80, 10).expect("vt init");
        assert_ne!(numbered_rows(&mut other).0, numbered_rows(&mut vt).0);
    }

    #[test]
    fn vt_selection_text_joins_wrapped_lines_from_the_history_to_the_screen() {
        let mut vt = VtEngine::new(10, 4).expect("vt init");
        vt.write_bytes("first\r\nabcdefghijklmno  \r\n\r\na\u{65e5}b\r\nx\r\nlast one".as_bytes());
        let (epoch, rows) = numbered_rows(&mut vt);
        // Rows 0 to 2 are in the history: the wrapped line fills rows 1 and 2.
        assert_eq!(rows[0], (3, String::new()));
        assert_eq!(
            vt.selection_text(epoch, (0, 2), (6, 3)).unwrap(),
            "rst\nabcdefghijklmno\n\na\u{65e5}b\nx\nlast"
        );
        // Either half of a wide character stands for all of it.
        assert_eq!(vt.selection_text(epoch, (4, 2), (4, 2)).unwrap(), "\u{65e5}");
        assert_eq!(vt.selection_text(epoch, (4, 0), (4, 1)).unwrap(), "a\u{65e5}");
        assert!(vt.selection_text(epoch + 1, (0, 2), (6, 3)).is_err());
        assert!(vt.selection_text(epoch, (0, 2), (7, 0)).is_err());
    }

    #[test]
    fn frame_tick_keeps_the_free_running_8ms_phase() {
        use crate::host::next_frame_offset;
        use std::time::Duration;
        let ms = Duration::from_millis;
        assert_eq!(next_frame_offset(ms(0)), ms(8));
        // Arming the timer after an idle gap lands on the next multiple, not immediately.
        assert_eq!(next_frame_offset(ms(20)), ms(24));
        assert_eq!(next_frame_offset(ms(24)), ms(32));
    }

    #[test]
    fn mux_credit_flow_control_and_utf8_split_event_lines() {
        let (tx, mut rx) = tokio::sync::mpsc::channel::<Frame>(1);
        let mut unacked: u32 = 4096;
        // First flush succeeds and zeroes unacked.
        assert!(crate::host::try_flush_credit(&tx, 7, &mut unacked));
        assert_eq!(unacked, 0);

        // Second flush while queue is full MUST preserve unacked credit instead of dropping it!
        unacked = 8192;
        assert!(!crate::host::try_flush_credit(&tx, 7, &mut unacked));
        assert_eq!(unacked, 8192);

        // Once queue drains, credit flushes cleanly.
        let _ = rx.try_recv().unwrap();
        assert!(crate::host::try_flush_credit(&tx, 7, &mut unacked));
        assert_eq!(unacked, 0);

        // Multi-byte UTF-8 ("日本語") split across two DATA frames must reassemble cleanly.
        let full = "{\"msg\":\"日本語\"}\n".as_bytes();
        let split_at = full.len() - 6; // right inside multi-byte UTF-8 sequence!
        let mut buf = Vec::new();
        assert!(crate::host::drain_utf8_lines(&mut buf, &full[..split_at]).unwrap().is_empty());
        let lines = crate::host::drain_utf8_lines(&mut buf, &full[split_at..]).unwrap();
        assert_eq!(lines, vec!["{\"msg\":\"日本語\"}"]);
    }

    #[test]
    fn wire_terminal_record_handles_float_progress_numeric_signal_and_labels() {
        let raw = serde_json::json!({
            "address": "t9",
            "state": "live",
            "signal": 9,
            "status": { "state": "working", "progress": 42.6, "msg": "building" },
            "labels": { "herdr.seen": 5, "herdr.space": "sp1" }
        });
        let rec: crate::protocol::TerminalRecordWire =
            serde_json::from_value(raw).expect("lenient wire deser");
        assert_eq!(rec.signal.as_deref(), Some("9"));
        assert_eq!(rec.status.as_ref().unwrap().progress, Some(43));
        assert_eq!(rec.labels.get("herdr.seen").map(String::as_str), Some("5"));
    }

    #[test]
    fn put_file_sanitizes_names_and_enforces_size_bounds() {
        assert_eq!(crate::host::sanitize_put_filename("../../etc/passwd.png"), "passwd.png");
        assert_eq!(crate::host::sanitize_put_filename("my screenshot (1).jpg"), "my_screenshot_-1-.jpg");
        assert_eq!(crate::host::sanitize_put_filename("..."), "file");
        assert_eq!(crate::host::sanitize_put_filename("文書.pdf"), "file.pdf");
        let long_name = format!("{}.png", "a".repeat(80));
        let sanitized = crate::host::sanitize_put_filename(&long_name);
        assert!(sanitized.len() <= 64);
        assert!(sanitized.ends_with(".png"));

        assert!(crate::host::host_put_file("h1", "t1", "a.png", Vec::new()).is_err());
        let oversized = vec![0u8; crate::host::MAX_PUT_FILE_BYTES + 1];
        assert!(crate::host::host_put_file("h1", "t1", "a.png", oversized).is_err());
    }

    #[test]
    fn read_file_script_resolves_paths_and_refuses_what_is_not_a_whole_file() {
        use crate::host::{parse_read_file, read_file_argv, MAX_READ_FILE_BYTES};
        use std::process::Command;
        let dir = std::env::temp_dir().join(format!("rawtty-read-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        let dir = dir.canonicalize().unwrap();
        let root = dir.to_str().unwrap();
        // Run as the host runs it, in `sub`, with the folder above as the home.
        let read = |path: &str| {
            let argv = read_file_argv("sub", path)?;
            let out = Command::new(&argv[0])
                .args(&argv[1..])
                .current_dir(dir.join("sub"))
                .env("HOME", root)
                .output()
                .unwrap();
            assert!(out.status.success(), "{path}: {}", String::from_utf8_lossy(&out.stderr));
            parse_read_file(path, &out.stdout)
        };

        // Names a shell or a tool could take for something else, and bytes that look like a header.
        for name in ["a b.txt", "it's \"$(id)\" `id` *.md", "-n", "~", "é\u{202e}.txt", "log:12"] {
            std::fs::write(dir.join("sub").join(name), b"ok\0/etc/x\0\n\xff\n\n").unwrap();
            for path in [name.to_string(), format!("~/sub/{name}"), format!("{root}/sub/../sub/{name}")] {
                let file = read(&path).unwrap();
                assert_eq!(file.path, format!("{root}/sub/{name}"));
                assert_eq!((file.data.as_slice(), file.line), (&b"ok\0/etc/x\0\n\xff\n\n"[..], None));
            }
        }
        // The literal name wins; only then is a line number taken off, the shorter one first.
        std::fs::write(dir.join("sub/log"), b"").unwrap();
        for (path, name, line) in [("log:7", "log", 7), ("log:7:3", "log", 7), ("log:12:5", "log:12", 5)] {
            let file = read(path).unwrap();
            assert_eq!((file.path, file.line), (format!("{root}/sub/{name}"), Some(line)));
        }
        std::os::unix::fs::symlink("sub", dir.join("dirlink")).unwrap();
        std::os::unix::fs::symlink("../dirlink/log", dir.join("sub/link")).unwrap();
        assert_eq!(read("link:3").unwrap().path, format!("{root}/sub/log"));

        assert!(Command::new("mkfifo").arg(dir.join("sub/pipe")).status().unwrap().success());
        let size = |n| std::fs::File::create(dir.join("sub/big")).unwrap().set_len(n).unwrap();
        size(MAX_READ_FILE_BYTES);
        assert_eq!(read("big").unwrap().data.len() as u64, MAX_READ_FILE_BYTES);
        size(MAX_READ_FILE_BYTES + 1);
        for (path, message) in [
            ("big", format!("Too large to open: {root}/sub/big is 8.1 MB and the limit is 8 MB")),
            ("pipe", format!("Not a file that can be opened: {root}/sub/pipe is a pipe")),
            ("~/sub", format!("Not a file that can be opened: {root}/sub is a folder")),
            ("gone.rs:4", format!("Not found: {root}/sub/gone.rs")),
        ] {
            assert_eq!(read(path).unwrap_err(), message);
        }
        for path in ["", "a\nb", "a\u{1b}b", &"a".repeat(4097)] {
            assert!(read(path).is_err());
        }
        assert!(read_file_argv("", "a.txt").is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[tokio::test]
    async fn framed_handshake_over_duplex_stream() {
        let (mut client, mut server) = tokio::io::duplex(4096);

        let server_task = tokio::spawn(async move {
            use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
            let mut br = BufReader::new(&mut server);
            let mut line = String::new();
            br.read_line(&mut line).await.unwrap();
            assert!(line.contains("\"framed\":true"));
            let reply = r#"{"jsonrpc":"2.0","id":1,"result":{"framed":true,"generation":1,"features":["framed","automatic_input"],"version":"0.1.20"}}"#;
            server.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
            server.flush().await.unwrap();

            let f = read_frame(&mut server).await.unwrap();
            assert_eq!(f.channel, 0);
            assert_eq!(f.kind, FrameKind::Data);
            write_frame(&mut server, &Frame::data(0, b"ok".to_vec()))
                .await
                .unwrap();
        });

        let (mut cr, mut cw) = tokio::io::split(&mut client);
        let hello = handshake_framed(&mut cr, &mut cw).await.unwrap();
        assert!(hello.framed);
        assert!(hello.supports_automatic_input());
        write_frame(&mut cw, &Frame::data(0, b"ping".to_vec()))
            .await
            .unwrap();
        let reply = read_frame(&mut cr).await.unwrap();
        assert_eq!(reply.payload, b"ok");
        server_task.await.unwrap();
    }

    #[test]
    fn vt_takes_plain_text_copies_and_never_answers_a_clipboard_read() {
        use base64::Engine as _;
        let osc52 = |target: &str, data: &[u8]| {
            let b64 = base64::engine::general_purpose::STANDARD.encode(data);
            format!("\x1b]52;{target};{b64}\x07").into_bytes()
        };
        let mut vt = VtEngine::new(80, 24).expect("vt init");
        vt.write_bytes(&osc52("c", "one\n\ttwo \u{17c}".as_bytes()));
        assert_eq!(vt.take_clipboard(), Some(ClipboardText::Text("one\n\ttwo \u{17c}".into())));
        assert_eq!(vt.take_clipboard(), None);

        // The end-of-paste marker loses its escape, so pasting the text cannot run the rest.
        vt.write_bytes(&osc52("c", b"ls\x1b[201~\rrm x"));
        assert_eq!(vt.take_clipboard(), Some(ClipboardText::Text("ls[201~rm x".into())));

        vt.write_bytes(&osc52("c", &vec![b'a'; 256 * 1024 + 1]));
        assert_eq!(vt.take_clipboard(), Some(ClipboardText::TooLarge));

        // Clearing, the selection clipboard and bytes that are not text are left alone.
        vt.write_bytes(&osc52("c", b""));
        vt.write_bytes(&osc52("p", b"primary"));
        vt.write_bytes(&osc52("c", &[0xff, 0xfe]));
        assert_eq!(vt.take_clipboard(), None);

        vt.drain_pty_replies();
        vt.write_bytes(b"\x1b]52;c;?\x07");
        assert!(vt.drain_pty_replies().is_empty());
    }

    #[test]
    fn vt_scroll_forwards_sgr_mouse_wheel_and_alt_screen_keys() {
        let mut vt = VtEngine::new(80, 24).expect("vt init");
        // Primary screen without mouse tracking uses local scrollback (returns None).
        assert_eq!(vt.encode_scroll_bytes(-2), None);

        // Alternate screen without mouse tracking emits Up/Down arrows.
        vt.write_bytes(b"\x1b[?1049h");
        assert_eq!(vt.encode_scroll_bytes(-2), Some(b"\x1b[A\x1b[A".to_vec()));
        assert_eq!(vt.encode_scroll_bytes(1), Some(b"\x1b[B".to_vec()));

        // SGR mouse tracking (Claude Code / tmux / htop) emits SGR wheel 64 (up) / 65 (down).
        // Verify exact DEC private mode sequence emitted by Claude Code fullscreen sessions.
        vt.write_bytes(
            b"\x1b[?2026l\x1b[?9l\x1b[?1000l\x1b[?1001l\x1b[?1002l\x1b[?1003l\x1b[?1004l\x1b[?1005l\x1b[?1006l\x1b[?1015l\x1b[?1016l\x1b[?2004l\x1b[?1l\x1b[?66l\x1b[?2031l\x1b[?2048l\x1b[?1049l\x1b[?1047l\x1b[?47l\x1b[?1049h\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1004h\x1b[?1006h\x1b[?2004h\x1b[?2031h\x1b[?9001l",
        );
        assert!(vt.is_alt_screen());
        // One wheel event per drag line, in the drag's direction, clamped to 20 a call.
        assert_eq!(vt.encode_scroll_bytes(-1), Some(b"\x1b[<64;40;12M".to_vec()));
        assert_eq!(vt.encode_scroll_bytes(1), Some(b"\x1b[<65;40;12M".to_vec()));
        assert_eq!(
            vt.encode_scroll_bytes(-2),
            Some(b"\x1b[<64;40;12M\x1b[<64;40;12M".to_vec())
        );
        assert_eq!(
            vt.encode_scroll_bytes(300),
            Some(b"\x1b[<65;40;12M".repeat(20))
        );

        // Disabling mouse + alt screen returns cleanly to local scrollback.
        vt.write_bytes(b"\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1049l");
        assert_eq!(vt.encode_scroll_bytes(-2), None);
    }

    #[test]
    fn vt_cursor_only_updates_emit_snapshots() {
        let mut vt = VtEngine::new(80, 24).expect("vt init");
        vt.write_bytes(b"> hello\x1b[K");
        let init = vt.take_snapshot(true).unwrap().expect("initial snapshot");
        assert_eq!((init.cursor.x, init.cursor.y, init.cursor.visible), (7, 0, true));

        // Diff-based TUIs (e.g. pressing Space over an already-blank cell) emit CUP/CUF
        // with zero cell writes; libghostty-vt reports DIRTY_FALSE, yet cursor must still emit.
        vt.write_bytes(b"\x1b[1;9H");
        let cup = vt.take_snapshot(false).unwrap().expect("CUP cursor-only snapshot");
        assert!(!cup.full_redraw);
        assert!(cup.dirty_rows.is_empty());
        assert_eq!((cup.cursor.x, cup.cursor.y), (8, 0));

        // Horizontal cursor movement via CUF, CUB, and BS must each emit a cursor-only snapshot.
        vt.write_bytes(b"\x1b[C");
        let cuf = vt.take_snapshot(false).unwrap().expect("CUF cursor-only snapshot");
        assert_eq!((cuf.cursor.x, cuf.cursor.y), (9, 0));
        assert!(cuf.dirty_rows.is_empty());

        vt.write_bytes(b"\x1b[3D");
        let cub = vt.take_snapshot(false).unwrap().expect("CUB cursor-only snapshot");
        assert_eq!((cub.cursor.x, cub.cursor.y), (6, 0));

        vt.write_bytes(b"\x08");
        let bs = vt.take_snapshot(false).unwrap().expect("BS cursor-only snapshot");
        assert_eq!((bs.cursor.x, bs.cursor.y), (5, 0));

        // Cursor visibility (DECTCEM) and style (DECSCUSR) changes must also emit.
        vt.write_bytes(b"\x1b[?25l");
        let hide = vt.take_snapshot(false).unwrap().expect("DECTCEM hide snapshot");
        assert!(!hide.cursor.visible);

        // Moving an already-hidden cursor without cell writes does not spam empty snapshots,
        // and showing it again emits the updated position.
        vt.write_bytes(b"\x1b[1;12H");
        assert!(vt.take_snapshot(false).unwrap().is_none());

        vt.write_bytes(b"\x1b[?25h\x1b[6 q");
        let show_bar = vt.take_snapshot(false).unwrap().expect("DECSCUSR bar snapshot");
        assert!(show_bar.cursor.visible);
        assert_eq!((show_bar.cursor.x, show_bar.cursor.y), (11, 0));
        assert_eq!(show_bar.cursor.style, 0);

        // A true visual no-op (BEL) emits None.
        vt.write_bytes(b"\x07");
        assert!(vt.take_snapshot(false).unwrap().is_none());
    }

    #[test]
    fn a_terminal_record_carries_its_tasks_in_a_steady_order() {
        let wire: crate::protocol::TerminalRecordWire = serde_json::from_value(serde_json::json!({
            "address": "t1",
            "records": {
                "b": {"state": "done"},
                // Not a status: skipped, and the terminal is still read.
                "c": {"state": "working", "msg": {"odd": 1}},
                "a": {"app": "claude-code", "state": "working", "title": "Explore", "msg": "Reading"}
            }
        }))
        .unwrap();
        let info = crate::host::HostTerminalInfo::from(&wire);
        let seen: Vec<_> = info.tasks.iter().map(|t| (t.id.as_str(), t.state.as_str(), t.title.as_str())).collect();
        assert_eq!(seen, [("a", "working", "Explore"), ("b", "done", "")]);
    }
}
