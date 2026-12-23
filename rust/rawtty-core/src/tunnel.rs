//! A page from a dev server on the host: listens on this phone's loopback and carries each
//! browser connection over SSH to `rawtty-gate tunnel <port>`.

use crate::session::runtime;
use crate::ssh::{
    connect_raced_auth, HostConfig, RawttySshHandler, SshConnectError, CONNECT_TIMEOUT,
};
use russh::client::{Handle, Msg};
use russh::{Channel, ChannelMsg};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{copy_bidirectional, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{oneshot, OwnedSemaphorePermit, Semaphore};
use tokio::task::{JoinHandle, JoinSet};
use tokio::time::timeout;

/// The same line as in `rawtty-gate`. What comes before it is output of shell startup files.
const MARKER: &[u8] = b"rawtty-tunnel-open\n";
const MAX_BEFORE_MARKER: usize = 64 * 1024;
const MAX_STDERR: usize = 8 * 1024;
/// The gate tries two addresses for up to 3 seconds each.
const MARKER_TIMEOUT: Duration = Duration::from_secs(10);
/// The gate refuses a ninth. The margin is for tunnels that are still ending there, and for ones
/// left from a lost connection, which sshd can take hours to notice.
const MAX_CONNECTIONS: usize = 6;

/// The one open tunnel. Its task owns the listeners, the sockets and the SSH connection, so
/// aborting it closes them all.
static ACTIVE: Mutex<Option<JoinHandle<()>>> = Mutex::new(None);

pub fn open_host_tunnel(config: HostConfig, port: u16) -> Result<(), String> {
    let (ready, opened) = oneshot::channel();
    {
        let mut active = ACTIVE.lock().unwrap_or_else(|e| e.into_inner());
        let previous = active.take();
        if let Some(task) = &previous {
            task.abort();
        }
        *active = Some(runtime().spawn(async move {
            if let Some(task) = previous {
                // It may hold the same port until it has ended.
                let _ = task.await;
            }
            run_tunnel(config, port, ready).await;
        }));
    }
    runtime()
        .block_on(opened)
        .unwrap_or_else(|_| Err("The page was closed before it opened.".into()))
}

pub fn close_host_tunnel() {
    let task = ACTIVE.lock().unwrap_or_else(|e| e.into_inner()).take();
    if let Some(task) = task {
        task.abort();
        let _ = runtime().block_on(task);
    }
}

async fn run_tunnel(config: HostConfig, port: u16, ready: oneshot::Sender<Result<(), String>>) {
    let (v4, v6, handle) = match prepare(&config, port).await {
        Ok(parts) => parts,
        Err(e) => {
            let _ = ready.send(Err(e));
            return;
        }
    };
    let _ = ready.send(Ok(()));

    let handle = Arc::new(handle);
    let slots = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    let mut connections = JoinSet::new();
    let mut liveness = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            _ = liveness.tick() => {
                if handle.is_closed() {
                    // The page is still open. Keep the port, or another app on this phone could
                    // take it and be shown in the page. New connections fail in `relay`.
                    connections.abort_all();
                }
            }
            Some(_) = connections.join_next() => {}
            accepted = accept_with_slot(&v4, v6.as_ref(), &slots) => match accepted {
                Ok((browser, slot)) => {
                    let handle = Arc::clone(&handle);
                    connections.spawn(async move {
                        let _ = relay(&handle, port, browser).await;
                        drop(slot);
                    });
                }
                // Out of descriptors, say: do not spin.
                Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
            }
        }
    }
}

type Prepared = (TcpListener, Option<TcpListener>, Handle<RawttySshHandler>);

/// Everything that can fail with a message for the user, before a page opens.
async fn prepare(config: &HostConfig, port: u16) -> Result<Prepared, String> {
    let (v4, v6) = bind_loopback(port).await?;
    let ssh = connect_raced_auth(config, false).await.map_err(|e| match e {
        SshConnectError::AuthFailed(_) => {
            "The host refused this device. It may have been revoked: pair it again.".to_string()
        }
        other => other.to_string(),
    })?;
    let (test, _) = open_channel(&ssh.handle, port).await?;
    let _ = test.close().await;
    Ok((v4, v6, ssh.handle))
}

async fn bind_loopback(port: u16) -> Result<(TcpListener, Option<TcpListener>), String> {
    let taken = |e: io::Error| match e.kind() {
        io::ErrorKind::AddrInUse => format!("Another app on this phone is using port {port}."),
        _ => format!("Could not listen on port {port} on this phone: {e}"),
    };
    let v4 = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).await.map_err(taken)?;
    let v6 = match TcpListener::bind((IpAddr::V6(Ipv6Addr::LOCALHOST), port)).await {
        Ok(listener) => Some(listener),
        // `localhost` may resolve to ::1, and would then show the other app's page.
        Err(e) if e.kind() == io::ErrorKind::AddrInUse => return Err(taken(e)),
        Err(_) => None,
    };
    Ok((v4, v6))
}

/// Takes the slot first, so that further connections wait in the listener's queue.
async fn accept_with_slot(
    v4: &TcpListener,
    v6: Option<&TcpListener>,
    slots: &Arc<Semaphore>,
) -> io::Result<(TcpStream, OwnedSemaphorePermit)> {
    let slot = Arc::clone(slots)
        .acquire_owned()
        .await
        .map_err(io::Error::other)?;
    let (browser, _) = tokio::select! {
        r = v4.accept() => r,
        r = async {
            match v6 {
                Some(listener) => listener.accept().await,
                None => std::future::pending().await,
            }
        } => r,
    }?;
    Ok((browser, slot))
}

async fn relay(
    handle: &Handle<RawttySshHandler>,
    port: u16,
    mut browser: TcpStream,
) -> Result<(), String> {
    let _ = browser.set_nodelay(true);
    let (channel, first) = open_channel(handle, port).await?;
    let mut host = channel.into_stream();
    browser.write_all(&first).await.map_err(|e| e.to_string())?;
    copy_bidirectional(&mut browser, &mut host)
        .await
        .map_err(|e| e.to_string())?;
    Ok(())
}

/// Starts `tunnel <port>` on the host. Returns the channel once the host has connected, with any
/// bytes that came right after the marker.
async fn open_channel(
    handle: &Handle<RawttySshHandler>,
    port: u16,
) -> Result<(Channel<Msg>, Vec<u8>), String> {
    let mut channel = timeout(CONNECT_TIMEOUT, handle.channel_open_session())
        .await
        .map_err(|_| "The host did not answer in time.".to_string())?
        .map_err(|e| format!("The host did not open a channel: {e}"))?;
    let started = timeout(MARKER_TIMEOUT, async {
        channel
            .exec(true, format!("tunnel {port}"))
            .await
            .map_err(|e| format!("The host did not start the tunnel: {e}"))?;
        wait_for_marker(&mut channel, port).await
    })
    .await
    .unwrap_or_else(|_| Err("The host did not answer in time.".into()));
    match started {
        Ok(first) => Ok((channel, first)),
        Err(e) => {
            let _ = channel.close().await;
            Err(e)
        }
    }
}

async fn wait_for_marker(channel: &mut Channel<Msg>, port: u16) -> Result<Vec<u8>, String> {
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    let mut exit_status = None;
    while let Some(msg) = channel.wait().await {
        match msg {
            ChannelMsg::Data { data } => {
                stdout.extend_from_slice(&data);
                if let Some(at) = stdout.windows(MARKER.len()).position(|w| w == MARKER) {
                    return Ok(stdout.split_off(at + MARKER.len()));
                }
                if stdout.len() > MAX_BEFORE_MARKER {
                    return Err("The host sent too much output before the page.".into());
                }
            }
            ChannelMsg::ExtendedData { data, ext: 1 } => {
                let room = MAX_STDERR.saturating_sub(stderr.len());
                stderr.extend_from_slice(&data[..data.len().min(room)]);
            }
            ChannelMsg::ExitStatus { exit_status: code } => exit_status = Some(code),
            ChannelMsg::Close => break,
            _ => {}
        }
    }
    Err(explain_refusal(port, &String::from_utf8_lossy(&stderr), exit_status))
}

fn explain_refusal(port: u16, stderr: &str, exit_status: Option<u32>) -> String {
    if stderr.contains("nothing is listening on the port") {
        format!("Nothing is listening on port {port} on the host.")
    } else if stderr.contains("command rejected by allowlist") {
        "rawtty-gate on the host is too old to open pages. Update rawtty on the host.".into()
    } else if stderr.contains("is revoked or unknown") {
        "This device was revoked on the host. Pair it again.".into()
    } else if stderr.contains("too many open tunnels") {
        "This device has too many page connections open on the host. Try again later.".into()
    } else if exit_status == Some(127) {
        // The host was paired, but its key has since been replaced by one added by hand. That
        // one runs the command in a shell, which does not know it.
        "Pages open only on a host that was paired with `rawtty pair`.".into()
    } else {
        let detail = stderr.lines().last().unwrap_or("no reason given");
        format!("The host did not open the page: {detail}")
    }
}
