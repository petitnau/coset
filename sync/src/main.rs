#[cfg(any(target_os = "linux", feature = "loopback-tests"))]
use anyhow::Context;
use anyhow::{bail, ensure, Result};
use clap::{Parser, Subcommand};
use coset::agent::{Paths, LINE_LIMIT};
use coset::transport::{connect, Client};
use serde_json::{json, Value};
use std::io::{Read, Write};
#[cfg(unix)]
use std::os::unix::process::CommandExt;
#[cfg(windows)]
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(Parser)]
#[cfg_attr(not(feature = "loopback-tests"), command(version))]
#[cfg_attr(feature = "loopback-tests", command(version = concat!(env!("CARGO_PKG_VERSION"), " (loopback only)")))]
#[command(about = "Local-first collaboration for ordinary project folders")]
struct Cli {
    #[command(subcommand)]
    command: Action,
}

#[derive(Subcommand)]
enum Action {
    /// Exchange one directory request on stdin with the configured Coset service.
    #[cfg(any(target_os = "linux", windows, feature = "loopback-tests"))]
    #[command(hide = true)]
    Directory,
    /// Run a foreground folder service until interrupted.
    Agent {
        folder: PathBuf,
        #[arg(long, hide = true)]
        automatic: bool,
    },
    /// Stream JSON lines to an editor. Starts a user-owned service if needed.
    Connect { folder: PathBuf },
    /// Ask already running legacy helpers to exit with their last editor.
    #[cfg(unix)]
    #[command(hide = true)]
    RetireLegacy,
    /// Print project status as JSON.
    Status { folder: PathBuf },
    /// Flush outstanding filesystem operations.
    Flush { folder: PathBuf },
    /// Pause network connections. Changes continue locally.
    Pause { folder: PathBuf },
    /// Reconnect to Coset’s project service.
    Resume { folder: PathBuf },
    /// Follow a moved directory, preserving the original private journal.
    Relink { previous: PathBuf, folder: PathBuf },
    /// Unpack a project ZIP into a new local folder.
    ImportPaper {
        archive: PathBuf,
        destination: PathBuf,
    },
    /// Pack a private snapshot as a paper ZIP.
    PackPaper {
        snapshot: PathBuf,
        destination: PathBuf,
    },
    /// Stop the local process for this project.
    Stop { folder: PathBuf },
    /// Stop syncing a folder while retaining its files and local history.
    Disconnect { folder: PathBuf },
    /// Start the authenticated service behind the TLS gateway.
    #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
    Relay {
        #[arg(long, default_value_t = 7654)]
        port: u16,
        #[arg(long)]
        store: PathBuf,
        #[arg(long)]
        max_store_mib: Option<u32>,
        /// Encrypted history and assets per project. Existing data is never evicted.
        #[arg(long, default_value_t = 512)]
        max_project_mib: u32,
        /// Optional private aggregate report. Never contains account or project identifiers.
        #[arg(long)]
        health_file: Option<PathBuf>,
    },
    /// Check the relay and its database without an account or a paper.
    #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
    Probe {
        /// Check the configured HTTPS gateway instead of loopback.
        #[arg(long, conflicts_with = "port")]
        gateway: bool,
        #[arg(long)]
        port: Option<u16>,
    },
    /// Mint a single-use registration credential on the server.
    #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
    IssueActivation {
        #[arg(long)]
        store: PathBuf,
        /// Lifetime for this unused key, in hours. Existing keys are unaffected.
        #[arg(long, default_value_t = 168)]
        valid_hours: u32,
    },
    /// After verifying the owner separately, approve exactly this first computer for 30 minutes.
    #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
    ApproveDevice {
        #[arg(long)]
        store: PathBuf,
        #[arg(long)]
        username: String,
        #[arg(long)]
        code: String,
    },
    /// Suspend all access for one account. No keys or content are deleted.
    #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
    SuspendAccount {
        #[arg(long)]
        store: PathBuf,
        #[arg(long)]
        username: String,
    },
}
async fn attach(paths: &Paths, start: bool) -> Result<Client> {
    if let Ok(link) = connect(&paths.socket).await {
        return Ok(link);
    }
    ensure!(start, "No active service");
    let log = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(paths.home.join("agent.log"))?;
    let mut command = Command::new(std::env::current_exe()?);
    command
        .arg("agent")
        .arg("--automatic")
        .arg(&paths.root)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(log);
    #[cfg(unix)]
    command.process_group(0);
    #[cfg(windows)]
    command.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
    let mut child = command.spawn()?;
    for _ in 0..800 {
        if let Ok(link) = connect(&paths.socket).await {
            return Ok(link);
        }
        if child.try_wait()?.is_some() {
            // Another editor may have won the launch race.
            tokio::time::sleep(Duration::from_millis(120)).await;
            if let Ok(link) = connect(&paths.socket).await {
                return Ok(link);
            }
            let log = std::fs::read_to_string(paths.home.join("agent.log")).unwrap_or_default();
            bail!(
                "Cannot start service: {}",
                log.lines().rev().take(4).collect::<Vec<_>>().join(" ")
            );
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    bail!("Service timed out")
}
async fn stream(folder: &Path) -> Result<()> {
    let (mut input, mut output) = tokio::io::split(attach(&Paths::new(folder)?, true).await?);
    // A real thread can remain blocked in a terminal read when the service
    // disconnects. Do not make runtime shutdown wait for another keypress.
    let (tx, mut stdin) = tokio::sync::mpsc::channel(4);
    std::thread::spawn(move || {
        let mut stdin = std::io::stdin().lock();
        let mut buffer = [0; 32768];
        loop {
            let item = match stdin.read(&mut buffer) {
                Ok(0) => break,
                Ok(n) => Ok(buffer[..n].to_vec()),
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => Err(e),
            };
            let failed = item.is_err();
            if tx.blocking_send(item).is_err() || failed {
                break;
            }
        }
    });
    let send = async move {
        #[cfg(windows)]
        let mut newline = true;
        while let Some(chunk) = stdin.recv().await {
            let chunk = chunk?;
            #[cfg(windows)]
            {
                newline = chunk.ends_with(b"\n");
            }
            output.write_all(&chunk).await?;
        }
        #[cfg(windows)]
        {
            if !newline {
                output.write_all(b"\n").await?;
            }
            output.write_all(coset::transport::END.as_bytes()).await?;
            output.write_all(b"\n").await?;
        }
        output.shutdown().await
    };
    let receive = async move {
        let mut stdout = std::io::stdout().lock();
        let mut buffer = [0; 32768];
        loop {
            let n = input.read(&mut buffer).await?;
            if n == 0 {
                break;
            }
            stdout.write_all(&buffer[..n])?;
            stdout.flush()?;
        }
        Ok::<_, std::io::Error>(())
    };
    tokio::pin!(receive);
    tokio::select! {
        result = send => { result?; receive.await?; }
        result = &mut receive => result?,
    }
    Ok(())
}

fn one(folder: &Path, cmd: Value) -> Result<()> {
    runtime()?.block_on(request(folder, cmd))
}

async fn request(folder: &Path, mut cmd: Value) -> Result<()> {
    use futures_util::StreamExt;
    use tokio_util::codec::{FramedRead, LinesCodec};
    let mut link = attach(&Paths::new(folder)?, cmd["op"] != "stop").await?;
    cmd["rid"] = json!(1);
    link.write_all(format!("{cmd}\n").as_bytes()).await?;
    let mut lines = FramedRead::new(link, LinesCodec::new_with_max_length(LINE_LIMIT));
    while let Some(line) = tokio::time::timeout(Duration::from_secs(30), lines.next()).await? {
        let line = line?;
        let v: Value = serde_json::from_str(&line)?;
        if v["type"] == "reply" && v["rid"] == 1 {
            if v["ok"] != true {
                bail!("{}", v["error"].as_str().unwrap_or("Command failed"))
            }
            println!("{}", serde_json::to_string_pretty(&v["result"])?);
            return Ok(());
        }
    }
    bail!("Service disconnected")
}
fn runtime() -> Result<tokio::runtime::Runtime> {
    Ok(tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?)
}
#[cfg(any(target_os = "linux", windows, feature = "loopback-tests"))]
async fn directory() -> Result<()> {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::{connect_async_with_config, tungstenite::Message};
    const LIMIT: usize = 4 * 1024 * 1024;
    let mut body = Vec::new();
    std::io::stdin()
        .take(LIMIT as u64 + 1)
        .read_to_end(&mut body)?;
    ensure!(body.len() <= LIMIT, "Directory request too large");
    let packet: Value = serde_json::from_slice(&body)?;
    ensure!(
        packet["type"] == "directory" && packet["version"] == 2,
        "Unexpected request"
    );
    let config = coset::wire::websocket_config()
        .max_message_size(Some(LIMIT))
        .max_frame_size(Some(LIMIT));
    let (mut socket, _) =
        connect_async_with_config(coset::wire::endpoint(), Some(config), true).await?;
    socket
        .send(Message::Text(String::from_utf8(body)?.into()))
        .await?;
    while let Some(frame) = socket.next().await {
        let msg = frame?;
        if msg.is_ping() || msg.is_pong() {
            continue;
        }
        ensure!(msg.is_text() || msg.is_binary(), "Directory closed");
        let value: Value = serde_json::from_slice(&msg.into_data())?;
        serde_json::to_writer(std::io::stdout(), &value)?;
        return Ok(());
    }
    bail!("Directory closed")
}

fn main() -> Result<()> {
    #[cfg(unix)]
    unsafe {
        libc::umask(0o077);
    }
    match Cli::parse().command {
        #[cfg(any(target_os = "linux", windows, feature = "loopback-tests"))]
        Action::Directory => runtime()?
            .block_on(async { tokio::time::timeout(Duration::from_secs(16), directory()).await? }),
        Action::Agent { folder, automatic } => {
            runtime()?.block_on(coset::agent::run(Paths::new(&folder)?, !automatic))
        }
        Action::Connect { folder } => runtime()?.block_on(stream(&folder)),
        #[cfg(unix)]
        Action::RetireLegacy => coset::agent::retire_legacy(),
        Action::Status { folder } => one(&folder, json!({"op":"status"})),
        Action::Stop { folder } => one(&folder, json!({"op":"stop"})),
        Action::Flush { folder } => one(&folder, json!({"op":"flush"})),
        Action::Relink { previous, folder } => coset::agent::relink(&previous, &folder),
        Action::ImportPaper {
            archive,
            destination,
        } => coset::paper::import(&archive, &destination),
        Action::PackPaper {
            snapshot,
            destination,
        } => coset::paper::pack(&snapshot, &destination),
        Action::Pause { folder } => one(&folder, json!({"op":"pause"})),
        Action::Resume { folder } => one(&folder, json!({"op":"resume"})),
        Action::Disconnect { folder } => one(&folder, json!({"op":"disconnect"})),
        #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
        Action::IssueActivation { store, valid_hours } => {
            println!(
                "{}",
                coset::directory::issue_on_server(&store, valid_hours)?
            );
            Ok(())
        }
        #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
        Action::ApproveDevice {
            store,
            username,
            code,
        } => {
            coset::directory::approve_on_server(&store, &username, &code)?;
            println!("Approved this setup request for 30 minutes. Finish setup on that computer.");
            Ok(())
        }
        #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
        Action::SuspendAccount { store, username } => {
            coset::directory::suspend_on_server(&store, &username)?;
            println!("Account suspended. Existing copies remain on each computer.");
            Ok(())
        }
        #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
        Action::Probe { gateway, port } => {
            let url = if gateway {
                coset::wire::endpoint()
            } else {
                format!("ws://127.0.0.1:{}/sync", port.unwrap_or(7654))
            };
            runtime()?.block_on(coset::relay::probe(&url))?;
            println!("Coset relay ready");
            Ok(())
        }
        #[cfg(any(target_os = "linux", feature = "loopback-tests"))]
        Action::Relay {
            port,
            store,
            max_store_mib,
            max_project_mib,
            health_file,
        } => runtime()?.block_on(async move {
            let relay = coset::relay::Relay::open(&store).context("Opening project store")?;
            relay.limit_project_mib(max_project_mib)?;
            if let Some(size) = max_store_mib {
                relay.limit_mib(size)?;
            }
            let listener =
                tokio::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)).await?;
            println!("Coset listening at ws://{}/sync", listener.local_addr()?);
            std::io::stdout().flush()?;
            relay.run_with_health(listener, health_file).await
        }),
    }
}
