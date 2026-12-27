//! Exercise the same executable, JSON lines, directory protocol and local
//! transport as the editor. Only available in the isolated loopback build.
#![cfg(feature = "loopback-tests")]

use anyhow::{ensure, Context, Result};
use coset_core::{encode, random, records::RecordKey, Replica};
use coset_files::{public_path, PrivateTempDir};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdout, Command};
use tokio::time::{sleep, timeout};

const LIMIT: Duration = Duration::from_secs(30);

struct Fixture {
    temp: PrivateTempDir,
    executable: PathBuf,
    port: u16,
}

impl Fixture {
    fn new(port: u16) -> Result<Self> {
        // Cargo runs this binary under deps/. The portable test kit places
        // it beside its own loopback-only helper. Never search PATH.
        let current = std::env::current_exe()?;
        let dir = current.parent().context("Missing test directory")?;
        let packaged = dir.join("coset-loopback.exe");
        let exe = if !packaged.is_file() && dir.file_name().is_some_and(|s| s == "deps") {
            dir.parent()
                .unwrap()
                .join(format!("coset{}", std::env::consts::EXE_SUFFIX))
        } else {
            packaged
        };
        ensure!(exe.is_file(), "Missing loopback test helper");
        // A subsequent production build can overwrite Cargo's adjacent
        // executable. Refuse it before sending even a synthetic account.
        let version = std::process::Command::new(&exe).arg("--version").output()?;
        ensure!(
            version.status.success()
                && String::from_utf8_lossy(&version.stdout)
                    .trim_end()
                    .ends_with("(loopback only)"),
            "Build the helper with --features loopback-tests before running this test."
        );
        let temp = PrivateTempDir::new(&std::env::temp_dir(), "coset-test-")?;
        Ok(Self {
            temp,
            executable: exe,
            port,
        })
    }

    async fn with_account() -> Result<(Self, String, tokio::task::JoinHandle<Result<()>>)> {
        use coset::relay::Relay;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let test = Fixture::new(listener.local_addr()?.port())?;
        let db = test.temp.path().join("relay.sqlite");
        let service = Relay::open(&db)?;
        let activation = coset::directory::issue_on_server(&db, 1)?;
        let relay = tokio::spawn(service.run(listener));
        let token = encode(&random::<32>());
        let signup = json!({"op":"activate", "username":"writer", "key":activation,
        "public":encode(&random::<32>()), "token":token});
        assert_eq!(test.directory(signup.clone()).await?["ok"], true);
        assert_eq!(test.directory(signup).await?["ok"], false);
        Ok((test, token, relay))
    }

    fn folder(&self, name: &str) -> Result<PathBuf> {
        let path = self.temp.path().join(name);
        fs::create_dir(&path)?;
        Ok(path)
    }

    fn command(&self, op: &str) -> Command {
        let mut cmd = Command::new(&self.executable);
        cmd.arg(op)
            .current_dir(self.temp.path())
            .env("COSET_HOME", self.temp.path().join("State"))
            .env("COSET_TEST_PORT", self.port.to_string())
            .kill_on_drop(true)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped());
        cmd
    }

    async fn directory(&self, mut body: Value) -> Result<Value> {
        body["type"] = json!("directory");
        body["version"] = json!(2);
        let mut child = self.command("directory").spawn()?;
        child
            .stdin
            .take()
            .unwrap()
            .write_all(&serde_json::to_vec(&body)?)
            .await?;
        let output = timeout(LIMIT, child.wait_with_output())
            .await
            .context("Directory command timed out")??;
        ensure!(output.status.success(), "Directory client failed");
        Ok(serde_json::from_slice(&output.stdout)?)
    }
}

struct Editor {
    child: Child,
    messages: Lines<BufReader<ChildStdout>>,
    hello: Value,
}

impl Editor {
    async fn open(test: &Fixture, root: &Path) -> Result<Self> {
        let mut child = test.command("connect").arg(root).spawn()?;
        let messages = BufReader::new(child.stdout.take().unwrap()).lines();
        let mut client = Self {
            child,
            messages,
            hello: Value::Null,
        };
        client.hello = client.next().await?;
        assert_eq!(client.hello["type"], "hello");
        assert_eq!(client.hello["root"], public_path(&root.canonicalize()?)?);
        Ok(client)
    }

    async fn next(&mut self) -> Result<Value> {
        let line = timeout(LIMIT, self.messages.next_line())
            .await
            .context("Timed out receiving editor message")??
            .context("Editor disconnected")?;
        Ok(serde_json::from_str(&line)?)
    }

    async fn send(&mut self, mut command: Value, rid: u64) -> Result<()> {
        command["rid"] = json!(rid);
        let input = self.child.stdin.as_mut().unwrap();
        input.write_all(format!("{command}\n").as_bytes()).await?;
        input.flush().await?;
        Ok(())
    }

    async fn reply(&mut self, rid: u64) -> Result<Value> {
        loop {
            let frame = self.next().await?;
            if frame["type"] == "reply" {
                assert_eq!(frame["rid"], rid);
                ensure!(frame["ok"] == true, "Command failed {}", frame["error"]);
                return Ok(frame["result"].clone());
            }
        }
    }

    async fn request(&mut self, command: Value) -> Result<Value> {
        self.send(command, 1).await?;
        timeout(LIMIT, self.reply(1)).await?
    }

    async fn stop(mut self) -> Result<()> {
        self.request(json!({"op":"stop"})).await?;
        ensure!(
            timeout(LIMIT, self.child.wait()).await??.success(),
            "Failed to stop"
        );
        Ok(())
    }
}

#[tokio::test]
async fn editors_share_one_writer_and_drain_receipts_after_stdin_closes() -> Result<()> {
    let test = Fixture::new(0)?;
    let root = test.folder("Paper é")?;
    fs::create_dir(root.join("chapters"))?;
    let path = root.join("chapters/main.tex");
    fs::write(&path, "Hello\n")?;
    let mut first = Editor::open(&test, &root).await?;
    let other = Editor::open(&test, &root).await?;
    assert_eq!(first.hello["status"]["pid"], other.hello["status"]["pid"]);
    let mut doc = Replica::load(&coset_core::decode(first.hello["data"].as_str().unwrap())?)?;
    let file = doc.entries()?.remove(0);
    assert_eq!(file.path, "chapters/main.tex");
    let base = doc.version();
    doc.splice(&file.id, 5, 0, " world")?;
    let delta = doc.delta(&base)?;
    first
        .send(json!({"op":"change","data":encode(&delta)}), 1)
        .await?;
    first.send(json!({"op":"flush"}), 2).await?;
    drop(first.child.stdin.take());
    assert_eq!(first.reply(1).await?["token"], coset_core::digest(&delta));
    assert_eq!(first.reply(2).await?["disk"], "saved");
    assert!(timeout(LIMIT, first.child.wait()).await??.success());
    assert_eq!(fs::read_to_string(path)?, "Hello world\n");
    other.stop().await
}

#[cfg(windows)]
#[tokio::test]
async fn service_cannot_take_over_an_offline_writer_or_pending_queue() -> Result<()> {
    let test = Fixture::new(0)?;
    let root = test.folder("Offline")?;
    let state = test.folder("State")?;
    let (home, lock) = coset_files::lock_folder(&state, coset_files::folder_id(&root)?)?;
    let attempt = || async {
        let response = timeout(LIMIT, test.command("status").arg(&root).output()).await??;
        ensure!(!response.status.success(), "Unexpected second writer");
        Ok::<_, anyhow::Error>(String::from_utf8(response.stderr)?)
    };
    assert!(attempt().await?.contains("already open"));
    drop(lock);
    let queue = home.join("Outbox");
    coset_files::private_directory(&queue)?;
    let pending = queue.join("held.pending");
    fs::write(&pending, "keep this edit")?;
    assert!(attempt().await?.contains("pending offline edits"));
    assert_eq!(fs::read_to_string(&pending)?, "keep this edit");
    fs::remove_file(pending)?;
    Editor::open(&test, &root).await?.stop().await
}

#[tokio::test]
async fn loopback_directory_and_two_folders_exchange_an_edit() -> Result<()> {
    use coset::store::CHANGE;
    let (test, token, relay) = Fixture::with_account().await?;
    let mut doc = Replica::new();
    doc.set_writer(Some("writer"))?;
    let base = doc.version();
    let id = doc.new_text("main.tex", "A test paper")?;
    let key = RecordKey::fresh();
    let ticket = encode(&random::<32>());
    let packet = key.seal(CHANGE, &doc.delta(&base)?)?;
    let created = test
        .directory(json!({"op":"create","username":"writer","token":token,
        "ticket":ticket, "room":key.room(), "name":"Test paper",
        "sealed":encode(&random::<80>()), "first":encode(&packet)}))
        .await?;
    assert_eq!(created["ok"], true, "{}", created["error"]);

    let a = test.folder("First")?;
    let b = test.folder("Second")?;
    let mut writer = Editor::open(&test, &a).await?;
    let mut reader = Editor::open(&test, &b).await?;
    let access = json!({"op":"attach", "room":key.room(), "username":"writer",
        "key":encode(&key.key), "ticket":ticket});
    writer.request(access.clone()).await?;
    reader.request(access).await?;
    let replicated = |text: &'static str| async {
        while [&a, &b]
            .iter()
            .any(|root| fs::read_to_string(root.join("main.tex")).ok().as_deref() != Some(text))
        {
            sleep(Duration::from_millis(75)).await;
        }
    };
    timeout(LIMIT, replicated("A test paper"))
        .await
        .context("Timed out waiting for initial download")?;
    let base = doc.version();
    doc.splice(&id, 12, 0, ".")?;
    writer
        .request(json!({"op":"change","data":encode(&doc.delta(&base)?)}))
        .await?;
    writer.request(json!({"op":"flush"})).await?;
    timeout(LIMIT, replicated("A test paper."))
        .await
        .context("Timed out waiting for synchronized edit")?;
    reader.stop().await?;
    writer.stop().await?;
    relay.abort();
    let _ = relay.await;
    Ok(())
}

#[tokio::test]
async fn publishing_a_local_paper_and_receiving_a_peer_edit() -> Result<()> {
    use coset::store::CHANGE;
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::{connect_async, tungstenite::Message};

    let (test, token, relay) = Fixture::with_account().await?;
    let paper = test.folder("Note & Équations")?;
    fs::create_dir(paper.join("chapters"))?;
    let relative = "chapters/Équations & calculs.tex";
    let path = paper.join(relative);
    fs::write(&path, "A test paper")?;
    let mut writer = Editor::open(&test, &paper).await?;
    let seed = writer
        .request(json!({"op":"prepareShare","name":"Test paper","username":"writer"}))
        .await?;
    let key = RecordKey::parse(seed["key"].as_str().unwrap())?;
    let ticket = encode(&random::<32>());
    let published = test
        .directory(json!({"op":"publish","username":"writer","token":token,
        "ticket":ticket, "room":key.room(), "name":seed["name"],"events":seed["events"],
        "sealed":encode(&random::<80>())}))
        .await?;
    assert_eq!(published["ok"], true, "{}", published["error"]);
    writer
        .request(json!({"op":"publish","room":key.room(),"username":"writer",
        "key":seed["key"],"ticket":ticket,"through":seed["through"]}))
        .await?;

    // Use a second protocol client so we can independently verify that
    // the actual encrypted upload reconstructs the file the user selected.
    let (mut peer, _) = connect_async(format!("ws://127.0.0.1:{}/sync", test.port)).await?;
    let hello = json!({"version":2,"room":key.room(),"epoch":"","after":0,"reviews":true,
        "member":{"username":"writer","ticket":ticket}});
    peer.send(Message::Text(hello.to_string().into())).await?;
    let initial = timeout(LIMIT, peer.next())
        .await?
        .context("Relay closed")??;
    let welcome: Value = serde_json::from_str(initial.to_text()?)?;
    assert_eq!(welcome["type"], "welcome");
    let mut doc = Replica::new();
    let file = timeout(LIMIT, async {
        loop {
            let frame = peer.next().await.context("Missing upload")??;
            if let Message::Binary(bytes) = frame {
                let (kind, body) = key.open(bytes.get(8..).context("Incomplete relay record")?)?;
                if kind == CHANGE {
                    doc.receive(&body)?;
                    if let Some(file) = doc.entries()?.into_iter().find(|f| f.path == relative) {
                        break Ok::<_, anyhow::Error>(file);
                    }
                }
            }
        }
    })
    .await??;
    assert_eq!(doc.text(&file.id)?, "A test paper");
    doc.set_writer(Some("writer"))?;
    let base = doc.version();
    doc.splice(&file.id, 12, 0, ".")?;
    let encrypted = key.seal(CHANGE, &doc.delta(&base)?)?;
    peer.send(Message::Binary(encrypted.into())).await?;
    timeout(LIMIT, async {
        while fs::read_to_string(&path).ok().as_deref() != Some("A test paper.") {
            sleep(Duration::from_millis(75)).await;
        }
    })
    .await
    .context("Peer edit did not reach the local paper")?;
    peer.close(None).await?;
    writer.stop().await?;
    relay.abort();
    let _ = relay.await;
    Ok(())
}

#[tokio::test]
async fn relink_preserves_history_only_for_the_original_folder() -> Result<()> {
    let test = Fixture::new(0)?;
    let old = test.folder("Original")?;
    let copy = test.folder("Other copy")?;
    let moved = test.temp.path().join("Moved");
    for folder in [&old, &copy] {
        fs::write(folder.join("main.tex"), "Always retained")?;
    }
    let editor = Editor::open(&test, &old).await?;
    let state = PathBuf::from(editor.hello["projectState"].as_str().unwrap());
    let seq = editor.hello["status"]["seq"].clone();
    editor.stop().await?;
    // The automatic agent may still be closing its file watcher and database.
    timeout(LIMIT, async {
        while coset_files::lock_exclusive(&coset::agent::agent_lock(&state)).is_err() {
            sleep(Duration::from_millis(40)).await;
        }
    })
    .await?;
    fs::rename(&old, &moved)?;
    for (folder, success) in [(&copy, false), (&moved, true), (&moved, true)] {
        let out = timeout(LIMIT, test.command("relink").arg(&old).arg(folder).output()).await??;
        assert_eq!(
            out.status.success(),
            success,
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
    let reopened = Editor::open(&test, &moved).await?;
    assert_eq!(reopened.hello["status"]["seq"], seq);
    assert!(!state.try_exists()?);
    assert_eq!(
        fs::read_to_string(copy.join("main.tex"))?,
        "Always retained"
    );
    reopened.stop().await
}
