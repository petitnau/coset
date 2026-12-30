//! One writer per project. Messages on the local, user-only connection are
//! JSON lines. The native app uses the same protocol as third-party editors.
use crate::branches::Packet;
use crate::disk::{mkdir_private, Workspace};
use crate::net::{Event, Input, Signal};
use crate::sharing::Sharing;
use crate::store::{Origin, ASSET, CHANGE};
use crate::transport::Listener;
use anyhow::{bail, ensure, Context, Result};
use coset_core::{decode, digest, editor, encode, uid};
use coset_files::public_path;
use futures_util::{SinkExt, StreamExt};
use notify::{RecursiveMode, Watcher};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::{interval, Instant};
use tokio_util::codec::{Framed, LinesCodec};

pub const LINE_LIMIT: usize = 96 * 1024 * 1024;
type Outbox = mpsc::Sender<Arc<String>>;
type Clients = BTreeMap<String, Outbox>;
pub struct Paths {
    pub root: PathBuf,
    pub home: PathBuf,
    pub socket: PathBuf,
}
pub fn state_dir() -> Result<PathBuf> {
    #[cfg(any(unix, test, feature = "loopback-tests"))]
    if let Some(custom) = std::env::var_os("COSET_HOME") {
        return Ok(custom.into());
    }
    #[cfg(windows)]
    {
        let home = std::env::var_os("LOCALAPPDATA")
            .context("Missing Windows local application data folder.")?;
        Ok(PathBuf::from(home).join("Coset"))
    }
    #[cfg(unix)]
    {
        let home = PathBuf::from(std::env::var_os("HOME").context("No home directory")?);
        Ok(if cfg!(target_os = "macos") {
            home.join("Library/Application Support/Coset")
        } else {
            home.join(".local/share/coset")
        })
    }
}
impl Paths {
    pub fn new(folder: &Path) -> Result<Self> {
        let root = coset_files::project_root(folder)?;
        let home = project_state(&root)?;
        mkdir_private(&home)?;
        let stem = digest(home.as_os_str().as_encoded_bytes());
        #[cfg(unix)]
        let socket = {
            let sockets = PathBuf::from(format!("/tmp/coset-{}", unsafe { libc::geteuid() }));
            mkdir_private(&sockets)?;
            sockets.join(format!("{}.sock", &stem[..32]))
        };
        #[cfg(windows)]
        let socket = PathBuf::from(format!(r"\\.\pipe\coset-{}", &stem[..32]));
        Ok(Self { root, home, socket })
    }
}
fn project_state(root: &Path) -> Result<PathBuf> {
    let base = state_dir()?;
    #[cfg(windows)]
    let base = {
        let base = coset_files::state_base(&base, root)?;
        mkdir_private(&base.join("Projects"))?;
        base
    };
    Ok(coset_files::project_state(&base, root))
}

/// NTFS cannot rename a directory while we have a child file locked.
/// Keep the path lock alongside the Windows database so it stays held for
/// the entire move. The separate physical-folder lock covers the new path.
pub fn agent_lock(home: &Path) -> PathBuf {
    #[cfg(windows)]
    return home.with_extension("lock");
    #[cfg(unix)]
    home.join("agent.lock")
}

/// The offline desktop can have uncommitted edits before the project
/// acquires a service database. Never claim that folder out from under it.
#[cfg(windows)]
fn lock_desktop(root: &Path) -> Result<fs::File> {
    let base = coset_files::state_base(&state_dir()?, root)?;
    let (home, lock) = coset_files::lock_folder(&base, coset_files::folder_id(root)?)?;
    let outbox = home.join("Outbox");
    if outbox.try_exists()? {
        mkdir_private(&outbox)?;
        for entry in fs::read_dir(outbox)? {
            ensure!(entry?.path().extension().is_none_or(|e| e != "pending"),
                "Recover or discard the pending offline edits before opening this project in the folder service.");
        }
    }
    Ok(lock)
}

/// Retire the pre-1.0 menu option on upgrade. Never start a folder process,
/// follow a path from the monitor file, interrupt a writer, or change Pause.
/// A pre-1.0 service will exit on its own when its last client goes away.
#[cfg(unix)]
pub fn retire_legacy() -> Result<()> {
    use std::os::unix::fs::MetadataExt;
    let uid = unsafe { libc::geteuid() };
    let projects = state_dir()?.join("Projects");
    let Ok(meta) = projects.symlink_metadata() else {
        return Ok(());
    };
    ensure!(meta.is_dir() && meta.uid() == uid, "Unsafe project state");
    for item in fs::read_dir(projects)?.flatten() {
        let dir = item.path();
        let Ok(meta) = dir.symlink_metadata() else {
            continue;
        };
        if !meta.is_dir() || meta.uid() != uid {
            continue;
        }
        let monitor = dir.join("monitor.json");
        let Ok(metadata) = monitor.symlink_metadata() else {
            continue;
        };
        if !metadata.is_file()
            || metadata.uid() != uid
            || metadata.nlink() != 1
            || metadata.len() > 16384
        {
            continue;
        }
        let _ = retire_monitor(&dir, &monitor, uid);
    }
    Ok(())
}
#[cfg(unix)]
fn retire_monitor(dir: &Path, monitor: &Path, uid: u32) -> Result<()> {
    use std::io::{BufRead, BufReader, Read, Write};
    use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt};
    #[derive(serde::Deserialize)]
    struct Monitor {
        root: PathBuf,
        pid: u32,
    }
    #[derive(serde::Deserialize)]
    struct Greeting {
        root: PathBuf,
        status: Value,
    }
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(monitor)?;
    let entry: Monitor = serde_json::from_reader(file.take(16384))?;
    ensure!(
        entry.root.is_absolute() && project_state(&entry.root)? == dir,
        "Unknown old folder."
    );
    let home = PathBuf::from(format!("/tmp/coset-{uid}"));
    let meta = home.symlink_metadata()?;
    ensure!(
        meta.is_dir() && meta.uid() == uid && meta.mode() & 0o077 == 0,
        "Unsafe private socket directory."
    );
    let stem = digest(dir.as_os_str().as_encoded_bytes());
    let socket = home.join(format!("{}.sock", &stem[..32]));
    let meta = socket.symlink_metadata()?;
    ensure!(
        meta.file_type().is_socket() && meta.uid() == uid,
        "Unknown private service."
    );
    let link = std::os::unix::net::UnixStream::connect(&socket)?;
    link.set_read_timeout(Some(Duration::from_secs(3)))?;
    link.set_write_timeout(Some(Duration::from_secs(3)))?;
    let mut replies = BufReader::new(link);
    // Discard the document field while decoding. No filenames or project
    // content are written to the console or sent back to the editor.
    let hello: Greeting =
        serde_json::Deserializer::from_reader((&mut replies).take(LINE_LIMIT as u64))
            .into_iter()
            .next()
            .context("Missing service hello")??;
    ensure!(
        hello.root == entry.root
            && hello.status["pid"] == entry.pid
            && hello.status["diskVersion"].as_u64().is_some_and(|v| v < 13)
            && hello.status["sync"]["background"] == true,
        "No matching legacy helper."
    );
    writeln!(
        replies.get_mut(),
        "{}",
        json!({"op":"background","enabled":false,"rid":1})
    )?;
    for line in replies.lines().take(16) {
        let line = line?;
        if line.is_empty() {
            continue;
        }
        let reply: Value = serde_json::from_str(&line)?;
        if reply["rid"] == 1 {
            break;
        }
    }
    Ok(())
}

/// Relink only explicitly, on the same volume and inode. Moving the entire
/// private folder keeps held edits, reviews, recoveries and the outbox together.
pub fn relink(previous: &Path, folder: &Path) -> Result<()> {
    let root = coset_files::project_root(folder)?;
    #[cfg(windows)]
    coset_files::require_local(previous)?;
    // Foundation shortens /private/var and /private/tmp. The moved leaf
    // need not exist any more, so resolve its closest surviving ancestor.
    let original = previous
        .ancestors()
        .skip(1)
        .find_map(|dir| {
            let base = dir.canonicalize().ok()?;
            Some(base.join(previous.strip_prefix(dir).ok()?))
        })
        .context("Cannot locate the original project.")?;
    let previous = original.as_path();
    ensure!(
        previous.is_absolute() && root != previous,
        "Choose the moved folder."
    );
    let old = project_state(previous)?;
    let new = project_state(&root)?;
    ensure!(!new.starts_with(&root), "Choose a project folder.");
    // Retry an interrupted rename. Never move or merge a different database.
    let moved = !old.try_exists()?;
    let home = if moved { &new } else { &old };
    ensure!(
        home.join("replica.sqlite").is_file(),
        "No local history was found for this folder."
    );
    #[cfg(windows)]
    mkdir_private(home)?;
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(agent_lock(home))?;
    // The automatic agent keeps the socket open briefly after the last
    // window closes. Allow that grace period, without interrupting an
    // editor that still owns the project or opening a second writer.
    let deadline = Instant::now() + Duration::from_millis(1150);
    loop {
        match lock.try_lock() {
            Ok(()) => break,
            Err(fs::TryLockError::WouldBlock) if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(40));
            }
            Err(e) => return Err(e).context("Close the previous project window and try again."),
        }
    }
    // Take the locks in the same order as run(). The former writer may
    // still hold both locks during the short grace period for reopen.
    #[cfg(windows)]
    let _desktop = lock_desktop(&root)?;
    ensure!(
        home.join("replica.sqlite").is_file(),
        "The project location changed. Try again."
    );
    let store = crate::store::Store::open(home)?;
    ensure!(
        crate::disk::same_root(&store, &root)?,
        "Select the original moved folder. A copy can be opened as a new project."
    );
    let pinned: Value = store.get("root")?.context("Folder history unavailable.")?;
    let original = pinned
        .as_str()
        .or_else(|| pinned["liveRoot"].as_str())
        .or_else(|| pinned["reviewRoot"].as_str())
        .context("Unknown replica format")?;
    if moved && Path::new(original) == root {
        return Ok(());
    }
    ensure!(
        Path::new(original) == previous,
        "Unexpected project location."
    );
    if !moved {
        ensure!(
            !new.try_exists()?,
            "The destination already has its own history."
        );
        store.set("moving_to", &root)?;
        drop(store);
        crate::paper::rename_new(&old, &new)?;
    } else {
        ensure!(
            store.get::<PathBuf>("moving_to")? == Some(root.clone()),
            "Another project already uses this folder."
        );
        drop(store);
    }
    let store = crate::store::Store::open(&new)?;
    crate::disk::finish_move(&store, &root)?;
    Ok(())
}

enum Request {
    Attach(String, Outbox),
    Line(String, Value),
    Detach(String),
    Proposal(String, Value, Result<Value>),
}
async fn connection(
    socket: impl tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
    sender: mpsc::Sender<Request>,
) -> Result<()> {
    let key = uid();
    let (writer, mut output) = mpsc::channel::<Arc<String>>(128);
    sender.send(Request::Attach(key.clone(), writer)).await?;
    let (read, write) = tokio::io::split(socket);
    let mut messages = Framed::new(read, LinesCodec::new_with_max_length(LINE_LIMIT));
    let mut frames = Framed::new(write, LinesCodec::new_with_max_length(LINE_LIMIT));
    let result = async {
        loop {
            tokio::select! {
                line=messages.next()=>{
                    let Some(line)=line else{break};
                    let line = line?;
                    #[cfg(windows)]
                    if line == crate::transport::END { break }
                    let value:Value=serde_json::from_str(&line)?;
                    sender.send(Request::Line(key.clone(),value)).await?;
                }
                line=output.recv()=>{
                    let Some(line)=line else{break};
                    frames.send(line.as_str()).await?;
                }
            }
        }
        Ok(())
    }
    .await;
    // A client closes its write half after its last change and flush. Detach
    // is ordered behind those commands. Once the agent processes it, dropping
    // the sender closes the queue *after* all their receipts are available.
    // Keep the read half useful during shutdown without waiting indefinitely
    // for a client which has stopped reading altogether.
    let _ = sender.send(Request::Detach(key)).await;
    if result.is_ok() {
        let _ = tokio::time::timeout(Duration::from_secs(2), async {
            while let Some(line) = output.recv().await {
                if frames.send(line.as_str()).await.is_err() {
                    break;
                }
            }
        })
        .await;
    }
    result
}
fn multicast(clients: &mut Clients, value: Value, skip: Option<&str>) {
    let frame = Arc::new(value.to_string());
    clients.retain(|id, tx| Some(id.as_str()) == skip || tx.try_send(frame.clone()).is_ok());
}
fn send(clients: &mut Clients, who: &str, value: Value) {
    if let Some(c) = clients.get(who) {
        if c.try_send(Arc::new(value.to_string())).is_err() {
            clients.remove(who);
        }
    }
}
struct Agent {
    folder: Workspace,
    git: crate::shared_git::Sync,
    history: crate::history::Reader,
    reviews: Vec<Value>,
    sharing: Sharing,
    clients: Clients,
    last_disk: Instant,
    last_checkpoint: i64,
    disk_pending: Option<Instant>,
    alert: Option<String>,
    checkout_blocked: bool,
    last_status: Value,
    running: bool,
    last_activity: Instant,
}
impl Agent {
    fn hello(&self, snapshot: &[u8]) -> Result<Value> {
        let state = self.folder.draft_state();
        #[cfg(windows)]
        if state != self.folder.home {
            mkdir_private(&self.folder.home.join("Drafts"))?;
            mkdir_private(&state)?;
        }
        Ok(json!({"type":"hello","version":1,"data":encode(snapshot),
                "root":public_path(&self.folder.root)?,"state":public_path(&state)?,
                "projectState":public_path(&self.folder.home)?,"status":self.status()}))
    }

    fn status(&self) -> Value {
        json!({"type":"status","pid":std::process::id(),"sync":self.sharing.summary(&self.folder.store),"diskVersion":15,
               "sharedGit":self.git.status(&self.sharing,self.folder.store.branch_id()),
               "live":self.folder.store.branch_status().ok(),
               "switchPending":self.folder.switch_pending().unwrap_or(true),
               "disk":if self.alert.is_some(){"attention"}else if self.disk_pending.is_some(){"writing"}else{"saved"},
               "checkoutBlocked":self.checkout_blocked,"error":self.alert,"warnings":self.folder.warnings,"reviews":self.reviews,
               "rules":self.folder.rules(),"seq":self.folder.store.latest().unwrap_or(-1)})
    }
    fn notify(&mut self) {
        let s = self.status();
        if self.last_status != s {
            multicast(&mut self.clients, s.clone(), None);
            self.last_status = s;
        }
    }
    fn mark_dirty(&mut self) {
        if self.disk_pending.is_none() {
            self.disk_pending = Some(Instant::now());
            // A new hello or a status query can observe "writing" even
            // when the last broadcast was "saved". A watcher echo can
            // leave the sequence unchanged. Always send the next scan's
            // outcome so that those clients cannot stay stuck on Saving.
            self.last_status = Value::Null;
        }
    }
    fn publish(&mut self, bytes: &[u8], skip: Option<&str>) {
        if !bytes.is_empty() {
            multicast(
                &mut self.clients,
                json!({"type":"change","data":encode(bytes)}),
                skip,
            );
        }
        let _ = self.sharing.signal.send(Signal::Changed);
    }
    fn scan(&mut self) -> Result<()> {
        self.scan_approved(&BTreeMap::new())
    }
    fn scan_approved(&mut self, approved: &BTreeMap<String, String>) -> Result<()> {
        self.folder.doc.set_writer(self.sharing.username())?;
        self.last_disk = Instant::now();
        self.disk_pending = None;
        let mut seq = self.folder.store.latest()?;
        let result = self.folder.reconcile_approved(approved);
        let reviews = self.folder.reviews();
        // This is the single writer. Forward exactly the changes already
        // journaled by this scan, even if a later file failed to import.
        while let Some((at, data)) = self.folder.store.next_edit(seq)? {
            seq = at;
            self.publish(&data, None);
        }
        let result = result.and(reviews.map(|rows| self.reviews = rows));
        self.checkout_blocked = result.is_err() && self.folder.check_branch().is_err();
        self.alert = result.as_ref().err().map(|e| format!("{e:#}"));
        let latest = self.folder.store.latest()?;
        if latest - self.last_checkpoint >= 384 {
            self.folder.store.checkpoint(&mut self.folder.doc)?;
            self.last_checkpoint = latest;
        }
        self.notify();
        result
    }
    fn validate_review(&mut self, kind: u8, body: &[u8], user: &str) -> Result<()> {
        let (branch, delta) = if kind == CHANGE {
            ("", body)
        } else {
            match self.folder.store.packet(body)? {
                Packet::Edit { id, delta } => (id, delta),
                _ => bail!("Reviewers can only suggest changes and comment."),
            }
        };
        if branch == self.folder.store.branch_id() {
            self.folder.doc.check_review(delta, user)
        } else {
            let mut store = crate::store::Store::open(&self.folder.home)?;
            store.select_branch(branch)?;
            store.load()?.check_review(delta, user)
        }
    }
    fn incoming(&mut self, kind: u8, body: &[u8], epoch: &str) -> Result<()> {
        let store = &self.folder.store;
        if store.contains_packet(kind, &digest(body))? {
            return Ok(());
        }
        let active = store.branch_id();
        let edit = if kind == CHANGE {
            active.is_empty().then_some(body)
        } else {
            match store.packet(body)? {
                Packet::Asset => {
                    if self.folder.receive(ASSET, body, Some(epoch))? {
                        self.mark_dirty();
                    }
                    return Ok(());
                }
                Packet::Fork(_) => {
                    self.git.draft_arrived();
                    None
                }
                Packet::Edit { id, delta } => (id == active).then_some(delta),
            }
        };
        if let Some(delta) = edit {
            if self.folder.receive(CHANGE, delta, Some(epoch))? {
                self.publish(delta, None);
                self.mark_dirty();
            }
        } else {
            // Persist inactive edits before acknowledging them. They must
            // never pass through the open document, disk watcher or editor.
            self.folder
                .store
                .commit_packet(kind, body, Origin::Remote(epoch), &[])?;
            self.notify();
        }
        Ok(())
    }

    fn event(&mut self, event: Event) {
        if self.sharing.generation != event.generation {
            return;
        }
        match event.input {
            Input::GitHead(tag) => {
                self.sharing.git_head = tag;
                self.notify();
            }
            Input::AccessRemoved => {
                if self.sharing.access_removed(&self.folder.store).is_err() {
                    self.alert = Some(
                        "Access removed. Couldn’t save the connection status on this computer."
                            .to_owned(),
                    );
                }
                self.notify();
            }
            Input::Role(reviewer) => {
                if self.sharing.set_role(&self.folder.store, reviewer).is_err() {
                    self.alert = Some("Could not save your project role.".into());
                }
                self.notify();
            }
            Input::Received {
                kind,
                body,
                epoch,
                ack,
                review,
            } => {
                if let Some(user) = review {
                    if self.validate_review(kind, &body, &user).is_err() {
                        // A rejected reviewer record must not block later valid edits.
                        let _ = ack.send(Ok(false));
                        return;
                    }
                }
                let _ = ack.send(self.incoming(kind, &body, &epoch).map(|_| true));
            }
            Input::Presence(bytes) => {
                if let Ok(mut v) = serde_json::from_slice::<Value>(&bytes) {
                    let branch = v["liveBranch"].as_str().unwrap_or("");
                    if branch != self.folder.store.branch_id() {
                        // Other branches get a roster only. Never hand a cursor,
                        // selection or replacement hint to the wrong replica.
                        let cursor = if branch.is_empty() { &v } else { &v["cursor"] };
                        if let (Some(session), Some(name)) =
                            (cursor["session"].as_str(), v["name"].as_str())
                        {
                            multicast(
                                &mut self.clients,
                                json!({
                                    "type":"branchPresence","branchID":branch,
                                    "session":session, "name":name, "seq":cursor["seq"],
                                    "leave":cursor["leave"].as_bool().unwrap_or(false)
                                }),
                                None,
                            );
                        }
                        return;
                    }
                    if !self.folder.store.branch_id().is_empty() {
                        // The relay supplies the name, never trust the inner payload.
                        if !v["cursor"].is_object() {
                            return;
                        }
                        let name = v["name"].take();
                        v = v["cursor"].take();
                        v["name"] = name;
                    }
                    multicast(
                        &mut self.clients,
                        json!({"type":"presence","value":v}),
                        None,
                    );
                }
            }
            Input::Status {
                online,
                synced,
                note,
            } => {
                if let Some(v) = self.sharing.links.get_mut(event.slot) {
                    *v = json!({"online":online,"synced":synced,"note":note});
                }
                self.notify();
            }
        }
    }
    // A very short checkout can end before the next filesystem scan. Publish
    // the blocked status immediately so the editor knows to retry its durable
    // outbox when a clean scan clears the warning.
    fn check_checkout(&mut self) -> Result<()> {
        self.folder.check_branch().inspect_err(|err| {
            self.alert = Some(format!("{err:#}"));
            self.checkout_blocked = true;
            self.mark_dirty();
            self.notify();
        })
    }

    /// Simple plugins can submit guarded edits without linking a CRDT. The
    /// serialized event loop makes the compare and append one logical action.
    fn apply_edit(&mut self, v: &Value) -> Result<Value> {
        self.check_checkout()?;
        self.folder.doc.set_writer(self.sharing.username())?;
        let seq = self.folder.store.latest()?;
        let id = v["id"].as_str().unwrap_or("");
        let files = self.folder.doc.entries()?;
        let file = files.iter().find(|f| f.id == id);
        let restore = v["op"] == "restore";
        // A comparison can outlive an edit to a different chapter. A stamp
        // covers all concurrent live markers, including renames and deletion.
        if (restore || v["op"] == "dismiss") && v.get("stamp").is_some() {
            ensure!(
                v["seq"].as_i64().is_some_and(|s| s > 0 && s <= seq)
                    && file.is_some_and(|f| v["stamp"] == f.revision),
                "The file changed during review. Compare it again."
            );
        } else {
            ensure!(
                v["seq"].as_i64() == Some(seq),
                "Stale or missing seq. Read the file again before editing."
            );
        }
        let reviewed = if restore || v["op"] == "dismiss" {
            v["review"].as_str()
        } else {
            None
        };
        if v["op"] == "dismiss" {
            self.folder
                .dismiss(id, reviewed.context("Missing review")?)?;
            self.reviews = self.folder.reviews()?;
            self.notify();
            return Ok(json!({"seq":seq}));
        }
        if v["op"] != "create" {
            let f = file.context("File no longer exists")?;
            ensure!(
                self.folder.file_is_allowed(&f.path),
                "File excluded on this device"
            );
        }
        if v["op"] == "rename" || v["op"] == "create" {
            let path = v["path"].as_str().context("Missing path")?;
            ensure!(
                self.folder.file_is_allowed(path),
                "Unsupported or excluded path"
            );
            ensure!(
                coset_core::paths::file_type(path) == Some(file.is_some_and(|f| !f.is_text())),
                "File type mismatch"
            );
        }
        if v["op"] == "edit" || v["op"] == "create" {
            let text = v["text"].as_str().unwrap_or("");
            ensure!(
                text.len() <= 4 * 1024 * 1024 && !text.contains('\0'),
                "Only UTF-8 source up to 4 MiB is accepted"
            );
            if v["op"] == "edit" {
                let current = self.folder.doc.text(id)?;
                let start = v["start"].as_u64().context("Missing start")? as usize;
                let end = start
                    .checked_add(v["delete"].as_u64().context("Missing delete")? as usize)
                    .context("Invalid edit")?;
                let mut count = 0;
                let mut valid = false;
                for ch in current.chars() {
                    if count == start {
                        valid = true
                    }
                    if count >= end {
                        break;
                    }
                    count += ch.len_utf16();
                }
                ensure!(
                    (valid || count == start) && count == end,
                    "Range must be on UTF-16 character boundaries"
                );
            }
        }
        let batch;
        let command = if restore {
            ensure!(
                file.is_some_and(|f| f.is_text()),
                "Select a source file to restore."
            );
            if let Some(token) = reviewed {
                self.folder.review(id, token)?;
            }
            batch = json!({"op":"batchEdit","id":id,"edits":v["edits"],"restoring":true});
            &batch
        } else {
            v
        };
        let result = (|| -> Result<(Value, Vec<u8>)> {
            let response = editor::handle(&mut self.folder.doc, command)?;
            let bytes = decode(response["data"].as_str().context("Missing delta")?)?;
            self.folder.validate()?;
            if !bytes.is_empty() {
                self.folder.store.commit_event(
                    CHANGE,
                    &bytes,
                    if restore {
                        Origin::Restore(reviewed)
                    } else {
                        Origin::Local
                    },
                    &[],
                )?;
            }
            Ok((response, bytes))
        })();
        let (response, bytes) = match result {
            Ok(data) => data,
            Err(error) => {
                self.folder.doc = self.folder.store.load()?;
                return Err(error);
            }
        };
        if !bytes.is_empty() {
            self.publish(&bytes, None);
            self.mark_dirty();
            if reviewed.is_some() {
                self.reviews = self.folder.reviews()?;
                self.notify();
            }
        }
        Ok(json!({"id":response["id"],"seq":self.folder.store.latest()?}))
    }
    /// A named version is a metadata-only change. Restoring a historical
    /// file creates one ordinary edit on top of the current graph.
    fn apply_version(&mut self, v: &Value) -> Result<Value> {
        self.scan()?;
        self.folder.doc.set_writer(self.sharing.username())?;
        let naming = v["op"] == "nameVersion";
        let version = if naming && v.get("version").is_none() {
            self.folder.doc.version()
        } else {
            crate::timeline::version(v)?
        };
        let (bytes, origin) = if naming {
            let name = v["name"].as_str().context("Choose a version name.")?;
            (
                self.folder.doc.bookmark(version.clone(), name)?,
                Origin::Local,
            )
        } else {
            let id = v["id"].as_str().context("Missing file ID")?;
            let old = self
                .folder
                .doc
                .entries_at(&version)?
                .into_iter()
                .find(|f| f.id == id)
                .context("This file did not exist in that version.")?;
            ensure!(
                self.folder.file_is_allowed(&old.path),
                "That path is excluded on this computer."
            );
            let latest = self.folder.store.latest()?;
            let now = self.folder.doc.entries()?.into_iter().find(|f| f.id == id);
            if let Some(file) = &now {
                ensure!(
                    self.folder.file_is_allowed(&file.path),
                    "That path is excluded on this computer."
                );
                ensure!(
                    v["stamp"] == file.revision
                        && v["seq"].as_i64().is_some_and(|s| s > 0 && s <= latest),
                    "The file changed during review. Compare it again."
                );
            } else {
                ensure!(
                    v["stamp"].as_str() == Some("") && v["seq"].as_i64() == Some(latest),
                    "The project changed. Compare it again before bringing back this file."
                );
            }
            if let Some(hash) = &old.blob {
                let bytes = self
                    .folder
                    .store
                    .asset(hash)?
                    .context("Waiting for the previous asset to sync.")?;
                ensure!(digest(&bytes) == *hash, "Could not verify the old asset.");
            }
            (
                self.folder.doc.restore_file(&old, &version)?,
                Origin::Restore(None),
            )
        };
        ensure!(
            !bytes.is_empty() && self.folder.record(CHANGE, &bytes, origin)?,
            "No new version was saved."
        );
        self.publish(&bytes, None);
        self.mark_dirty();
        Ok(json!({"seq":self.folder.store.latest()?, "version":version}))
    }

    fn switch_branch(&mut self, op: &str, v: &Value) -> Result<Value> {
        let parent = self.folder.store.branch_id().to_owned();
        ensure!(
            self.clients.len() == 1,
            "Close other editors connected to this folder before switching live branches."
        );
        let result = if op == "retryBranch" {
            self.folder.recover_switch()
        } else {
            self.scan()?;
            let (to, create) = if op == "createBranch" {
                if self.git.enabled() {
                    let oid = crate::disk::local_git::reference(&self.folder.root, "HEAD")?
                        .context("Missing the current Git commit.")?;
                    self.git.check_parents(&self.sharing, &[(&parent, &oid)])?;
                }
                (
                    "",
                    Some(
                        v["name"]
                            .as_str()
                            .context("Enter a name for the new live branch.")?,
                    ),
                )
            } else {
                (v["to"].as_str().context("Choose a live branch.")?, None)
            };
            self.folder.switch_live(to, create, self.sharing.username())
        };
        if let Err(error) = result {
            if self.folder.switch_pending().unwrap_or(true) {
                self.alert = Some(format!("{error:#}"));
                self.checkout_blocked = true;
                self.notify();
            }
            return Err(error);
        }
        if op == "createBranch" && self.git.enabled() {
            let outcome = (|| -> Result<()> {
                let oid = crate::disk::local_git::reference(&self.folder.root, "HEAD")?
                    .context("Missing new Git branch.")?;
                self.git.advanced(
                    &self.folder,
                    &self.sharing,
                    self.folder.store.branch_id(),
                    &parent,
                    &oid,
                )
            })();
            if let Err(e) = outcome {
                self.git.fail(e);
            }
        }
        self.history = crate::history::Reader::default();
        // The switch has already committed. Cache the exact snapshot sent
        // to the editor so returning to this branch needs only its new edits.
        // A cache write failure must not turn a completed switch into an error.
        let snapshot = self.folder.doc.snapshot();
        self.last_checkpoint = if self.folder.doc.missing_dependencies() {
            0
        } else {
            self.folder
                .store
                .save_checkpoint(&snapshot)
                .unwrap_or_else(|e| {
                    eprintln!("Could not cache local branch after switching: {e}");
                    0
                })
        };
        self.reviews.clear();
        self.alert = None;
        self.checkout_blocked = false;
        let _ = self.sharing.signal.send(Signal::Changed);
        // The reply carries a new snapshot. Never multicast a delta between
        // branches, even if they happen to have identical current contents.
        self.mark_dirty();
        self.hello(&snapshot)
    }

    async fn command(&mut self, from: &str, v: &Value) -> Result<Value> {
        let op = v["op"].as_str().context("Missing operation")?;
        match op {
            "status" => Ok(self.status()),
            "mergeAsset" => {
                let bytes = crate::merge::verified_asset(
                    &self.folder.store,
                    v["hash"].as_str().context("Missing figure.")?,
                )?;
                Ok(json!({"data":encode(&bytes)}))
            }
            "createBranch" | "switchBranch" | "retryBranch" => self.switch_branch(op, v),
            "pullGit" => self.pull_git(v),
            "previewGitShare" | "shareGit" | "retryGit" | "followGit" | "commitGit"
            | "previewGitUpdate" | "applyGitUpdate" => {
                if op == "commitGit" || op == "shareGit" {
                    self.scan()?;
                    ensure!(
                        self.reviews.is_empty(),
                        "Review outside changes before sharing commits."
                    );
                }
                let reply = self.git.command(&self.folder, &self.sharing, op, v);
                self.notify();
                reply
            }
            "paperExtras" => {
                if self.checkout_blocked {
                    return Ok(json!({"files":[]}));
                }
                let policy = coset_core::paths::Policy::parse(self.folder.rules())?;
                let root = self.folder.root.clone();
                let files =
                    tokio::task::spawn_blocking(move || crate::paper::extras(&root, &policy))
                        .await??;
                Ok(json!({"files":files}))
            }
            "files" => {
                let mut files = self.folder.doc.entries()?;
                files.retain(|f| self.folder.file_is_allowed(&f.path));
                Ok(json!({"seq":self.folder.store.latest()?,"files":files}))
            }
            "snapshot" => Ok(json!({"data":encode(&self.folder.doc.snapshot())})),
            "text" | "mark" | "resolve" => {
                let id = v["id"].as_str().context("Missing file ID")?;
                let stamp = self
                    .folder
                    .doc
                    .entries()?
                    .into_iter()
                    .find(|f| f.id == id && self.folder.file_is_allowed(&f.path))
                    .context("No such file in this project")?
                    .revision;
                let mut reply = editor::handle(&mut self.folder.doc, v)?;
                reply["seq"] = json!(self.folder.store.latest()?);
                if op == "text" {
                    reply["stamp"] = json!(stamp);
                }
                Ok(reply)
            }
            "edit" | "create" | "rename" | "delete" => self.apply_edit(v),
            "addSelected" => {
                self.scan()?;
                let bytes = self.folder.add_selected(
                    v["path"].as_str().context("Missing filename.")?,
                    &decode(v["data"].as_str().context("Missing selected file.")?)?,
                )?;
                self.publish(&bytes, None);
                self.mark_dirty();
                Ok(json!({}))
            }
            "compareExternal" => {
                self.scan()?;
                self.folder.external_comparison(v)
            }
            "resolveExternal" => {
                self.scan()?;
                self.folder.check_outbox(self.folder.store.branch_id())?;
                let bytes = self.folder.resolve_external(v)?;
                if !bytes.is_empty() {
                    self.publish(&bytes, None);
                }
                // The decision is durable. A later disk error cannot roll
                // it back or authorize the same token a second time.
                let warning = self.scan().err().map(|e| format!("{e:#}"));
                Ok(json!({"status":self.status(), "warning":warning}))
            }
            "review" => self.folder.review(
                v["id"].as_str().context("Missing file ID")?,
                v["review"].as_str().context("Missing review")?,
            ),
            "nameVersion" | "restoreFile" => self.apply_version(v),
            "restore" | "dismiss" => {
                // Include unsampled disk writes in the version check.
                self.scan()?;
                self.apply_edit(v)
            }
            "presence" => {
                let branch = self.folder.store.branch_id();
                let data = if branch.is_empty() {
                    serde_json::to_vec(&v["value"])?
                } else {
                    // Legacy clients ignore presence messages without a session.
                    serde_json::to_vec(&json!({"liveBranch":branch,"cursor":v["value"]}))?
                };
                ensure!(data.len() <= 4096, "Presence too large");
                let _ = self.sharing.signal.send(Signal::Presence(data));
                multicast(
                    &mut self.clients,
                    json!({"type":"presence","value":v["value"]}),
                    Some(from),
                );
                Ok(json!({}))
            }
            "change" => {
                self.check_checkout()?;
                let data = decode(v["data"].as_str().context("Missing edit data")?)?;
                let token = digest(&data);
                if let Some(expected) = v["token"].as_str() {
                    ensure!(token == expected, "Corrupt edit")
                }
                if self.sharing.reviewer() && !data.is_empty() {
                    let user = self
                        .sharing
                        .username()
                        .context("Review account unavailable.")?;
                    self.folder.doc.check_review(&data, user)?;
                }
                if !data.is_empty() && self.folder.receive(CHANGE, &data, None)? {
                    self.publish(&data, Some(from));
                    self.mark_dirty();
                    // A change receipt confirms the journal, not the
                    // working file. Advertise the first pending write.
                    if self.last_status.is_null() {
                        self.notify();
                    }
                }
                Ok(json!({"token":token}))
            }
            "flush" => {
                self.scan()?;
                Ok(self.status())
            }
            "prepareShare" => {
                self.scan()?;
                self.folder.ensure_shareable()?;
                ensure!(
                    self.reviews.is_empty(),
                    "Review outside changes before sharing."
                );
                self.sharing.prepare(&self.folder, v)
            }
            "attach" | "publish" | "pause" | "resume" | "disconnect" => {
                if op == "publish" {
                    self.scan()?;
                    self.folder.ensure_shareable()?;
                    ensure!(
                        self.reviews.is_empty(),
                        "Review outside changes before sharing."
                    );
                }
                if op == "attach" {
                    self.scan()?;
                    if self.sharing.config.is_none() {
                        ensure!(
                            fs::read_dir(&self.folder.root)?
                                .all(|e| e.is_ok_and(|e| e.file_name() == ".DS_Store")),
                            "Choose an empty folder for a shared project."
                        );
                    }
                }
                let fresh = op == "attach"
                    && self.sharing.config.is_none()
                    && self.folder.git_head()?.is_none();
                let value = self.sharing.configure(&self.folder, v).await?;
                if let Err(e) = self.git.load(&self.folder, &self.sharing, fresh) {
                    self.git.fail(e);
                }
                self.notify();
                Ok(value)
            }
            "stop" => {
                let _ = self.scan();
                self.running = false;
                Ok(json!({}))
            }
            _ => bail!("Unknown operation {op}"),
        }
    }
    fn pull_git(&mut self, v: &Value) -> Result<Value> {
        let pull: crate::disk::local_git::Pull = serde_json::from_value(v.clone())?;
        self.scan()?;
        self.folder.check_outbox(self.folder.store.branch_id())?;
        ensure!(
            v["seq"] == self.folder.store.latest()? && !self.folder.switch_pending()?,
            "The live draft changed. Fetch and review the incoming commits again."
        );
        ensure!(
            self.reviews.is_empty() && self.folder.warnings.is_empty(),
            "Review external saves and file warnings before pulling."
        );
        ensure!(
            self.sharing.config.is_none()
                || self.sharing.summary(&self.folder.store)["synced"] == true,
            "Wait for the shared project to finish syncing before pulling."
        );
        self.git.check_parents(
            &self.sharing,
            &[(
                self.folder.store.branch_id(),
                v["head"].as_str().unwrap_or_default(),
            )],
        )?;
        let approved = pull.apply(&self.folder)?;
        // HEAD already moved. Surface any import problem separately so the
        // user knows to check the folder instead of retrying the Git command.
        let warning = match self.scan_approved(&approved) {
            Err(error) => Some(format!(
                "Git advanced, but Coset couldn’t import every file. {error:#}"
            )),
            Ok(()) if !self.reviews.is_empty() || !self.folder.warnings.is_empty() => {
                Some("Git advanced. Review files that need attention in Coset.".to_owned())
            }
            Ok(()) => None,
        };
        if let Err(e) = self.git.advanced(
            &self.folder,
            &self.sharing,
            self.folder.store.branch_id(),
            v["head"].as_str().unwrap_or_default(),
            v["tip"].as_str().unwrap_or_default(),
        ) {
            self.git.fail(e);
        }
        self.notify();
        Ok(json!({"status":self.status(), "warning":warning}))
    }

    // Runs on the sole folder writer. The history worker may have run for
    // several seconds. Include unsampled external saves, compare both live
    // tips and only then journal the worker's ordinary tracked suggestion.
    fn publish_passage(&mut self, plan: Value) -> Result<Value> {
        use crate::comparison::STALE;
        ensure!(
            plan["parent"] == self.folder.store.branch_id() && !self.folder.switch_pending()?,
            STALE
        );
        self.scan()?;
        let child = plan["from"].as_str().context(STALE)?;
        ensure!(
            plan["username"] == json!(self.sharing.username())
                && plan["rules"] == self.folder.rules()
                && plan["heads"] == json!(self.folder.doc.version())
                && plan["lastEdit"] == self.folder.store.last_edit(child)?,
            STALE
        );
        let bytes = decode(plan["data"].as_str().context(STALE)?)?;
        ensure!(self.folder.receive(CHANGE, &bytes, None)?, STALE);
        self.publish(&bytes, None);
        self.notify();
        Ok(json!({"thread":plan["thread"],"id":plan["id"]}))
    }

    fn publish_merge(&mut self, plan: Value) -> Result<Value> {
        use crate::merge::STALE;
        ensure!(
            plan["active"] == self.folder.store.branch_id() && !self.folder.switch_pending()?,
            STALE
        );
        self.scan()?;
        let from = plan["from"].as_str().context(STALE)?;
        let to = plan["to"].as_str().context(STALE)?;
        let here = to == self.folder.store.branch_id();
        self.folder.check_outbox(from)?;
        if from != to {
            self.folder.check_outbox(to)?;
        }
        ensure!(
            plan["username"] == json!(self.sharing.username())
                && plan["rules"] == self.folder.rules()
                && plan["a"] == self.folder.store.last_edit(from)?
                && plan["b"] == self.folder.store.last_edit(to)?,
            STALE
        );
        ensure!(
            self.reviews.is_empty() && self.folder.warnings.is_empty(),
            "Review external saves and file warnings before merging."
        );
        ensure!(
            self.sharing.config.is_none()
                || self.sharing.summary(&self.folder.store)["synced"] == true,
            "The shared project needs to finish syncing before merging."
        );
        let bytes = decode(plan["data"].as_str().context(STALE)?)?;
        if let Some(tips) = plan["git"].get("tips") {
            self.git.check_parents(
                &self.sharing,
                &[
                    (from, tips["from"].as_str().context(STALE)?),
                    (to, tips["to"].as_str().context(STALE)?),
                ],
            )?;
        }
        let git = crate::merge::lock(&self.folder, &plan)?;
        if !bytes.is_empty() {
            if here {
                ensure!(self.folder.receive(CHANGE, &bytes, None)?, STALE);
                self.publish(&bytes, None);
                self.mark_dirty();
            } else {
                let store = &self.folder.store;
                let saved = if to.is_empty() {
                    store.commit_packet(CHANGE, &bytes, Origin::Local, &[])?
                } else {
                    store.commit_packet(
                        ASSET,
                        &store.wrap_edit_for(to, &bytes)?,
                        Origin::Local,
                        &[],
                    )?
                };
                ensure!(saved, STALE);
                let _ = self.sharing.signal.send(Signal::Changed);
            }
        }
        let mut result =
            json!({"seq":self.folder.store.latest()?,"live":!bytes.is_empty(),"to":to});
        if let Some(lock) = git {
            match lock.finish() {
                Ok(commit) => {
                    if let Err(e) = self.git.advanced(
                        &self.folder,
                        &self.sharing,
                        to,
                        plan["git"]["tips"]["to"].as_str().unwrap_or_default(),
                        &commit,
                    ) {
                        self.git.fail(e);
                    }
                    result["commit"] = json!(commit);
                    self.notify();
                }
                Err(e) if !bytes.is_empty() => {
                    result["warning"] = json!(format!(
                        "The live merge was saved. Check local Git before trying again. {e:#}"
                    ))
                }
                Err(e) => return Err(e),
            }
        }
        if here && !bytes.is_empty() {
            if let Err(e) = self.scan() {
                result["warning"] = json!(format!(
                    "The merge was saved. Check the project folder. {e:#}"
                ));
            }
        }
        self.notify();
        Ok(result)
    }

    async fn handle(&mut self, req: Request, inbox: &mpsc::Sender<Request>) {
        self.last_activity = Instant::now();
        match req {
            Request::Attach(id, tx) => {
                let snapshot = self.folder.doc.snapshot();
                match self.hello(&snapshot) {
                    Ok(hello) => {
                        let _ = tx.try_send(Arc::new(hello.to_string()));
                        self.clients.insert(id, tx);
                    }
                    Err(error) => {
                        let value = json!({"type":"error","error":format!("{error:#}")});
                        let _ = tx.try_send(Arc::new(value.to_string()));
                    }
                }
            }
            Request::Detach(id) => {
                self.clients.remove(&id);
            }
            Request::Proposal(id, mut reply, plan) => {
                if !self.clients.contains_key(&id) {
                    return;
                }
                let result = plan.and_then(|plan| {
                    if matches!(reply["op"].as_str(), Some("mergeBranches" | "revertMerge")) {
                        self.publish_merge(plan)
                    } else {
                        self.publish_passage(plan)
                    }
                });
                reply["ok"] = json!(result.is_ok());
                match result {
                    Ok(data) => reply["result"] = data,
                    Err(e) => reply["error"] = json!(format!("{e:#}")),
                }
                send(&mut self.clients, &id, reply);
            }
            Request::Line(id, mut v) => {
                if self.sharing.reviewer()
                    && ((v["op"] == "resolveExternal"
                        && !matches!(v["decision"].as_str(), Some("keep" | "suggest")))
                        || matches!(
                            v["op"].as_str(),
                            Some(
                                "createBranch"
                                    | "pullGit"
                                    | "shareGit"
                                    | "commitGit"
                                    | "edit"
                                    | "create"
                                    | "rename"
                                    | "delete"
                                    | "addSelected"
                                    | "nameVersion"
                                    | "restoreFile"
                                    | "restore"
                                    | "mergeBranches"
                                    | "revertMerge"
                                    | "suggestBranch"
                            )
                        ))
                {
                    send(
                        &mut self.clients,
                        &id,
                        json!({"type":"reply","op":v["op"],"rid":v["rid"],
                        "ok":false,"error":"Reviewers can only suggest changes and comment."}),
                    );
                    return;
                }
                // Legacy integrations only know the original draft. A delayed
                // edit, restore or cursor must never follow a branch switch.
                if !matches!(
                    v["op"].as_str(),
                    Some(
                        "status" | "stop" | "flush" | "pause" | "resume" | "disconnect" | "attach"
                    )
                ) && v["branchID"].as_str().unwrap_or("") != self.folder.store.branch_id()
                {
                    send(
                        &mut self.clients,
                        &id,
                        json!({"type":"reply","op":v["op"],"rid":v["rid"],
                        "ok":false,"error":"The live branch changed. Reopen this draft before continuing."}),
                    );
                    return;
                }
                if matches!(
                    v["op"].as_str(),
                    Some("previewMerge" | "mergeBranches" | "revertMerge")
                ) {
                    if let Err(e) = self.scan() {
                        send(
                            &mut self.clients,
                            &id,
                            json!({"type":"reply","op":v["op"],"rid":v["rid"],
                            "ok":false,"error":format!("{e:#}")}),
                        );
                        return;
                    }
                }
                if matches!(
                    v["op"].as_str(),
                    Some("suggestBranch" | "mergeBranches" | "revertMerge")
                ) {
                    v["username"] = json!(self.sharing.username());
                    let sender = inbox.clone();
                    let client = id.clone();
                    let mut reply = json!({"type":"reply","op":v["op"],"rid":v["rid"]});
                    let header = reply.clone();
                    if let Err(e) = self.history.submit(
                        &self.folder,
                        self.sharing.config.is_some(),
                        &v,
                        move |result| {
                            let _ = sender.blocking_send(Request::Proposal(client, header, result));
                        },
                    ) {
                        reply["ok"] = json!(false);
                        reply["error"] = json!(format!("{e:#}"));
                        send(&mut self.clients, &id, reply);
                    }
                    return;
                }
                if matches!(
                    v["op"].as_str(),
                    Some(
                        "compareBranch"
                            | "previewProjectShare"
                            | "previewMerge"
                            | "mergeGitAsset"
                            | "history"
                            | "revision"
                            | "blame"
                            | "timeline"
                            | "reviewPoint"
                            | "versionFiles"
                            | "versionFile"
                            | "versionAsset"
                            | "exportVersion"
                            | "exportLocalCopy"
                            | "stagePaper"
                    )
                ) {
                    let Some(client) = self.clients.get(&id).cloned() else {
                        return;
                    };
                    // Reserve space before queuing the read. A stalled client
                    // must not block other editors or lose a requested reply.
                    let Ok(slot) = client.try_reserve_owned() else {
                        self.clients.remove(&id);
                        return;
                    };
                    let header = json!({"type":"reply","op":v["op"],"rid":v["rid"]});
                    let mut reply = header.clone();
                    let result = self.history.submit(
                        &self.folder,
                        self.sharing.config.is_some(),
                        &v,
                        move |result| {
                            reply["ok"] = json!(result.is_ok());
                            match result {
                                Ok(data) => reply["result"] = data,
                                Err(e) => reply["error"] = json!(format!("{e:#}")),
                            }
                            slot.send(Arc::new(reply.to_string()));
                        },
                    );
                    if let Err(e) = result {
                        let mut reply = header;
                        reply["ok"] = json!(false);
                        reply["error"] = json!(format!("{e:#}"));
                        send(&mut self.clients, &id, reply);
                    }
                    return;
                }
                let result = self.command(&id, &v).await;
                if v["op"] != "presence" || result.is_err() || v.get("rid").is_some() {
                    let mut reply =
                        json!({"type":"reply","op":v["op"],"rid":v["rid"],"ok":result.is_ok()});
                    match result {
                        Ok(data) => reply["result"] = data,
                        Err(e) => reply["error"] = Value::String(format!("{e:#}")),
                    }
                    send(&mut self.clients, &id, reply);
                }
            }
        }
    }
}

pub async fn run(paths: Paths, stay: bool) -> Result<()> {
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(agent_lock(&paths.home))?;
    lock.try_lock()
        .context("Another Coset service is active for this folder")?;
    #[cfg(windows)]
    let _desktop = lock_desktop(&paths.root)?;
    let folder = Workspace::open(&paths.root, &paths.home)?;
    let (msg_tx, mut inbox) = mpsc::channel(256);
    let (event_tx, mut events) = mpsc::channel(192);
    let mut sharing = Sharing::new(event_tx);
    let last_checkpoint = folder.store.latest()?;
    #[cfg(unix)]
    let _ = fs::remove_file(&paths.socket);
    let listener = Listener::bind(&paths.socket)?;
    #[cfg(windows)]
    let mut listener = listener;
    #[cfg(unix)]
    fs::set_permissions(&paths.socket, fs::Permissions::from_mode(0o600))?;
    let restore = sharing.restore(&folder.store, &folder.home).await;
    let mut git = crate::shared_git::Sync::default();
    if let Err(e) = git
        .load(&folder, &sharing, false)
        .and_then(|_| crate::shared_git::Sync::recover(&folder))
    {
        git.fail(e);
    }
    let mut agent = Agent {
        folder,
        git,
        history: crate::history::Reader::default(),
        reviews: Vec::new(),
        clients: BTreeMap::new(),
        sharing,
        last_checkpoint,
        last_disk: Instant::now(),
        disk_pending: None,
        alert: None,
        checkout_blocked: false,
        last_status: Value::Null,
        running: true,
        last_activity: Instant::now(),
    };
    let _ = agent.scan();
    if let Err(e) = restore {
        agent
            .sharing
            .links
            .push(json!({"online":false,"synced":false,"note":format!("{e:#}")}));
    }
    let (fs_tx, mut dirty) = mpsc::channel::<()>(1);
    let mut watcher = notify::recommended_watcher(move |ev: notify::Result<notify::Event>| {
        if ev.is_ok_and(|e| !e.kind.is_access()) {
            let _ = fs_tx.try_send(());
        }
    })
    .ok();
    if let Some(w) = &mut watcher {
        let _ = w.watch(&paths.root, RecursiveMode::Recursive);
    }
    let mut hibernating = false;
    let mut tick = interval(Duration::from_millis(40));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    #[cfg(windows)]
    let mut terminate = tokio::signal::windows::ctrl_break()?;
    #[cfg(unix)]
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    while agent.running {
        tokio::select! {
            accepted=listener.accept()=>{
                let (socket,_)=accepted?;
                tokio::spawn(connection(socket,msg_tx.clone()));
            }
            Some(req)=inbox.recv()=>{
                if hibernating && matches!(req, Request::Attach(..)) {
                    agent.sharing.start(&paths.home).await;
                    hibernating = false;
                }
                agent.handle(req,&msg_tx).await;
                if !stay && agent.clients.is_empty() && !hibernating {
                    agent.sharing.idle().await;
                    hibernating = true;
                }
            },
            Some(event)=events.recv()=>agent.event(event),
            Some(_)=dirty.recv()=>agent.mark_dirty(),
            _=tick.tick()=>{
                if !hibernating && agent.git.tick(&agent.folder,&mut agent.sharing).await{
                    agent.notify();
                }
                if agent.disk_pending.is_some_and(|d|d.elapsed()>=Duration::from_millis(65))||agent.last_disk.elapsed()>=Duration::from_secs(3){
                    let _=agent.scan();
                }
                // A short socket grace period for immediate reopens. The
                // network link already stopped with the last client.
                if !stay && agent.clients.is_empty() && agent.last_activity.elapsed() >
                    if hibernating { Duration::from_millis(650) } else { Duration::from_secs(8) } {break}
            }
            _=terminate.recv()=>break,
            _=tokio::signal::ctrl_c()=>break,
        }
    }
    let _ = agent.scan();
    let _ = fs::remove_file(paths.home.join("monitor.json"));
    agent.folder.store.checkpoint(&mut agent.folder.doc)?;
    #[cfg(unix)]
    let _ = fs::remove_file(&paths.socket);
    // Give the per-client writer a chance to deliver the final local reply.
    tokio::time::sleep(Duration::from_millis(40)).await;
    Ok(())
}

#[cfg(test)]
mod transport_tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn receipts_survive_client_half_close() -> Result<()> {
        let (server, mut client) = tokio::io::duplex(16 * 1024);
        let (tx, mut rx) = mpsc::channel(8);
        let service = tokio::spawn(connection(server, tx));
        client
            .write_all(b"{\"op\":\"change\"}\n{\"op\":\"flush\"}\n")
            .await?;
        #[cfg(unix)]
        client.shutdown().await?;
        #[cfg(windows)]
        client
            .write_all(format!("{}\n", crate::transport::END).as_bytes())
            .await?;
        let Some(Request::Attach(id, replies)) = rx.recv().await else {
            panic!("no client")
        };
        // Delay both receipts until the reader has definitely observed EOF.
        for op in ["change", "flush"] {
            let Some(Request::Line(who, msg)) = rx.recv().await else {
                panic!("missing command")
            };
            assert_eq!(who, id);
            assert_eq!(msg["op"], op);
        }
        let Some(Request::Detach(who)) = rx.recv().await else {
            panic!("no EOF")
        };
        assert_eq!(who, id);
        for line in ["saved", "flushed"] {
            replies.send(Arc::new(line.to_owned())).await?;
        }
        drop(replies);
        let mut response = String::new();
        client.read_to_string(&mut response).await?;
        service.await??;
        assert_eq!(response, "saved\nflushed\n");
        Ok(())
    }
}
