//! Runs the built binaries against a temporary HOME.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

fn start_tunnel(home: &Path, port: u16) -> Child {
    Command::new(env!("CARGO_BIN_EXE_rawtty-gate"))
        .args(["--device", "dev1"])
        .env("HOME", home)
        .env("SSH_ORIGINAL_COMMAND", format!("tunnel {port}"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap()
}

#[test]
fn revoke_ends_a_live_tunnel_and_refuses_the_next_one() {
    let home = std::env::temp_dir().join(format!("rawtty-tunnel-test-{}", std::process::id()));
    let config = home.join(".config/rawtty");
    std::fs::create_dir_all(&config).unwrap();
    std::fs::write(
        config.join("devices.json"),
        r#"{"schema_version":1,"host_id":"h","devices":[{"device_id":"dev1","device_name":"d",
            "platform":"ios","ssh_pubkey":"k","ssh_fingerprint":"f","created_at":1}]}"#,
    )
    .unwrap();
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = server.local_addr().unwrap().port();

    let mut live = start_tunnel(&home, port);
    let mut output = BufReader::new(live.stdout.take().unwrap());
    let mut marker = String::new();
    output.read_line(&mut marker).unwrap();
    assert_eq!(marker, "rawtty-tunnel-open\n");
    // A short message must arrive at once, not when more follows (hangs here if it does not).
    let (mut connection, _) = server.accept().unwrap();
    connection.write_all(b"hi").unwrap();
    output.read_exact(&mut [0u8; 2]).unwrap();

    // The server closing one must reach the phone while the phone's side is still open (hangs
    // here if it does not).
    let mut closed = start_tunnel(&home, port);
    let (closing, _) = server.accept().unwrap();
    drop(closing);
    let mut rest = String::new();
    closed.stdout.take().unwrap().read_to_string(&mut rest).unwrap();
    assert_eq!(rest, "rawtty-tunnel-open\n");
    assert!(closed.wait().unwrap().success());

    let revoke = |id: &str| {
        Command::new(env!("CARGO_BIN_EXE_rawtty"))
            .args(["revoke", id])
            .env("HOME", &home)
            // The gate under sshd never sees a shell's setting, so revoke must not follow it.
            .env("XDG_CONFIG_HOME", home.join("elsewhere"))
            .output()
            .unwrap()
    };
    // A mistyped id must not read as done.
    assert!(!revoke("dev2").status.success());
    assert!(revoke("dev1").status.success());
    let deadline = Instant::now() + Duration::from_secs(5);
    while live.try_wait().unwrap().is_none() {
        if Instant::now() > deadline {
            let _ = live.kill();
            panic!("the tunnel outlived the revoke");
        }
        std::thread::sleep(Duration::from_millis(20));
    }

    let mut refused = start_tunnel(&home, port);
    let mut message = String::new();
    refused.stderr.take().unwrap().read_to_string(&mut message).unwrap();
    assert!(!refused.wait().unwrap().success());
    assert!(message.contains("is revoked or unknown"), "{message}");
    std::fs::remove_dir_all(&home).unwrap();
}
