//! Reviewer changes cross a separate authenticated record boundary. Check
//! the actual Automerge operations, including nested targets, before applying
//! a change. A message label or a comparison of visible text is insufficient.
use super::*;
use automerge::{
    legacy::{Key, ObjectId, OpId, OpType},
    Change,
};
use std::collections::HashMap;

const DENIED: &str = "Reviewers can only suggest changes and comment.";

fn target(obj: &ObjId) -> Result<ObjectId> {
    match obj {
        ObjId::Id(n, a, _) => Ok(ObjectId::Id(OpId::new(*n, a))),
        _ => bail!(DENIED),
    }
}

#[derive(Clone, Copy)]
enum Scope {
    File,
    Thread { own: bool, tracked: bool, new: bool },
    Draft,
}

impl Replica {
    /// A review action is exactly one self-contained change, even when it
    /// spans several files. No deferred operations or ordinary source edits.
    pub fn check_review(&mut self, data: &[u8], user: &str) -> Result<()> {
        ensure!(
            data.len() <= 8 * 1024 * 1024 && authorship::valid_username(user),
            DENIED
        );
        let change = Change::try_from(data).context(DENIED)?;
        ensure!(
            change.raw_bytes() == data || change.clone().bytes().as_ref() == data,
            DENIED
        );
        ensure!(
            authorship::name(change.actor_id()) == Some(user)
                && matches!(
                    change.message().map(String::as_str),
                    Some(history::SUGGEST | history::DISCUSS)
                ),
            DENIED
        );
        ensure!(
            change
                .deps()
                .iter()
                .all(|h| self.doc.get_change_meta_by_hash(h).is_some()),
            "Waiting for the earlier review changes."
        );
        if self.doc.get_change_meta_by_hash(&change.hash()).is_some() {
            return Ok(());
        }
        // Look up existing targets at the reviewer's causal base. Concurrent
        // changes to the status of a thread must not change this verdict.
        let mut before = self.doc.fork_at(change.deps())?;
        let mut scopes = HashMap::new();
        for id in before.keys(ROOT) {
            let Some((automerge::Value::Object(ObjType::Map), file)) =
                before.get(ROOT, id.as_str())?
            else {
                continue;
            };
            if before.get(&file, "body")?.is_none() {
                continue;
            }
            scopes.insert(target(&file)?, Scope::File);
            for name in before
                .keys(&file)
                .filter(|name| name.starts_with(PREFIX) || name.starts_with(TRACKED))
            {
                let Some((_, thread)) = before.get(&file, name.as_str())? else {
                    continue;
                };
                let tracked = name.starts_with(TRACKED);
                let owned = before
                    .get(&thread, "data")?
                    .and_then(|(v, _)| serde_json::from_str::<Proposal>(v.to_str()?).ok())
                    .is_some_and(|p| p.note.author == user);
                scopes.insert(
                    target(&thread)?,
                    Scope::Thread {
                        own: owned,
                        tracked,
                        new: false,
                    },
                );
                if owned && tracked {
                    if let Some((_, draft)) = before.get(&thread, "draft")? {
                        scopes.insert(target(&draft)?, Scope::Draft);
                    }
                }
            }
        }
        let decoded = change.decode();
        ensure!(!decoded.operations.is_empty(), DENIED);
        let mut created = Vec::new();
        for (index, op) in decoded.operations.iter().enumerate() {
            let scope = *scopes.get(&op.obj).context(DENIED)?;
            let id = ObjectId::Id(OpId::new(
                decoded
                    .start_op
                    .get()
                    .checked_add(index as u64)
                    .context(DENIED)?,
                change.actor_id(),
            ));
            match (scope, &op.key, &op.action) {
                (Scope::File, Key::Map(key), OpType::Make(ObjType::Map)) => {
                    let tracked = key.starts_with(TRACKED);
                    ensure!(
                        (tracked || key.starts_with(PREFIX))
                            && key.len() == PREFIX.len() + 22
                            && op.pred.is_empty()
                            && !op.insert,
                        DENIED
                    );
                    scopes.insert(
                        id.clone(),
                        Scope::Thread {
                            own: true,
                            tracked,
                            new: true,
                        },
                    );
                    created.push(id);
                }
                (
                    Scope::Thread {
                        own: true,
                        tracked: true,
                        new: true,
                    },
                    Key::Map(key),
                    OpType::Make(ObjType::Text),
                ) if key == "draft" => {
                    scopes.insert(id, Scope::Draft);
                }
                (
                    Scope::Thread {
                        own: true,
                        tracked,
                        new,
                    },
                    Key::Map(key),
                    OpType::Put(v),
                ) if key == "data" && (new || tracked) => {
                    let p: Proposal = serde_json::from_str(v.to_str().context(DENIED)?)?;
                    ensure!(
                        p.note.author == user
                            && (if tracked {
                                p.original.len() <= MAX_TEXT
                                    && p.note.text.len() <= MAX_NOTE
                                    && p.replacement.is_empty()
                            } else {
                                p.valid()
                            }),
                        DENIED
                    );
                    created.retain(|obj| obj != &op.obj);
                }
                (
                    Scope::Thread {
                        own: true,
                        tracked: true,
                        ..
                    },
                    Key::Map(key),
                    OpType::Put(v),
                ) if key == "revision" => {
                    ensure!(v.to_str().is_some_and(|s| s.len() <= 128), DENIED);
                }
                (
                    Scope::Thread {
                        own: true,
                        tracked: true,
                        ..
                    },
                    Key::Map(key),
                    OpType::Put(_) | OpType::Delete,
                ) if key == "withdrawn" => {}
                (Scope::Thread { .. }, Key::Map(key), OpType::Put(v))
                    if key.starts_with("reply.") && key.len() == 28 && op.pred.is_empty() =>
                {
                    let note: Note = serde_json::from_str(v.to_str().context(DENIED)?)?;
                    ensure!(
                        note.author == user
                            && note.text.len() <= MAX_NOTE
                            && !note.text.trim().is_empty(),
                        DENIED
                    );
                }
                (Scope::Draft, Key::Seq(_), OpType::Put(v)) => ensure!(
                    op.insert
                        && v.to_str()
                            .is_some_and(|s| s.len() <= 4 && !s.contains('\0')),
                    DENIED
                ),
                (Scope::Draft, Key::Seq(_), OpType::Delete) => {}
                _ => bail!(DENIED),
            }
        }
        ensure!(created.is_empty(), DENIED);
        // Reject malformed object links and actor sequences without leaving
        // anything queued in the live document.
        before.apply_changes_batch(vec![change.clone()])?;
        ensure!(
            before.get_missing_deps(&[]).is_empty()
                && before.get_change_meta_by_hash(&change.hash()).is_some(),
            DENIED
        );
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::editor::handle;
    #[test]
    fn reviewer_can_offer_multiple_external_passages_together() -> Result<()> {
        let mut target = Replica::new();
        let id = target.new_text("main.tex", "A first argument")?;
        let mut writer = target.fork();
        writer.set_writer(Some("ben"))?;
        let version = writer.version();
        writer.propose_reviewed(
            &id,
            &[
                ReviewedEdit {
                    start: 0,
                    delete: 1,
                    text: "The".into(),
                },
                ReviewedEdit {
                    start: 8,
                    delete: 8,
                    text: "proof".into(),
                },
            ],
            111,
        )?;
        let bytes = writer.delta(&version)?;
        target.check_review(&bytes, "ben")?;
        target.receive(&bytes)?;
        assert_eq!(target.text(&id)?, "A first argument");
        assert_eq!(
            handle(&mut target, &json!({"op":"suggestions","id":id}))?["items"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
        Ok(())
    }
    #[test]
    fn reviewer_can_type_and_reply_but_cannot_edit_or_accept() -> Result<()> {
        let mut target = Replica::new();
        let id = target.new_text("main.tex", "A first argument")?;
        let mut writer = target.fork();
        writer.set_writer(Some("ben"))?;
        let mut item = json!({"a":writer.mark(&id,2)?,"b":writer.mark(&id,7)?,"original":"first","replacement":"new"});
        for v in ["new", "shorter", &"a".repeat(2200)] {
            item["replacement"] = json!(v);
            let result = handle(
                &mut writer,
                &json!({"op":"track","id":id,"edits":[item],"time":100}),
            )?;
            let data = decode(result["data"].as_str().unwrap())?;
            assert!(target.check_review(&data, "ada").is_err());
            target.check_review(&data, "ben")?;
            target.receive(&data)?;
            let info =
                handle(&mut writer, &json!({"op":"suggestions","id":id}))?["items"][0].clone();
            item["thread"] = info["id"].clone();
            item["version"] = info["version"].clone();
        }
        let result = handle(
            &mut writer,
            &json!({"op":"replySuggestion","id":id,"thread":item["thread"],"comment":"Perhaps shorter?","time":200}),
        )?;
        let bytes = decode(result["data"].as_str().unwrap())?;
        target.check_review(&bytes, "ben")?;
        target.receive(&bytes)?;
        let result = handle(
            &mut writer,
            &json!({"op":"closeSuggestion","id":id,"thread":item["thread"],"version":item["version"]}),
        )?;
        assert!(target
            .check_review(&decode(result["data"].as_str().unwrap())?, "ben")
            .is_err());
        let mut other = target.fork();
        other.set_writer(Some("ben"))?;
        let before = other.version();
        other.update(&id, "Sneaky edit")?;
        other
            .doc
            .commit_with(CommitOptions::default().with_message(history::SUGGEST));
        assert!(target.check_review(&other.delta(&before)?, "ben").is_err());
        assert_eq!(target.text(&id)?, "A first argument");
        Ok(())
    }
}
