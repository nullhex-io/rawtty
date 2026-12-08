pub mod api;
#[allow(clippy::all, dead_code, unused_imports, unused_variables)]
mod frb_generated;
pub mod protocol;
pub mod session;
pub mod ssh;
pub mod vt;
mod vt_ffi;

#[cfg(test)]
mod tests {
    use crate::protocol::{
        handshake_framed, read_frame, write_frame, Frame, FrameKind, InputEpochGate,
    };
    use crate::ssh::HostConfig;
    use crate::vt::VtEngine;

    #[test]
    fn vt_smoke_check_returns_rawtty_ok() {
        let out = crate::vt::vt_smoke_check().expect("vt_smoke_check");
        assert_eq!(out, "rawtty ok");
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
                "[fd7a:115c:a1e0::5]:2222"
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
}
