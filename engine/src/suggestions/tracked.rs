//! Inline review. Keep the approved body immutable while a writer types.
//! A thread has one identity, a range, a replacement Text, and a chain of
//! revisions. An ordinary keystroke inserts only that character in the draft.
//! A v2 namespace keeps older clients from reviewing an intermediate draft
//! using the old immutable-proposal protocol.
use super::*;
use automerge::{
    legacy::{ElementId, Key, ObjectId, Op, OpId, OpType},
    ActorId, Change,
};

pub(super) const TRACKED: &str = "suggestion.v2.";
const REVISED: &str = "This suggestion has changed. Check the latest text first.";
// A branch replacement is anchored inside the replaced range. Readers
// without this rule must never synthesize different ops for the same actor.
const BRANCH_ROOT: &str = "branch.1.";

struct Write {
    key: String,
    old: Option<(ObjId, Proposal, ChangeHash)>,
    new: Option<Proposal>,
}

fn op_id(obj: &ObjId) -> Result<OpId> {
    match obj {
        ObjId::Id(n, actor, _) => Ok(OpId::new(*n, actor)),
        _ => bail!(REVISED),
    }
}
fn char_splice<'a>(before: &str, after: &'a str) -> (usize, usize, &'a str) {
    let (at, del, insert) = splice(before, after);
    let mut pos = 0;
    let mut prefix = 0;
    let mut removed = 0;
    for c in before.chars() {
        if pos < at {
            prefix += 1;
        } else if pos < at + del as usize {
            removed += 1;
        } else {
            break;
        }
        pos += c.len_utf16();
    }
    (prefix, removed, insert)
}

// Find the smallest safe UTF-16 splice, including when two scalars share a
// leading surrogate. Never normalize the source or change line endings.
fn splice<'a>(before: &str, after: &'a str) -> (usize, isize, &'a str) {
    let prefix = before
        .chars()
        .zip(after.chars())
        .take_while(|(a, b)| a == b)
        .map(|(c, _)| c.len_utf8())
        .sum::<usize>();
    let suffix = before[prefix..]
        .chars()
        .rev()
        .zip(after[prefix..].chars().rev())
        .take_while(|(a, b)| a == b)
        .map(|(c, _)| c.len_utf8())
        .sum::<usize>();
    (
        before[..prefix].encode_utf16().count(),
        before[prefix..before.len() - suffix].encode_utf16().count() as isize,
        &after[prefix..after.len() - suffix],
    )
}

impl Replica {
    pub(super) fn proposal_version(
        &self,
        obj: &ObjId,
        tracked: bool,
    ) -> Result<(Proposal, ChangeHash)> {
        if !tracked {
            return self.proposal(obj);
        }
        let (p, head) = self.tracked_at(obj, None)?;
        ensure!(p.valid(), "Invalid tracked change");
        // Never allow the alternative v1 path to read an editable proposal.
        Ok((p, head))
    }

    fn tracked_at(&self, obj: &ObjId, head: Option<ChangeHash>) -> Result<(Proposal, ChangeHash)> {
        let get = |key: &str| match head {
            Some(h) => self.doc.get_at(obj, key, &[h]),
            None => self.doc.get(obj, key),
        };
        let (data, _) = get("data")?.context(REVISED)?;
        let (_, body) = get("draft")?.context(REVISED)?;
        let (_, op) = get("revision")?.context(REVISED)?;
        let mut p: Proposal = serde_json::from_str(data.to_str().context(REVISED)?)?;
        p.replacement = match head {
            Some(h) => self.doc.text_at(body, &[h])?,
            None => self.doc.text(body)?,
        };
        Ok((p, self.doc.hash_for_opid(&op).context(REVISED)?))
    }

    pub(super) fn review_state(
        &self,
        obj: &ObjId,
        tracked: bool,
        version: ChangeHash,
    ) -> Result<(&'static str, bool)> {
        if !tracked {
            return Ok((self.thread_state(obj)?, false));
        }
        let rev = version.to_string();
        let decided = |key: &str| -> Result<(bool, bool)> {
            let votes = self.doc.get_all(obj, key)?;
            Ok((
                !votes.is_empty(),
                votes.iter().any(|(v, _)| v.to_str() == Some(rev.as_str())),
            ))
        };
        let (accepted, exact) = decided("accepted")?;
        if exact {
            return Ok(("accepted", false));
        }
        let (closed, exact) = decided("closed")?;
        if exact {
            return Ok(("closed", false));
        }
        if self
            .doc
            .get(obj, "withdrawn")?
            .is_some_and(|(v, _)| v.to_bool() == Some(true))
        {
            return Ok((if accepted { "accepted" } else { "withdrawn" }, false));
        }
        // Never drop later typing when an earlier version was reviewed on a
        // disconnected Mac. Keep the newer wording available for comparison.
        Ok((
            "open",
            accepted || closed || self.doc.get_all(obj, "revision")?.len() != 1,
        ))
    }

    pub(super) fn track(&mut self, id: &str, file: &ObjId, v: &Value) -> Result<Value> {
        self.track_files(&[(id, file.clone(), v)])
    }

    fn prepare_drafts(&self, id: &str, file: &ObjId, v: &Value) -> Result<Vec<Write>> {
        let edits = v["edits"].as_array().context("Missing edits")?;
        ensure!(
            !edits.is_empty() && edits.len() <= 1024,
            "Select a smaller set of changes."
        );
        let mut writes = Vec::new();
        let mut keys = BTreeSet::new();
        let mut source = None;
        let note = Note {
            author: self.writer().unwrap_or("").to_string(),
            text: String::new(),
            time: v["time"].as_u64().unwrap_or_default(),
        };
        for edit in edits {
            let key = edit["thread"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| format!("{TRACKED}{}", uid()));
            ensure!(
                key.starts_with(TRACKED)
                    && key.len() == TRACKED.len() + 22
                    && keys.insert(key.clone()),
                "Invalid suggestion"
            );
            let old = if edit.get("thread").is_some() {
                let (_, obj) = self.doc.get(file, key.as_str())?.context(REVISED)?;
                let (p, rev) = self.proposal_version(&obj, true)?;
                let (state, diverged) = self.review_state(&obj, true, rev)?;
                ensure!(
                    !diverged
                        && (state == "open" && edit["version"] == rev.to_string()
                            || state == "withdrawn" && edit["version"] == "withdrawn"),
                    REVISED
                );
                ensure!(
                    self.submission(&obj)?.as_ref().unwrap_or(&p.note).author == note.author,
                    "Only the author can edit a suggestion."
                );
                Some((obj, p, rev))
            } else {
                ensure!(self.doc.get(file, key.as_str())?.is_none(), REVISED);
                None
            };
            let new = if edit["withdraw"] == true {
                ensure!(old.is_some(), REVISED);
                None
            } else {
                let mut p = Proposal {
                    a: string(edit, "a")?.into(),
                    b: string(edit, "b")?.into(),
                    original: string(edit, "original")?.into(),
                    replacement: string(edit, "replacement")?.into(),
                    note: old
                        .as_ref()
                        .map(|(_, p, _)| p.note.clone())
                        .unwrap_or_else(|| note.clone()),
                    last: None,
                };
                ensure!(p.valid() && p.original!=p.replacement,
                     "Each tracked passage can contain up to 64 KiB of text. Split a larger change into sections.");
                // A fresh mark from the source buffer must identify exactly the
                // same passage. Do all validation before opening a transaction.
                let (from, to) = if source.is_none() && p.original.len() <= 64 && edits.len() <= 4 {
                    p.short_span(self, id)?
                } else {
                    if source.is_none() {
                        source = Some(self.text(id)?.encode_utf16().collect::<Vec<_>>());
                    }
                    p.span(self, id, source.as_deref().context(STALE)?)?
                };
                p.pin_last(self, id, to)?;
                ensure!(from <= to, STALE);
                Some(p)
            };
            writes.push(Write { key, old, new });
        }
        Ok(writes)
    }

    pub(crate) fn track_files(&mut self, files: &[(&str, ObjId, &Value)]) -> Result<Value> {
        // Check every original, author and thread version before opening a
        // transaction. The thread IDs in the response follow request order.
        let mut writes = Vec::new();
        for (id, file, request) in files {
            for w in self.prepare_drafts(id, file, request)? {
                writes.push((file, w));
            }
        }
        let before = self.version();
        let names: Vec<_> = writes.iter().map(|(_, w)| w.key.clone()).collect();
        for (file, w) in writes {
            if let Err(e) = self.write_draft(file, w) {
                self.doc.rollback();
                return Err(e);
            }
        }
        self.doc
            .commit_with(CommitOptions::default().with_message(history::SUGGEST));
        let bytes = self.delta(&before)?;
        Ok(json!({"threads":names,"data":encode(&bytes),"token":digest(&bytes)}))
    }

    // Two writers can independently bring over the same passage offline.
    // Give them the same map, draft text and initial revision. A shared key
    // alone leaves two competing map values, hiding replies on one of them
    // and allowing two independent approvals to insert the same words.
    pub(super) fn write_passage(
        &mut self,
        id: &str,
        key: &str,
        mut draft: Proposal,
        deps: Vec<ChangeHash>,
        gaps: &[(usize, usize)],
        time: i64,
    ) -> Result<Vec<u8>> {
        let before = self.version();
        let file = self.object(id)?;
        ensure!(
            self.doc.get(&file, key)?.is_none(),
            "This passage has already been suggested."
        );
        let mut maximum = 0;
        for hash in &deps {
            maximum = maximum.max(
                self.doc
                    .get_change_meta_by_hash(hash)
                    .context(STALE)?
                    .max_op,
            );
        }
        let start = maximum.checked_add(1).context(STALE)?;
        let replacement = std::mem::take(&mut draft.replacement);
        let data = serde_json::to_string(&draft)?;
        let revision = format!("{BRANCH_ROOT}{}", serde_json::to_string(gaps)?);
        let seed = blake3::hash(&serde_json::to_vec(&(
            "Coset branch draft 1",
            key,
            &data,
            &replacement,
            &revision,
            &deps,
        ))?);
        let actor =
            authorship::labelled_actor(seed.as_bytes()[..16].try_into()?, Some(&draft.note.author));
        let obj = ObjectId::Id(OpId::new(start, &actor));
        let body = ObjectId::Id(OpId::new(start + 1, &actor));
        let put = |obj, name: &str, action| Op {
            action,
            obj,
            key: Key::Map(name.into()),
            pred: Vec::<OpId>::new().into(),
            insert: false,
        };
        let mut ops = vec![
            put(ObjectId::Id(op_id(&file)?), key, OpType::Make(ObjType::Map)),
            put(obj.clone(), "draft", OpType::Make(ObjType::Text)),
            put(obj.clone(), "data", OpType::Put(data.into())),
            put(obj, "revision", OpType::Put(revision.into())),
        ];
        let mut prev = ElementId::Head;
        for c in replacement.chars() {
            let next = OpId::new(start + ops.len() as u64, &actor);
            ops.push(Op {
                action: OpType::Put(c.to_string().into()),
                obj: body.clone(),
                key: Key::Seq(prev),
                pred: Vec::<OpId>::new().into(),
                insert: true,
            });
            prev = ElementId::Id(next);
        }
        let packet = Change::from(automerge::ExpandedChange {
            operations: ops,
            actor_id: actor,
            hash: None,
            seq: 1,
            start_op: start.try_into()?,
            time: 0,
            message: Some(history::SUGGEST.into()),
            deps,
            extra_bytes: vec![],
        });
        self.doc.apply_changes_batch(vec![packet])?;
        // Keep the real submitter and wall clock out of the common revision,
        // just as acceptance records its reviewers in separate operations.
        let (_, thread) = self.doc.get(&file, key)?.context(REVISED)?;
        let note = Note {
            author: self.writer().unwrap_or("").into(),
            text: String::new(),
            time: time.max(0) as u64,
        };
        self.doc
            .put(&thread, "submittedBy", serde_json::to_string(&note)?)?;
        self.doc.commit_with(
            CommitOptions::default()
                .with_message(history::SUGGEST)
                .with_time(time.max(0) / 1000),
        );
        self.delta(&before)
    }

    fn write_draft(&mut self, file: &ObjId, w: Write) -> Result<()> {
        let Some(mut p) = w.new else {
            self.doc
                .put(&w.old.context(REVISED)?.0, "withdrawn", true)?;
            return Ok(());
        };
        let replacement = std::mem::take(&mut p.replacement);
        let (obj, body, prior, parent) = if let Some((obj, before, rev)) = w.old {
            let (_, body) = self.doc.get(&obj, "draft")?.context(REVISED)?;
            if self.doc.get(&obj, "withdrawn")?.is_some() {
                self.doc.delete(&obj, "withdrawn")?;
            }
            // Undo can narrow an earlier selection. Applying the abandoned
            // wider deletion even transiently would replace approved character
            // IDs outside today's range. Start the new lineage at this edit.
            let shortened =
                before.original.encode_utf16().count() > p.original.encode_utf16().count();
            let parent = if shortened {
                format!("reset.{}", uid())
            } else {
                rev.to_string()
            };
            (obj, body, before.replacement, parent)
        } else {
            let obj = self.doc.put_object(file, w.key.as_str(), ObjType::Map)?;
            let body = self.doc.put_object(&obj, "draft", ObjType::Text)?;
            (obj, body, String::new(), String::new())
        };
        let data = serde_json::to_string(&p)?;
        if self
            .doc
            .get(&obj, "data")?
            .is_none_or(|(v, _)| v.to_str() != Some(data.as_str()))
        {
            self.doc.put(&obj, "data", data)?;
        }
        let (pos, del, text) = splice(&prior, &replacement);
        if del != 0 || !text.is_empty() {
            self.doc.splice_text(&body, pos, del, text)?;
        }
        self.doc.put(&obj, "revision", parent)?;
        Ok(())
    }
}

// Accepting adjacent revisions independently on two offline Macs must not
// insert both spellings. Acceptance of revision n contains the identical
// acceptance of revision n-1 followed by *only* its difference. These stay
// in one packet. No intermediate text is written to the project or editor.
impl Replica {
    fn lineage(&self, obj: &ObjId, mut head: ChangeHash) -> Result<Vec<ChangeHash>> {
        let mut path = vec![];
        let mut seen = BTreeSet::new();
        loop {
            ensure!(seen.insert(head), REVISED);
            path.push(head);
            let (v, op) = self
                .doc
                .get_at(obj, "revision", &[head])?
                .context(REVISED)?;
            ensure!(self.doc.hash_for_opid(&op) == Some(head), REVISED);
            let prev = v.to_str().context(REVISED)?;
            if prev.is_empty() || prev.starts_with(BRANCH_ROOT) || prev.starts_with("reset.") {
                break;
            }
            head = prev.parse().map_err(|_| anyhow!(REVISED))?;
        }
        path.reverse();
        Ok(path)
    }

    pub(super) fn accept_tracked(
        &mut self,
        id: &str,
        key: &str,
        obj: &ObjId,
        p: Proposal,
        head: ChangeHash,
    ) -> Result<()> {
        let mut expected: Vec<u16> = self.text(id)?.encode_utf16().collect();
        let (start, end) = p.span(self, id, &expected)?;
        expected.splice(start..end, p.replacement.encode_utf16());
        let expected = String::from_utf16(&expected)?;
        ensure!(expected.len() <= 4 * 1024 * 1024, "Source file too large");
        let file = self.object(id)?;
        let body = self.body(id)?;
        let file_key = ObjectId::Id(op_id(&file)?);
        let body_key = ObjectId::Id(op_id(&body)?);
        let thread_key = ObjectId::Id(op_id(obj)?);
        let mut packets = Vec::<Change>::new();
        let mut previous = None::<Proposal>;
        let mut previous_author = None;
        let mut actor = ActorId::random();
        let mut seq = 0u64;
        let mut live = vec![];
        let mut vote = vec![];
        let mut counter = 0;
        // Hold only the IDs of the selected and inserted scalars. In
        // particular we don't isolate the entire paper for every letter.
        let mut selected = Vec::<OpId>::new();
        let mut inserted = Vec::<OpId>::new();
        let mut left = ElementId::Head;
        for rev in self.lineage(obj, head)? {
            let (current, _) = self.tracked_at(obj, Some(rev))?;
            ensure!(
                current.valid() && current.note.author == p.note.author,
                REVISED
            );
            let meta = self
                .doc
                .get_change_meta_by_hash(&rev)
                .context(REVISED)?
                .into_owned();
            let seed =
                blake3::hash(format!("Coset tracked acceptance/{rev}/{id}/{key}").as_bytes());
            let identity: [u8; 16] = seed.as_bytes()[..16].try_into()?;
            // One deterministic actor per contiguous authoring session.
            // Two forks with a different writer session cannot share a seq.
            if previous_author.as_ref() != Some(meta.actor.as_ref()) {
                actor = authorship::labelled_actor(identity, Some(&current.note.author));
                previous_author = Some(meta.actor.into_owned());
                seq = 0;
            }
            seq += 1;
            let mut deps = vec![rev];
            if let Some(last) = packets.last() {
                deps.push(last.hash());
                deps.sort();
            } else {
                for (_, op) in self.doc.get_all_at(&file, "live", &[rev])? {
                    live.push(op_id(&op)?);
                }
            }
            let start_op = counter.max(meta.max_op).checked_add(1).context(REVISED)?;
            let mut ops = Vec::new();
            let mut remove = |id: &OpId| {
                ops.push(Op {
                    action: OpType::Delete,
                    obj: body_key.clone(),
                    key: Key::Seq(ElementId::Id(id.clone())),
                    pred: vec![id.clone()].into(),
                    insert: false,
                });
            };
            if previous.as_ref().is_none_or(|old| {
                old.a != current.a || old.b != current.b || old.original != current.original
            }) {
                let cursor = Cursor::try_from(decode(&current.a)?.as_slice())?;
                let at = self.doc.get_cursor_position(&body, &cursor, Some(&[rev]))?;
                left = if at == 0 {
                    ElementId::Head
                } else {
                    let (_, parent) = self.doc.get_at(&body, at - 1, &[rev])?.context(STALE)?;
                    ElementId::Id(op_id(&parent)?)
                };
                let mut next = Vec::new();
                let mut text = String::new();
                let (root, _) = self.doc.get_at(obj, "revision", &[rev])?.context(REVISED)?;
                let branch = root.to_str().context(REVISED)?.strip_prefix(BRANCH_ROOT);
                let gaps: Vec<(usize, usize)> = branch
                    .map(serde_json::from_str)
                    .transpose()?
                    .unwrap_or_default();
                let mut gaps = gaps.into_iter().peekable();
                // list_range_at counts scalar entries. get_at uses the
                // document's UTF-16 positions, as do the original marks.
                let mut pos = at;
                for (i, c) in current.original.chars().enumerate() {
                    if let Some((_, length)) = gaps.next_if(|(index, _)| *index == i) {
                        pos = pos.checked_add(length).context(STALE)?;
                    }
                    let (value, refid) = self.doc.get_at(&body, pos, &[rev])?.context(STALE)?;
                    next.push(op_id(&refid)?);
                    text.push_str(value.to_str().context(STALE)?);
                    pos += c.len_utf16();
                }
                ensure!(text == current.original && gaps.next().is_none(), STALE);
                // A paragraph inserted immediately before the selection
                // and a fork-based approval otherwise use the same parent.
                // Follow the first removed character's stable ID, so the
                // replacement stays after any new introduction on main.
                if branch.is_some() && !next.is_empty() {
                    left = ElementId::Id(next[0].clone());
                }
                let mut old = selected.iter().peekable();
                for id in &next {
                    if old.peek() == Some(&id) {
                        old.next();
                    } else {
                        remove(id);
                    }
                }
                ensure!(old.next().is_none(), STALE);
                selected = next;
            }
            let prior = previous
                .as_ref()
                .map(|old| old.replacement.as_str())
                .unwrap_or("");
            let (prefix, delete, add) = char_splice(prior, &current.replacement);
            for id in inserted.drain(prefix..prefix + delete) {
                remove(&id);
            }
            let mut parent = if prefix > 0 {
                ElementId::Id(inserted[prefix - 1].clone())
            } else {
                left.clone()
            };
            let mut added = Vec::new();
            for c in add.chars() {
                let next = OpId::new(start_op + ops.len() as u64, &actor);
                ops.push(Op {
                    action: OpType::Put(c.to_string().into()),
                    obj: body_key.clone(),
                    key: Key::Seq(parent),
                    pred: Vec::<OpId>::new().into(),
                    insert: true,
                });
                parent = ElementId::Id(next.clone());
                added.push(next);
            }
            inserted.splice(prefix..prefix, added);
            for (obj, key, value, predecessors) in [
                (&file_key, "live", encode(&identity), &mut live),
                (&thread_key, "accepted", rev.to_string(), &mut vote),
            ] {
                let next = OpId::new(start_op + ops.len() as u64, &actor);
                ops.push(Op {
                    action: OpType::Put(value.into()),
                    obj: obj.clone(),
                    key: Key::Map(key.into()),
                    pred: std::mem::take(predecessors).into(),
                    insert: false,
                });
                predecessors.push(next);
            }
            counter = start_op + ops.len() as u64 - 1;
            let packet = automerge::ExpandedChange {
                operations: ops,
                actor_id: actor.clone(),
                hash: None,
                seq,
                start_op: start_op.try_into()?,
                time: 0,
                message: Some(history::ACCEPT.into()),
                deps,
                extra_bytes: vec![],
            };
            packets.push(Change::from(packet));
            previous = Some(current);
        }
        // Verify the exact text against today's source with all local and
        // remote edits present. A stale or malformed proposal is never applied.
        let mut trial = self.fork();
        trial.doc.apply_changes_batch(packets.clone())?;
        ensure!(
            trial.text(id)? == expected && !trial.missing_dependencies(),
            STALE
        );
        self.doc.apply_changes_batch(packets)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::editor::handle;
    fn rows(r: &mut Replica, id: &str) -> Vec<Value> {
        handle(r, &json!({"op":"suggestions","id":id})).unwrap()["items"]
            .as_array()
            .unwrap()
            .clone()
    }
    fn edit(r: &mut Replica, id: &str, before: &str, after: &str) -> Result<Value> {
        let start = 3;
        let mut item = json!({"a":r.mark(id,start)?,"b":r.mark(id,start+before.encode_utf16().count())?,"original":before,"replacement":after});
        if let Some(row) = rows(r, id).first() {
            item["thread"] = row["id"].clone();
            item["version"] = row["version"].clone();
        }
        let result = handle(r, &json!({"op":"track","id":id,"edits":[item],"time":100}))?;
        let items = rows(r, id);
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["id"], result["threads"][0]);
        assert_eq!(items[0]["proposal"]["replacement"], after);
        Ok(items[0].clone())
    }
    fn accept(r: &mut Replica, id: &str, row: &Value) -> Result<Vec<u8>> {
        let result = handle(
            r,
            &json!({"op":"acceptSuggestion","id":id,"thread":row["id"],"version":row["version"]}),
        )?;
        decode(result["data"].as_str().unwrap())
    }
    #[test]
    fn concurrent_reviewers_share_one_edit_and_preserve_both_names() -> Result<()> {
        let mut writer = Replica::new();
        writer.set_writer(Some("ada"))?;
        let id = writer.new_text("proof.tex", "🎓 proof and proof.")?;
        edit(&mut writer, &id, "proof", "l")?;
        let row = edit(&mut writer, &id, "proof", "lemma")?;
        let mut a = writer.fork();
        let mut b = writer.fork();
        let mut old = writer.fork();
        a.set_writer(Some("hilbert"))?;
        b.set_writer(Some("noether"))?;
        b.splice(&id, b.length(&id)?, 0, " Extra.")?;
        let base = writer.version();
        let canonical = accept(&mut old, &id, &row)?;
        let approve = |r: &mut Replica, time: i64| -> Result<Vec<u8>> {
            let response = handle(
                r,
                &json!({"op":"acceptSuggestion", "id":id, "thread":row["id"],
                "version":row["version"], "time":time}),
            )?;
            decode(response["data"].as_str().unwrap())
        };
        let left = approve(&mut a, 12000)?;
        let right = approve(&mut b, 22000)?;
        for (r, data) in [(&mut a, &left), (&mut b, &right)] {
            // Reviewer identity belongs to a separate receipt in the same
            // journal entry. The accepted characters are byte-identical.
            assert!(data.starts_with(&canonical) && data.len() > canonical.len());
            let version = r.version();
            let credit = r
                .record_writer(data, &version)
                .context("lost credited author")?;
            assert_eq!(credit.operation, Some("accept"));
            assert_eq!(credit.username.as_deref(), Some("ada"));
            assert_eq!(credit.accepted_steps.len(), 1);
            assert!(r.record_writer(&data[1..], &version).is_none());
        }
        let other_work = b.delta(&base)?;
        writer.receive(&left)?;
        writer.receive(&other_work)?;
        b.receive(&left)?;
        a.receive(&other_work)?;
        let mut reopened = Replica::load(&writer.snapshot())?;
        for r in [&mut writer, &mut a, &mut b, &mut reopened] {
            let reviewed = &rows(r, &id)[0];
            assert_eq!(reviewed["state"], "accepted");
            assert_eq!(reviewed["reviewers"].as_array().unwrap().len(), 2);
            assert_eq!(reviewed["reviewers"][0]["author"], "hilbert");
            assert_eq!(reviewed["reviewers"][1]["author"], "noether");
            assert_eq!(reviewed["reviewers"][0]["time"], 12000);
            assert_eq!(reviewed["reviewers"][1]["time"], 22000);
            assert_eq!(r.text(&id)?, "🎓 lemma and proof. Extra.");
        }
        assert_eq!(rows(&mut old, &id)[0]["reviewers"], json!([]));
        old.receive(&left)?;
        assert_eq!(rows(&mut old, &id)[0]["reviewers"][0]["author"], "hilbert");
        assert_eq!(old.text(&id)?, "🎓 lemma and proof.");
        Ok(())
    }

    #[test]
    fn inline_typing_one_thread_undo_revision_and_branch_independent_accept() -> Result<()> {
        let mut a = Replica::new();
        a.set_writer(Some("ada"))?;
        let id = a.new_text("proof.tex", "🎓 proof and proof.")?;
        let base = a.entries()?;
        let one = edit(&mut a, &id, "proof", "")?;
        let two = edit(&mut a, &id, "proof", "n")?;
        assert_eq!(one["id"], two["id"]);
        handle(
            &mut a,
            &json!({"op":"replySuggestion","id":id,"thread":one["id"],"comment":"check"}),
        )?;
        let mut b = Replica::load(&a.snapshot())?;
        b.set_writer(Some("max"))?;
        let base_b = b.version();
        assert!(edit(&mut b, &id, "proof", "illegal").is_err());
        assert_eq!(base_b, b.version());
        let three = edit(&mut a, &id, "proof", "new β")?;
        assert!(accept(&mut a, &id, &two).is_err());
        assert_eq!(base, a.entries()?);
        assert_eq!(a.text(&id)?, "🎓 proof and proof.");
        let req = json!({"op":"track","id":id,"edits":[{"thread":one["id"],"version":three["version"],"withdraw":true}]});
        handle(&mut a, &req)?;
        let withdrawn = rows(&mut a, &id);
        assert_eq!(withdrawn[0]["state"], "withdrawn");
        assert_eq!(withdrawn[0]["replies"][0]["text"], "check");
        assert!(accept(&mut a, &id, &three).is_err());
        handle(
            &mut a,
            &json!({"op":"track","id":id,"edits":[{"thread":one["id"],"version":"withdrawn",
            "a":three["proposal"]["a"],"b":three["proposal"]["b"],"original":"proof","replacement":"new β"}]}),
        )?;
        let four = edit(&mut a, &id, "proof", "new β formula")?;
        assert_eq!(four["replies"][0]["text"], "check");
        let mut c = Replica::load(&a.snapshot())?;
        let mut d = Replica::load(&a.snapshot())?;
        let base = a.version();
        a.splice(&id, 0, 0, "Start ")?;
        c.splice(&id, c.length(&id)?, 0, " End")?;
        // Simultaneous accept from the old Mac still applies exactly once.
        let old = accept(&mut b, &id, &two)?;
        d.receive(&old)?;
        assert_eq!(d.text(&id)?, "🎓 n and proof.");
        assert_eq!(rows(&mut d, &id)[0]["diverged"], true);
        let fresh = accept(&mut a, &id, &four)?;
        let heads = a.version();
        let writer = a
            .record_writer(&fresh, &heads)
            .context("missing typed attribution")?;
        assert_eq!(writer.username.as_deref(), Some("ada"));
        assert!(!writer.accepted_steps.is_empty());
        assert_eq!(writer.operation, Some("accept"));
        assert!(a.record_writer(&fresh[1..], &heads).is_none());
        let other = accept(&mut c, &id, &four)?;
        let mut trial = Replica::load(&d.snapshot())?;
        trial.receive(&fresh)?;
        assert_eq!(trial.text(&id)?, "🎓 new β formula and proof.");
        assert_eq!(rows(&mut trial, &id)[0]["state"], "accepted");
        assert_eq!(digest(&fresh), digest(&other));
        let x = a.delta(&base)?;
        let y = c.delta(&base)?;
        a.receive(&y)?;
        a.receive(&old)?;
        c.receive(&x)?;
        b.merge(&mut c)?;
        assert_eq!(a.version(), b.version());
        assert_eq!(a.text(&id)?, "Start 🎓 new β formula and proof. End");
        assert_eq!(c.text(&id)?, a.text(&id)?);
        assert_eq!(b.text(&id)?, a.text(&id)?);
        Ok(())
    }

    #[test]
    fn tracking_grows_both_directions_survives_adjacent_typing_and_whole_file() -> Result<()> {
        for sequence in [
            vec![("", "α"), ("", "αβ"), ("one", "α"), ("one two", "⏎")],
            vec![("o", ""), ("on", ""), ("one", ""), ("one", "new")],
            vec![("one two", "two"), ("one", "π"), ("one", "ππ")],
            vec![("one", "one 🦎"), ("one", "one 🦈"), ("one", "")],
        ] {
            let mut r = Replica::new();
            let id = r.new_text("main.tex", "🎓 one two")?;
            let mut row = Value::Null;
            for (s, t) in sequence {
                row = edit(&mut r, &id, s, t)?;
            }
            let last = &row["proposal"];
            let old = last["original"].as_str().unwrap();
            let replacement = last["replacement"].as_str().unwrap();
            r.splice(&id, 3 + old.len(), 0, "!")?;
            accept(&mut r, &id, &row)?;
            assert_eq!(
                r.text(&id)?,
                format!("🎓 {replacement}!{}", &"one two"[old.len()..])
            );
        }
        Ok(())
    }

    #[test]
    fn inline_edges_empty_file_non_bmp_reloads_and_reverse_growth() -> Result<()> {
        for (start, base, a, b, initial, second) in [
            (0, "", "", "", "X", "𝒳🌿"),
            (4, "ab🦚🍃c", "🦚", "🍃", "🦋β", "β"),
            (2, "🌿", "", "", "x", "xy"),
            (0, "abc", "", "abc", "", "xyz"),
            (0, "♛αβ", "", "♛αβ", "new", ""),
            (1, "abc", "a", "b", "b+", "Z"),
            (3, "🎓 t", "", "t", "🎓", "🎓🦋"),
        ] {
            let at = start;
            let mut r = Replica::new();
            r.set_writer(Some("ada"))?;
            let id = r.new_text("test.tex", base)?;
            let build = |r: &Replica, pos: usize, before: &str, after: &str| -> Result<Value> {
                Ok(
                    json!({"a":r.mark(&id,pos)?,"b":r.mark(&id,pos+before.encode_utf16().count())?,
                    "original":before,"replacement":after}),
                )
            };
            let first = build(&r, at, b, initial)?;
            handle(&mut r, &json!({"op":"track","id":id,"edits":[first]}))?;
            let first = rows(&mut r, &id).remove(0);
            let mut old = Replica::load(&r.snapshot())?;
            let prior = old.version();
            let prefix = at - a.encode_utf16().count();
            let mut update = build(&r, prefix, &format!("{a}{b}"), second)?;
            update["version"] = first["version"].clone();
            update["thread"] = first["id"].clone();
            handle(&mut r, &json!({"op":"track","id":id,"edits":[update]}))?;
            let current = rows(&mut r, &id).remove(0);
            let mut peer = Replica::load(&r.snapshot())?;
            peer.set_writer(Some("bob"))?;
            let mut expected: Vec<u16> = base.encode_utf16().collect();
            expected.splice(prefix..at + b.encode_utf16().count(), second.encode_utf16());
            let earlier = accept(&mut old, &id, &first)?;
            let change = accept(&mut r, &id, &current)?;
            r.receive(&earlier)?;
            let remote = accept(&mut peer, &id, &current)?;
            assert_eq!(change, remote);
            old.receive(&r.delta(&prior)?)?;
            let reloaded = Replica::load(&old.snapshot())?;
            assert_eq!(r.text(&id)?, String::from_utf16(&expected)?);
            assert_eq!(r.text(&id)?, reloaded.text(&id)?);
        }
        Ok(())
    }

    #[test]
    fn selective_refresh_keeps_concurrent_replies_on_withdrawal() -> Result<()> {
        let mut a = Replica::new();
        a.set_writer(Some("ada"))?;
        let id = a.new_text("proof.tex", "🎓 proof and proof.")?;
        let row = edit(&mut a, &id, "proof", "lemma")?;
        let key = row["id"].as_str().unwrap();
        let base = a.version();
        let mut b = a.fork();
        b.set_writer(Some("max"))?;
        handle(
            &mut a,
            &json!({"op":"track","id":id,"edits":[
            {"thread":key,"version":row["version"],"withdraw":true}]}),
        )?;
        assert!(rows(&mut a, &id).is_empty());
        handle(
            &mut b,
            &json!({"op":"replySuggestion","thread":key,"id":id,"comment":"Why a lemma?"}),
        )?;
        let left = a.delta(&base)?;
        a.receive(&b.delta(&base)?)?;
        b.receive(&left)?;
        let q = json!({"op":"listSuggestions","files":[id],"threads":[key,key,"not-a-thread"]});
        let after = handle(&mut a, &q)?;
        assert_eq!(after["items"].as_array().unwrap().len(), 1);
        assert_eq!(after["items"][0]["state"], "withdrawn");
        assert_eq!(after["items"][0]["replies"][0]["text"], "Why a lemma?");
        assert_eq!(after, handle(&mut b, &q)?);
        assert_eq!(a.text(&id)?, "🎓 proof and proof.");
        assert!(accept(&mut b, &id, &row).is_err());
        Ok(())
    }

    #[test]
    fn short_ranges_match_full_validation_at_unicode_and_end_boundaries() -> Result<()> {
        let mut r = Replica::new();
        let text = "a\u{301}🌿γ𝒞🧩xy";
        let id = r.new_text("proof.tex", text)?;
        let units = text.encode_utf16().collect::<Vec<_>>();
        let mut points = text
            .char_indices()
            .map(|(byte, _)| (byte, text[..byte].encode_utf16().count()))
            .collect::<Vec<_>>();
        points.push((text.len(), units.len()));
        for (i, &(left, start)) in points.iter().enumerate() {
            for &(right, end) in &points[i..] {
                let mut p = Proposal {
                    a: r.mark(&id, start)?,
                    b: r.mark(&id, end)?,
                    original: text[left..right].into(),
                    replacement: "new".into(),
                    last: None,
                    note: Note {
                        author: String::new(),
                        text: String::new(),
                        time: 0,
                    },
                };
                assert_eq!(p.short_span(&r, &id)?, p.span(&r, &id, &units)?);
                assert_eq!(p.short_span(&r, &id)?, (start, end));
                p.original.push('x');
                assert!(p.short_span(&r, &id).is_err());
            }
        }
        assert_eq!(r.mark(&id, units.len() + 5)?, r.mark(&id, units.len())?);
        Ok(())
    }

    #[test]
    fn inline_typing_scale() -> Result<()> {
        let mut r = Replica::new();
        let id = r.new_text("main.tex", &format!("🎓 old {}", "paper ".repeat(20_000)))?;
        let mut after = String::new();
        let mut row = Value::Null;
        let start = std::time::Instant::now();
        for c in "Only the pending text changes. ".repeat(5).chars() {
            after.push(c);
            row = edit(&mut r, &id, "old", &after)?;
        }
        let typed = start.elapsed();
        let start = std::time::Instant::now();
        let bundle = accept(&mut r, &id, &row)?;
        eprintln!(
            "{} keystrokes {typed:?} acceptance {:?} ({} bytes)",
            after.len(),
            start.elapsed(),
            bundle.len()
        );
        assert_eq!(
            r.text(&id)?,
            format!("🎓 {after} {}", "paper ".repeat(20_000))
        );
        Ok(())
    }

    #[test]
    fn tracked_batch_has_no_partial_edits_and_rejects_stale_source() -> Result<()> {
        let mut r = Replica::new();
        let id = r.new_text("main.tex", "🎓 one two")?;
        let row = edit(&mut r, &id, "one", "some")?;
        let before = r.version();
        let result = handle(
            &mut r,
            &json!({"op":"track","id":id,"edits":[
            {"thread":row["id"],"version":row["version"],"withdraw":true},
            {"a":row["proposal"]["a"],"b":row["proposal"]["b"],"original":"two","replacement":"wrong"}]}),
        );
        assert!(result.is_err());
        assert_eq!(before, r.version());
        r.splice(&id, 3, 3, "one")?;
        assert!(accept(&mut r, &id, &row).is_err());
        assert_eq!(rows(&mut r, &id).len(), 1);
        Ok(())
    }
}
