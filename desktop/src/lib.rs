//! Shared headless desktop session. One owner on the editor thread.
//! In service mode the caller transports JSON lines and the folder agent
//! handles disk projection. The opt-in local host saves existing sources
//! directly. Both paths use the same journal before returning edits.
mod batch;
mod group;
mod history;
mod journal;
#[cfg(feature = "local-folder")]
mod local;
mod native;

use anyhow::{bail, ensure, Context, Result};
use coset_core::{decode, editor, Replica};
use history::{length, span, History, Inverse, Step};
use journal::Journal;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::Path;

fn field<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key].as_str().with_context(|| format!("Missing {key}"))
}

#[derive(Default)]
pub struct Session {
    #[cfg(feature = "local-folder")]
    local: Option<local::Folder>,
    doc: Replica,
    journal: Option<Journal>,
    branch: String,
    status: Value,
    histories: BTreeMap<String, History>,
    failed: bool,
}

fn writer(status: &Value) -> Result<Option<&str>> {
    match status["sync"]["mode"].as_str() {
        Some("local") => Ok(None),
        Some("project") => {
            let name = field(&status["sync"], "username")?;
            ensure!(!name.is_empty(), "Missing project username.");
            Ok(Some(name))
        }
        _ => bail!("Unknown project access mode"),
    }
}

fn reviewer_action(op: &str) -> bool {
    matches!(op, "track" | "trackFiles" | "propose" | "replySuggestion")
}

impl Session {
    fn replay(doc: &mut Replica, pending: &[Value]) -> Result<()> {
        for change in pending {
            doc.receive(&decode(field(change, "data")?)?)?;
        }
        ensure!(
            !doc.missing_dependencies(),
            "Some edit history is missing. Keep the recovery files."
        );
        Ok(())
    }

    fn open(&mut self, hello: &Value) -> Result<Value> {
        ensure!(
            hello["type"] == "hello" && hello["version"] == 1,
            "Unsupported service"
        );
        let status = &hello["status"];
        let username = writer(status)?;
        let branch = field(&status["live"], "id")?.to_owned();
        let mut journal = Journal::open(Path::new(field(hello, "state")?), &branch)?;
        let mut doc = Replica::new();
        doc.receive(&decode(field(hello, "data")?)?)?;
        let pending = journal.pending()?;
        Self::replay(&mut doc, &pending)?;
        doc.set_writer(username)?;
        // A service restart is not a new paper. Preserve the local undo
        // actions, but never join typing across a reconnect or a user change.
        let mut histories = BTreeMap::new();
        if !self.failed
            && self
                .journal
                .as_ref()
                .is_some_and(|prior| prior.same_draft(&journal))
            && self.doc.writer() == username
            && self.status["sync"]["reviewer"] == status["sync"]["reviewer"]
        {
            histories = std::mem::take(&mut self.histories);
            for history in histories.values_mut() {
                history.split();
            }
        }
        *self = Self {
            histories,
            doc,
            journal: Some(journal),
            branch,
            status: status.clone(),
            ..Self::default()
        };
        Ok(json!({"pending":pending}))
    }

    fn check(&self, op: &str) -> Result<()> {
        ensure!(
            self.status["checkoutBlocked"] != true && self.status["switchPending"] != true,
            "Return to the project's checkout before editing."
        );
        ensure!(
            self.status["sync"]["reviewer"] != true || reviewer_action(op),
            "Reviewers can suggest changes and comment."
        );
        Ok(())
    }

    fn change(&mut self, command: &Value) -> Result<Value> {
        let op = field(command, "op")?;
        self.check(op)?;
        ensure!(
            matches!(
                op,
                "track"
                    | "propose"
                    | "trackFiles"
                    | "editFiles"
                    | "replySuggestion"
                    | "closeSuggestion"
                    | "acceptSuggestion"
                    | "reopenSuggestion"
                    | "reattachComment"
                    | "create"
                    | "rename"
                    | "delete"
                    | "setBuildSettings"
                    | "batchEdit"
            ),
            "Unknown edit command"
        );
        // A structural edit must pass the same checks as a file selected
        // through the Mac editor. Validate before mutating the live replica.
        if matches!(op, "create" | "rename" | "delete") {
            let asset = if op == "create" {
                let body = command["text"].as_str().unwrap_or_default();
                ensure!(
                    body.len() <= 4 * 1024 * 1024 && !body.contains('\0'),
                    "Use UTF-8 source up to 4 MiB."
                );
                false
            } else {
                let id = field(command, "id")?;
                let file = self
                    .doc
                    .entries()?
                    .into_iter()
                    .find(|f| f.id == id)
                    .context("That file is no longer available.")?;
                let policy = coset_core::paths::Policy::parse(
                    self.status["rules"].as_str().unwrap_or_default(),
                )?;
                ensure!(
                    policy.allowed(&file.path) && coset_files::check_path(&file.path).is_ok(),
                    "That file is excluded from this project."
                );
                !file.is_text()
            };
            if op != "delete" {
                coset_files::check_path(field(command, "path")?)?;
                editor::handle(
                    &mut self.doc,
                    &json!({"op":"checkPath","path":command["path"],
                    "asset":asset,"rules":self.status["rules"]}),
                )?;
            }
        }
        let output = editor::handle(&mut self.doc, command)?;
        if !field(&output, "data")?.is_empty() {
            self.failed = true;
            self.journal
                .as_mut()
                .context("Missing recovery journal")?
                .remember(&self.branch, &output)?;
            self.failed = false;
        }
        Ok(output)
    }

    fn threads(&mut self, id: &str, threads: &[Value]) -> Result<BTreeMap<String, Value>> {
        if threads.is_empty() {
            return Ok(BTreeMap::new());
        }
        let result = editor::handle(
            &mut self.doc,
            &json!({"op":"listSuggestions","files":[id],"threads":threads}),
        )?;
        let rows = result["items"]
            .as_array()
            .context("Missing discussion list")?;
        rows.iter()
            .map(|row| Ok((field(row, "id")?.to_owned(), row.clone())))
            .collect()
    }

    fn track(&mut self, cmd: &Value, replay: Option<bool>) -> Result<Value> {
        let op = field(cmd, "op")?;
        self.check(op)?;
        let id = field(cmd, "id")?;
        let mut command = cmd.clone();
        let requests = if op == "trackFiles" {
            let time = cmd["time"].clone();
            let files = command["files"].as_array_mut().context("Missing files")?;
            ensure!(
                !files.is_empty()
                    && files.len() <= 512
                    && files.iter().any(|entry| entry["id"] == id),
                "Select an edited source first."
            );
            for group in files.iter_mut() {
                field(group, "id")?;
                group["time"] = time.clone();
            }
            files.as_slice()
        } else {
            std::slice::from_ref(cmd)
        };
        let mut actions = Vec::new();
        for group in requests {
            let file = field(group, "id")?;
            let edits = group["edits"].as_array().context("Missing changes")?;
            let names = edits
                .iter()
                .filter_map(|e| e.get("thread").cloned())
                .collect::<Vec<_>>();
            let old = self.threads(file, &names)?;
            for e in edits.iter().filter(|e| e["withdraw"] == true) {
                if let Some(row) = old.get(field(e, "thread")?) {
                    ensure!(
                        row["replies"] == json!([]) && row["proposal"]["note"]["text"] == "",
                        "Resolve the discussion before removing this suggestion."
                    );
                }
            }
            actions.push((file.to_owned(), edits.len(), old));
        }
        // The engine prepares every draft before writing any. The returned
        // IDs are in file and patch order, even across a withdrawal.
        let mut output = self.change(&command)?;
        self.failed = true;
        let mut keys = output["threads"]
            .as_array()
            .context("Missing thread IDs")?
            .as_slice();
        let mut inverse = Vec::new();
        for (file, count, old) in actions {
            ensure!(keys.len() >= count, "Missing thread IDs");
            let (names, rest) = keys.split_at(count);
            keys = rest;
            let new = self.threads(&file, names)?;
            for name in names {
                let key = name.as_str().context("Missing thread ID")?;
                let mut item = match old.get(key).filter(|row| row["state"] == "open") {
                    Some(row) => {
                        let p = &row["proposal"];
                        json!({"a":p["a"],"b":p["b"],"original":p["original"],"replacement":p["replacement"], "prior":row["version"]})
                    }
                    None => json!({"withdraw":true,"prior":"withdrawn"}),
                };
                item["file"] = json!(file);
                item["thread"] = name.clone();
                item["version"] = new
                    .get(key)
                    .filter(|row| row["state"] == "open")
                    .map(|r| r["version"].clone())
                    .unwrap_or(json!("withdrawn"));
                inverse.push(item);
            }
        }
        ensure!(keys.is_empty(), "Unexpected thread IDs");
        self.failed = false;
        let step = Step::Track {
            edits: inverse,
            group: cmd["group"].as_u64(),
            caret: cmd["caret"].as_u64().unwrap_or_default() as usize,
            other: cmd["after"].as_u64().unwrap_or_default() as usize,
        };
        let h = self.histories.entry(id.to_owned()).or_default();
        if let Some(redo) = replay {
            h.replayed(redo, step)
        } else {
            h.record(step)
        }
        output["caret"] = cmd["after"].clone();
        output["tracked"] = json!(true);
        Ok(output)
    }

    fn edit(&mut self, v: &Value, op: &str) -> Result<Value> {
        let id = field(v, "id")?;
        if op != "edit" {
            if let Some(h) = self.histories.get(id) {
                if let Some(Step::Batch(steps)) =
                    (if op == "undo" { &h.undo } else { &h.redo }).last()
                {
                    return self.replay_batch(id, op == "redo", steps.clone());
                }
                if let Some(Step::Track {
                    edits,
                    caret,
                    other,
                    ..
                }) = (if op == "undo" { &h.undo } else { &h.redo }).last()
                {
                    let mut groups: Vec<Value> = Vec::new();
                    for entry in edits {
                        let file = field(entry, "file")?;
                        if groups.last().is_none_or(|group| group["id"] != file) {
                            groups.push(json!({"id":file,"edits":[]}));
                        }
                        groups.last_mut().unwrap()["edits"]
                            .as_array_mut()
                            .unwrap()
                            .push(entry.clone());
                    }
                    let mut cmd = json!({"op":"trackFiles","id":id,"caret":other,"after":caret,"time":v["time"]});
                    if groups.len() == 1 {
                        cmd["op"] = json!("track");
                        cmd["edits"] = groups.pop().unwrap()["edits"].take();
                    } else {
                        cmd["files"] = Value::Array(groups);
                    }
                    return self.track(&cmd, Some(op == "redo"));
                }
            }
        }
        self.check(op)?;
        let history = self.histories.entry(id.to_owned()).or_default();
        let (start, before, after, group) = if op == "edit" {
            let at = usize::try_from(v["start"].as_u64().context("Missing edit position")?)?;
            let old = field(v, "before")?;
            let end = at
                .checked_add(length(old))
                .context("Edit outside document")?;
            ensure!(
                span(&self.doc.text(id)?, at, end)? == old,
                "The passage changed. Reload the current text before editing."
            );
            (
                at,
                old.to_owned(),
                field(v, "text")?.to_owned(),
                v["group"].as_u64(),
            )
        } else {
            let step = (if op == "undo" {
                &history.undo
            } else {
                &history.redo
            })
            .last()
            .context("No more edits")?;
            let Step::Text(step) = step else {
                bail!("The undo history changed.")
            };
            (
                step.locate(&self.doc, id)?,
                step.expected.clone(),
                step.replace.clone(),
                None,
            )
        };
        ensure!(before != after, "Empty edit");
        let join = group.is_some()
            && before.is_empty()
            && history.undo.last().is_some_and(|item| {
                let Step::Text(last) = item else {
                    return false;
                };
                last.group == group
                    && last.replace.is_empty()
                    && self.doc.resolve(id, &last.end).ok() == Some(start)
            });
        let mut output = editor::handle(
            &mut self.doc,
            &json!({
                "op":"edit","id":id,"start":start,"delete":length(&before),"text":after
            }),
        )?;
        self.failed = true;
        self.journal
            .as_mut()
            .context("Missing recovery journal")?
            .remember(&self.branch, &output)
            .context("Could not save an edit. Copy your text before reopening the project.")?;
        let next = start + length(&after);
        if op == "edit" {
            history.splice(start, length(&before), length(&after));
        }
        let step = Inverse {
            start: self.doc.mark(id, start)?,
            end: self.doc.mark(id, next)?,
            expected: after,
            replace: before,
            group,
        };
        if op == "undo" || op == "redo" {
            history.replayed(op == "redo", Step::Text(step));
        } else if let Some(Step::Text(last)) = history.undo.last_mut().filter(|_| join) {
            last.end = step.end;
            last.expected.push_str(&step.expected);
            history.redo.clear();
        } else {
            history.record(Step::Text(step));
        }
        self.failed = false;
        output["caret"] = json!(next);
        Ok(output)
    }

    pub fn handle(&mut self, v: &Value) -> Result<Value> {
        let op = field(v, "op")?;
        #[cfg(feature = "local-folder")]
        if self.local.is_some() || op == "openLocal" {
            return self.local_command(op, v);
        }
        self.command(op, v)
    }

    fn command(&mut self, op: &str, v: &Value) -> Result<Value> {
        if op == "open" {
            return self.open(&v["hello"]);
        }
        ensure!(
            self.journal.is_some() && !self.failed,
            "Reopen the project to continue."
        );
        match op {
            "status" => {
                let status = &v["status"];
                ensure!(
                    status["live"]["id"] == self.branch,
                    "The project changed. Reopen this folder."
                );
                let next = writer(status)?;
                if self.doc.writer() != next {
                    self.doc.set_writer(next)?;
                    for h in self.histories.values_mut() {
                        h.split();
                    }
                }
                self.status = status.clone();
                Ok(json!({}))
            }
            "ack" => {
                self.journal
                    .as_mut()
                    .unwrap()
                    .acknowledge(field(v, "branchID")?, field(v, "token")?)?;
                Ok(json!({}))
            }
            "edit" | "undo" | "redo" => self.edit(v, op),
            "apply" if matches!(v["command"]["op"].as_str(), Some("track" | "trackFiles")) => {
                self.track(&v["command"], None)
            }
            "apply"
                if matches!(
                    v["command"]["op"].as_str(),
                    Some("batchEdit" | "editFiles" | "acceptSuggestion")
                ) =>
            {
                self.batch(&v["command"], None)
            }
            "apply" => self.change(&v["command"]),
            "listSuggestions" | "checkPath" => editor::handle(&mut self.doc, v),
            "beginCommand" | "endCommand" => {
                let id = field(v, "id")?;
                let history = self.histories.entry(id.to_owned()).or_default();
                if op == "beginCommand" {
                    history.begin(&self.doc.text(id)?);
                } else {
                    history.finish(&self.doc, id)?;
                }
                Ok(json!({}))
            }
            "historyState" => {
                let h = self.histories.get(field(v, "id")?);
                Ok(
                    json!({"undo":h.is_some_and(|h|!h.undo.is_empty()),"redo":h.is_some_and(|h|!h.redo.is_empty())}),
                )
            }
            "entries" => editor::handle(
                &mut self.doc,
                &json!({"op":"entries","rules":self.status["rules"]}),
            ),
            "receive" => {
                let reply = editor::handle(&mut self.doc, v)?;
                // A typing burst may never extend across somebody else's edit.
                if reply["changed"] == true {
                    for h in self.histories.values_mut() {
                        h.split();
                    }
                }
                Ok(reply)
            }
            "text" | "mark" | "resolve" | "buildSettings" => editor::handle(&mut self.doc, v),
            _ => bail!("Unsupported session command"),
        }
    }
}

#[cfg(test)]
mod tests;
