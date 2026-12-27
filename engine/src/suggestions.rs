//! Review threads travel in the same encrypted, branch-scoped Automerge
//! changes as writing. No extra files, live markers or TeX edits until accept.
use super::*;
use automerge::transaction::CommitOptions;
use serde_json::{json, Value};

mod branch;
pub use branch::Passage;
mod comments;
mod permissions;
mod tracked;
use tracked::TRACKED;

const PREFIX: &str = "suggestion.v1.";
const STALE: &str = "The original passage changed. Review it and make a new suggestion.";
const MAX_TEXT: usize = 64 * 1024;
const MAX_NOTE: usize = 8 * 1024;

#[derive(Clone, Serialize, Deserialize)]
struct Note {
    author: String,
    time: u64,
    text: String,
}

#[derive(Clone, Serialize, Deserialize)]
struct Proposal {
    a: String,
    b: String,
    original: String,
    replacement: String,
    note: Note,
    // Pin the last scalar as well as the first one. Editing the character
    // immediately *after* a selection must not invalidate that selection.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last: Option<String>,
}

impl Proposal {
    fn valid(&self) -> bool {
        self.original.len() <= MAX_TEXT
            && self.replacement.len() <= MAX_TEXT
            && !self.replacement.contains('\0')
            && self.note.text.len() <= MAX_NOTE
            && self.a.len() <= 512
            && self.b.len() <= 512
            && (self.original != self.replacement || !self.note.text.trim().is_empty())
    }
    fn bounds(&self, doc: &Replica, id: &str) -> Result<(usize, usize)> {
        let start = doc.resolve(id, &self.a)?;
        let end = start
            .checked_add(self.original.encode_utf16().count())
            .context(STALE)?;
        if let Some(last) = &self.last {
            let at = end
                .checked_sub(self.original.chars().last().context(STALE)?.len_utf16())
                .context(STALE)?;
            ensure!(doc.mark(id, at)? == *last, STALE);
        } else {
            ensure!(doc.mark(id, end)? == self.b, STALE);
        }
        ensure!(doc.mark(id, start)? == self.a, STALE);
        Ok((start, end))
    }

    fn span(&self, doc: &Replica, id: &str, source: &[u16]) -> Result<(usize, usize)> {
        let (start, end) = self.bounds(doc, id)?;
        let actual = source.get(start..end).context(STALE)?;
        ensure!(
            actual.iter().copied().eq(self.original.encode_utf16()),
            STALE
        );
        Ok((start, end))
    }

    // Most keystrokes replace nothing or a single word. Validate each
    // scalar in place instead of decoding every paragraph of the paper.
    fn short_span(&self, doc: &Replica, id: &str) -> Result<(usize, usize)> {
        let (start, end) = self.bounds(doc, id)?;
        let body = doc.body(id)?;
        let mut offset = start;
        for expected in self.original.chars() {
            let (value, _) = doc.doc.get(&body, offset)?.context(STALE)?;
            ensure!(
                value
                    .to_str()
                    .context(STALE)?
                    .chars()
                    .eq(std::iter::once(expected)),
                STALE
            );
            offset += expected.len_utf16();
        }
        ensure!(offset == end, STALE);
        Ok((start, end))
    }
}

fn string<'a>(v: &'a Value, field: &str) -> Result<&'a str> {
    v[field].as_str().context("Incomplete suggestion")
}

impl Replica {
    /// Convert one selection in External Changes into a single, review-only
    /// change, even if the user checked several separate passages.
    pub fn propose_reviewed(&mut self, id: &str, edits: &[ReviewedEdit], time: u64) -> Result<()> {
        ensure!(
            !edits.is_empty() && edits.len() <= 1500,
            "Choose a smaller selection."
        );
        let file = self.object(id)?;
        let text = self.text(id)?.encode_utf16().collect::<Vec<_>>();
        let mut proposals = Vec::new();
        let mut previous = 0;
        let mut size = 0;
        for edit in edits {
            let end = edit.start.checked_add(edit.delete).context(STALE)?;
            ensure!(edit.start >= previous && end <= text.len(), STALE);
            previous = end;
            let mut proposal = Proposal {
                a: self.mark(id, edit.start)?,
                b: self.mark(id, end)?,
                original: String::from_utf16(&text[edit.start..end])?,
                replacement: edit.text.clone(),
                note: Note {
                    author: self.writer().unwrap_or("").to_owned(),
                    time,
                    text: String::new(),
                },
                last: None,
            };
            ensure!(
                proposal.valid(),
                "Each suggested passage can be up to 64 KiB."
            );
            proposal.pin_last(self, id, end)?;
            let json = serde_json::to_string(&proposal)?;
            size += json.len();
            ensure!(size <= 4 * 1024 * 1024, "Propose fewer changes at once.");
            proposals.push(json);
        }
        for json in proposals {
            let key = format!("{PREFIX}{}", uid());
            let obj = self.doc.put_object(&file, key.as_str(), ObjType::Map)?;
            self.doc.put(&obj, "data", json)?;
        }
        self.doc.commit_with(
            CommitOptions::default()
                .with_message(history::SUGGEST)
                .with_time((time / 1000) as i64),
        );
        Ok(())
    }

    fn review_note(&self, v: &Value) -> Result<Note> {
        let text = string(v, "comment")?.trim();
        ensure!(
            text.len() <= MAX_NOTE && !text.contains('\0'),
            "Comments are limited to 8 KiB."
        );
        Ok(Note {
            author: self.writer().unwrap_or("").to_owned(),
            time: v["time"].as_u64().unwrap_or_default(),
            text: text.to_owned(),
        })
    }

    fn proposal(&self, obj: &ObjId) -> Result<(Proposal, ChangeHash)> {
        let (data, op) = self.doc.get(obj, "data")?.context("Missing suggestion")?;
        let p: Proposal = serde_json::from_str(data.to_str().context("Invalid suggestion")?)?;
        ensure!(p.valid(), "Invalid suggestion");
        Ok((
            p,
            self.doc
                .hash_for_opid(&op)
                .context("Missing suggestion version")?,
        ))
    }

    fn thread_state(&self, obj: &ObjId) -> Result<&'static str> {
        // A concurrent rejection cannot roll back text already accepted offline.
        Ok(if self.doc.get(obj, "accepted")?.is_some() {
            "accepted"
        } else if self.doc.get(obj, "closed")?.is_some() {
            "closed"
        } else {
            "open"
        })
    }

    // Tie a decision to the exact close or reopen visible to the reviewer,
    // even if the draft text is identical after another review cycle.
    fn review_round(&self, obj: &ObjId, state: &str) -> Result<String> {
        let key = if state == "closed" {
            "closed"
        } else {
            "reopened"
        };
        let mut ids = self
            .doc
            .get_all(obj, key)?
            .into_iter()
            .map(|(_, op)| op.to_string())
            .collect::<Vec<_>>();
        ids.sort();
        Ok(ids.join(","))
    }
    /// The author of the proposed text and the person who approved it
    /// are independent. Read only the votes still responsible for this
    /// state. Concurrent approvals can name several people for one edit.
    fn reviewers(
        &mut self,
        obj: &ObjId,
        state: &str,
        version: &str,
        tracked: bool,
    ) -> Result<Vec<Value>> {
        let (key, marker, check_version) = match state {
            "accepted" => ("acceptedBy", history::APPROVAL, true),
            "closed" => ("closed", history::CLOSE, tracked),
            "open" => ("reopened", history::REOPEN, false),
            _ => return Ok(Vec::new()),
        };
        let hashes = self
            .doc
            .get_all(obj, key)?
            .into_iter()
            .filter(|(vote, _)| !check_version || vote.to_str() == Some(version))
            .filter_map(|(_, op)| self.doc.hash_for_opid(&op))
            .collect::<Vec<_>>();
        let mut decisions = Vec::new();
        for hash in hashes {
            let Some(meta) = self.doc.get_change_meta_by_hash(&hash) else {
                continue;
            };
            if meta.message.as_deref() != Some(marker) {
                continue;
            }
            if let Some(author) = authorship::name(&meta.actor) {
                decisions.push((
                    meta.timestamp.max(0).saturating_mul(1000),
                    hash.to_string(),
                    author.to_string(),
                ));
            }
        }
        decisions.sort();
        Ok(decisions.into_iter().map(|(time, hash, author)| {
            json!({"id":format!("decision.{hash}"),"author":author,"time":time})
        }).collect())
    }

    // If both writers submitted the same draft, display one consistent
    // owner after sync. Replies and approval markers stay independent.
    fn submission(&self, obj: &ObjId) -> Result<Option<Note>> {
        Ok(self
            .doc
            .get_all(obj, "submittedBy")?
            .into_iter()
            .filter_map(|(value, _)| serde_json::from_str::<Note>(value.to_str()?).ok())
            .min_by(|a, b| (a.time, &a.author).cmp(&(b.time, &b.author))))
    }

    fn list_suggestions(&mut self, file: &ObjId, request: &Value) -> Result<Value> {
        let mut rows = vec![];
        let keys: Vec<String> = match request.get("threads") {
            Some(ids) => ids
                .as_array()
                .context("Missing review IDs")?
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect::<BTreeSet<_>>()
                .into_iter()
                .collect(),
            None => self.doc.keys(file).collect(),
        };
        for key in keys
            .into_iter()
            .filter(|k| k.starts_with(PREFIX) || k.starts_with(TRACKED))
        {
            let Some((_, obj)) = self.doc.get(file, key.as_str())? else {
                continue;
            };
            let tracked = key.starts_with(TRACKED);
            let Ok((mut proposal, version)) = self.proposal_version(&obj, tracked) else {
                continue;
            };
            let (state, diverged) = self.review_state(&obj, tracked, version)?;
            if let Some(note) = self.submission(&obj)? {
                proposal.note = note;
            }
            let Ok(placement) = self.comment_placement(&obj, &mut proposal) else {
                continue;
            };
            let version = placement
                .as_ref()
                .map(|m| m.version.clone())
                .unwrap_or_else(|| version.to_string());
            let mut replies = Vec::<(String, Note)>::new();
            for reply in self.doc.keys(&obj).filter(|k| k.starts_with("reply.")) {
                if let Some((value, _)) = self.doc.get(&obj, reply.as_str())? {
                    if let Some(note) = value.to_str().and_then(|s| serde_json::from_str(s).ok()) {
                        replies.push((reply, note));
                    }
                }
            }
            // A reply may cross a withdrawal while the two Macs are
            // disconnected. Keep that discussion in Closed for both writers.
            if state == "withdrawn" && replies.is_empty() {
                continue;
            }
            replies.sort_by(|(x, a), (y, b)| (a.time, x).cmp(&(b.time, y)));
            let replies = replies
                .into_iter()
                .map(|(id, note)| {
                    json!({
                        "id":id,"author":note.author,"time":note.time,"text":note.text
                    })
                })
                .collect::<Vec<_>>();
            rows.push(
                json!({"id":key,"proposal":proposal,"replies":replies,"state":state,
                "diverged":diverged,"tracked":tracked,"version":version,"placement":placement.map(|m|m.detail),
                "reviewers":self.reviewers(&obj, state, &version, tracked)?,
                "round":self.review_round(&obj, state)?}),
            );
        }
        Ok(json!({"items":rows}))
    }

    pub(crate) fn suggestion_request(&mut self, id: &str, op: &str, v: &Value) -> Result<Value> {
        let file = self.object(id)?;
        if op == "suggestions" {
            let mut rows = self.list_suggestions(&file, v)?;
            // A native client can ask for the same validated UTF-16 range used
            // by acceptance. Never locate a moved passage by its text alone.
            if v["ranges"] == true {
                let items = rows["items"]
                    .as_array_mut()
                    .context("Missing discussion list")?;
                if !items.is_empty() {
                    let source: Vec<_> = self.text(id)?.encode_utf16().collect();
                    for row in items {
                        if row["placement"]["ambiguous"] == true {
                            continue;
                        }
                        let proposal: Proposal = serde_json::from_value(row["proposal"].clone())?;
                        if let Ok((start, end)) = proposal.span(self, id, &source) {
                            row["start"] = json!(start);
                            row["end"] = json!(end);
                        }
                    }
                }
            }
            return Ok(rows);
        }
        ensure!(
            self.entries()?.iter().any(|f| f.id == id && f.is_text()),
            "Source file unavailable"
        );
        if op == "track" {
            return self.track(id, &file, v);
        }
        let before = self.version();
        let key = if op == "propose" {
            let mut p = Proposal {
                a: string(v, "a")?.into(),
                b: string(v, "b")?.into(),
                original: string(v, "original")?.into(),
                replacement: string(v, "replacement")?.into(),
                note: self.review_note(v)?,
                last: None,
            };
            ensure!(
                p.valid(),
                "Change the selected text or add a comment. Each passage can be up to 64 KiB."
            );
            let (_, end) = p.span(self, id, &self.text(id)?.encode_utf16().collect::<Vec<_>>())?;
            p.pin_last(self, id, end)?;
            let key = format!("{PREFIX}{}", uid());
            let data = serde_json::to_string(&p)?;
            let obj = self.doc.put_object(&file, key.as_str(), ObjType::Map)?;
            self.doc.put(&obj, "data", data)?;
            key
        } else {
            let key = string(v, "thread")?;
            ensure!(
                (key.starts_with(PREFIX) || key.starts_with(TRACKED))
                    && key.len() == PREFIX.len() + 22,
                "Invalid suggestion ID"
            );
            let (_, obj) = self
                .doc
                .get(&file, key)?
                .context("Suggestion unavailable")?;
            let tracked = key.starts_with(TRACKED);
            let (mut proposal, version) = self.proposal_version(&obj, tracked)?;
            let placement = self.comment_placement(&obj, &mut proposal)?;
            let (state, diverged) = self.review_state(&obj, tracked, version)?;
            let reopening = op == "reopenSuggestion";
            ensure!(
                state == if reopening { "closed" } else { "open" },
                "The status of this discussion changed. Review it again."
            );
            ensure!(
                v["round"].as_str().unwrap_or_default() == self.review_round(&obj, state)?,
                "This discussion was reviewed again. Check its current status."
            );
            if tracked && op != "replySuggestion" {
                ensure!(
                    v["version"] == version.to_string(),
                    "This suggestion has been revised. Review the latest text."
                );
            }
            if placement.is_some() || op == "reattachComment" {
                let shown = placement
                    .as_ref()
                    .map(|item| item.version.clone())
                    .unwrap_or_else(|| version.to_string());
                ensure!(
                    v["version"] == shown,
                    "This comment moved. Review its new location first."
                );
            }
            match op {
                "reattachComment" => {
                    ensure!(!tracked, "Only a comment can move to another passage.");
                    self.reattach_comment(
                        &obj,
                        id,
                        proposal,
                        placement.is_some_and(|item| item.ambiguous),
                        v,
                    )?;
                }
                "replySuggestion" => {
                    let note = self.review_note(v)?;
                    ensure!(!note.text.is_empty(), "Write a comment first.");
                    self.doc.put(
                        &obj,
                        format!("reply.{}", uid()),
                        serde_json::to_string(&note)?,
                    )?;
                }
                "reopenSuggestion" => {
                    ensure!(
                        self.doc.get(&obj, "accepted")?.is_none(),
                        "Accepted edits cannot be reopened."
                    );
                    // A resolved comment can always be discussed. A rejected
                    // edit may only re-enter the preview at its exact source.
                    if proposal.original != proposal.replacement {
                        proposal.span(
                            self,
                            id,
                            &self.text(id)?.encode_utf16().collect::<Vec<_>>(),
                        )?;
                    }
                    self.doc.delete(&obj, "closed")?;
                    self.doc.put(&obj, "reopened", true)?;
                }
                "closeSuggestion" => {
                    if tracked {
                        self.doc.put(&obj, "closed", version.to_string())?;
                    } else {
                        self.doc.put(&obj, "closed", true)?;
                    }
                }
                "acceptSuggestion" if tracked => {
                    ensure!(!diverged, "Review the overlapping changes separately.");
                    self.accept_tracked(id, key, &obj, proposal, version)?;
                }
                "acceptSuggestion" => self.accept_suggestion(id, key, &obj)?,
                _ => bail!("Unknown review action"),
            }
            // Never stamp the canonical source change with the reviewer's
            // identity. Both Macs must still generate identical source ops
            // if they approve the same suggestion while disconnected.
            if op == "acceptSuggestion"
                && self.writer().is_some()
                && v["time"].as_i64().is_some_and(|t| t > 0)
            {
                self.doc.put(&obj, "acceptedBy", version.to_string())?;
            }
            key.to_owned()
        };
        if self.doc.pending_ops() > 0 {
            let marker = match op {
                "propose" if v["original"] != v["replacement"] => history::SUGGEST,
                "acceptSuggestion" => history::APPROVAL,
                "closeSuggestion" => history::CLOSE,
                "reopenSuggestion" => history::REOPEN,
                _ => history::DISCUSS,
            };
            let time = v["time"].as_i64().unwrap_or_default().max(0) / 1000;
            self.doc.commit_with(
                CommitOptions::default()
                    .with_message(marker)
                    .with_time(time),
            );
        }
        let bytes = self.delta(&before)?;
        Ok(json!({"id":key,"data":encode(&bytes),"token":digest(&bytes)}))
    }

    /// Build the same immutable edit at the proposal's creation point on
    /// every reviewer. Concurrent accepts then have one Automerge hash. Never
    /// run a pre-encoded change supplied by another user. First check the
    /// current text, then verify the exact merged result on a scratch copy.
    fn accept_suggestion(&mut self, id: &str, key: &str, obj: &ObjId) -> Result<()> {
        let (p, head) = self.proposal(obj)?;
        ensure!(p.original != p.replacement, "Use Resolve for comments.");
        let mut expected: Vec<u16> = self.text(id)?.encode_utf16().collect();
        let (start, end) = p.span(self, id, &expected)?;
        expected.splice(start..end, p.replacement.encode_utf16());
        let expected = String::from_utf16(&expected)?;
        ensure!(expected.len() <= 4 * 1024 * 1024, "Source file too large");
        let next = self
            .doc
            .get_change_meta_by_hash(&head)
            .context(STALE)?
            .max_op
            .checked_add(1)
            .context(STALE)?;
        let mut scratch = self.fork();
        let seed = blake3::hash(format!("Coset acceptance/{head}/{id}/{key}").as_bytes());
        let identity: [u8; 16] = seed.as_bytes()[..16].try_into()?;
        scratch
            .doc
            .set_actor(authorship::labelled_actor(identity, Some(&p.note.author)));
        scratch.doc.isolate(&[head]);
        let file = scratch.object(id)?;
        let (_, thread) = scratch.doc.get(&file, key)?.context(STALE)?;
        let (from, to) = p.span(
            &scratch,
            id,
            &scratch.text(id)?.encode_utf16().collect::<Vec<_>>(),
        )?;
        let body = scratch.body(id)?;
        scratch
            .doc
            .splice_text(&body, from, (to - from) as isize, &p.replacement)?;
        scratch.doc.put(&file, "live", encode(&identity))?;
        scratch.doc.put(&thread, "accepted", true)?;
        // Even when isolated, Automerge allocates counters from the latest
        // local clock. Assign this single-use actor counters starting just
        // after the proposal. The only internal references in this splice
        // are links between successive inserted characters.
        use automerge::{
            legacy::{ElementId, Key, ObjectId},
            Change,
        };
        let hash = scratch
            .doc
            .commit_with(CommitOptions::default().with_message(history::ACCEPT))
            .context(STALE)?;
        let mut change = scratch
            .doc
            .get_change_by_hash(&hash)
            .context(STALE)?
            .decode();
        ensure!(change.seq == 1 && change.deps == [head], STALE);
        let offset = change.start_op.get().checked_sub(next).context(STALE)?;
        for op in &mut change.operations {
            ensure!(
                !op.pred.iter().any(|id| id.actor() == &change.actor_id),
                STALE
            );
            ensure!(
                !matches!(&op.obj,ObjectId::Id(id) if id.actor()==&change.actor_id),
                STALE
            );
            if let Key::Seq(ElementId::Id(parent)) = &mut op.key {
                if parent.actor() == &change.actor_id {
                    ensure!(
                        op.insert && parent.counter() >= change.start_op.get(),
                        STALE
                    );
                    parent.0 -= offset;
                }
            }
        }
        change.start_op = next.try_into()?;
        change.hash = None;
        let packet = Change::from(change);
        let delta = packet.raw_bytes();
        let mut trial = self.fork();
        trial.receive(delta)?;
        ensure!(
            trial.text(id)? == expected && !trial.missing_dependencies(),
            STALE
        );
        self.receive(delta)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::editor::handle;
    fn suggest(
        d: &mut Replica,
        id: &str,
        start: usize,
        before: &str,
        after: &str,
        note: &str,
    ) -> Result<String> {
        let q = json!({"op":"propose","id":id,"original":before,"replacement":after,
           "a":d.mark(id,start)?,"b":d.mark(id,start+before.encode_utf16().count())?,"comment":note,"time":1234});
        Ok(handle(d, &q)?["id"].as_str().unwrap().to_owned())
    }
    fn act(d: &mut Replica, id: &str, key: &str, op: &str, comment: &str) -> Result<Vec<u8>> {
        let q = json!({"op":op,"id":id,"thread":key,"comment":comment});
        decode(handle(d, &q)?["data"].as_str().unwrap())
    }
    fn first(d: &mut Replica, id: &str) -> Value {
        handle(d, &json!({"op":"suggestions","id":id})).unwrap()["items"][0].clone()
    }
    #[test]
    fn concurrent_accepts_are_one_edit_even_after_unrelated_offline_work() -> Result<()> {
        let mut a = Replica::new();
        a.set_writer(Some("alice"))?;
        let id = a.new_text("proof.tex", "👍 old result. A second old one.")?;
        let files = a.entries()?;
        let mut old = a.fork();
        let pre = a.version();
        let key = suggest(&mut a, &id, 3, "old", "new β", "Reason")?;
        old.receive(&a.delta(&pre)?)?;
        assert_eq!(files, old.entries()?);
        assert_eq!(old.text(&id)?, "👍 old result. A second old one.");
        let mut b = Replica::load(&old.snapshot())?;
        b.set_writer(Some("bob"))?;
        let mut c = old.fork();
        let start = a.version();
        a.splice(&id, 0, 0, "Start: ")?;
        a.rename(&id, "lemma.tex")?;
        b.splice(&id, b.length(&id)?, 0, " Appended.")?;
        act(&mut b, &id, &key, "replySuggestion", "Good")?;
        act(&mut a, &id, &key, "replySuggestion", "Thanks")?;
        let one = act(&mut a, &id, &key, "acceptSuggestion", "")?;
        let two = act(&mut b, &id, &key, "acceptSuggestion", "")?;
        assert_eq!(digest(&one), digest(&two));
        act(&mut c, &id, &key, "closeSuggestion", "")?;
        let x = a.delta(&start)?;
        let y = b.delta(&start)?;
        a.receive(&y)?;
        b.receive(&x)?;
        a.merge(&mut c)?;
        b.merge(&mut c)?;
        let text = "Start: 👍 new β result. A second old one. Appended.";
        assert_eq!(a.text(&id)?, text);
        assert_eq!(b.text(&id)?, text);
        assert_eq!(a.version(), b.version());
        assert_eq!(a.entries()?[0].path, "lemma.tex");
        assert_eq!(first(&mut a, &id)["replies"].as_array().unwrap().len(), 2);
        assert_eq!(first(&mut b, &id)["state"], "accepted");
        assert_eq!(first(&mut b, &id)["proposal"]["note"]["author"], "alice");
        assert!(act(&mut b, &id, &key, "acceptSuggestion", "").is_err());
        Ok(())
    }
    #[test]
    fn independent_accepts_survive_reload_unicode_and_unequal_clocks() -> Result<()> {
        for (original, replacement) in [
            ("é", ""),
            ("", "∈ 𐐷"),
            ("é", "\\textit{𐐷} 🌿"),
            ("e\u{301}", "é"),
            (
                "old phrase",
                "a much longer\n\\begin{proof}Yes.\\end{proof}",
            ),
        ] {
            let mut a = Replica::new();
            a.set_writer(Some("noether"))?;
            let prefix = "👍 first: ";
            let initial = format!("{prefix}{original} and last");
            let id = a.new_text("proof.tex", &initial)?;
            let key = suggest(
                &mut a,
                &id,
                prefix.encode_utf16().count(),
                original,
                replacement,
                "please check",
            )?;
            let mut b = Replica::load(&a.snapshot())?;
            let base = b.version();
            for _ in 0..15 {
                b.splice(&id, 0, 0, "τ")?;
            }
            a.splice(&id, a.length(&id)?, 0, "!")?;
            let extra = b.new_text("extra.tex", "Another file")?;
            b.splice(&extra, 0, 0, "New ")?;
            let a1 = act(&mut a, &id, &key, "acceptSuggestion", "")?;
            let b1 = act(&mut b, &id, &key, "acceptSuggestion", "")?;
            assert_eq!(a1, b1);
            let (left, right) = (a.delta(&base)?, b.delta(&base)?);
            a.receive(&right)?;
            b.receive(&left)?;
            let mut c = Replica::load(&b.snapshot())?;
            assert_eq!(first(&mut c, &id)["state"], "accepted");
            assert_eq!(
                a.text(&id)?,
                format!("{}{prefix}{replacement} and last!", "τ".repeat(15))
            );
            assert_eq!(c.text(&id)?, a.text(&id)?);
            assert_eq!(a.text(&extra)?, "New Another file");
            assert_eq!(a.version(), c.version());
            assert!(!c.missing_dependencies());
        }
        Ok(())
    }

    #[test]
    fn stale_passage_does_not_replace_the_next_identical_word() -> Result<()> {
        let mut a = Replica::new();
        let id = a.new_text("main.tex", "word word word")?;
        let k = suggest(&mut a, &id, 5, "word", "test", "")?;
        a.splice(&id, 5, 4, "changed")?;
        let v = a.version();
        assert!(act(&mut a, &id, &k, "acceptSuggestion", "").is_err());
        assert_eq!(a.version(), v);
        act(&mut a, &id, &k, "closeSuggestion", "")?;
        assert_eq!(first(&mut a, &id)["state"], "closed");
        assert_eq!(a.text(&id)?, "word changed word");
        assert!(act(&mut a, &id, &k, "replySuggestion", "late reply").is_err());
        Ok(())
    }
    fn move_to(
        d: &mut Replica,
        id: &str,
        key: &str,
        start: usize,
        text: &str,
        version: &Value,
    ) -> Result<Value> {
        let q = json!({"op":"reattachComment","id":id,"thread":key,"original":text,"version":version,
            "a":d.mark(id,start)?,"b":d.mark(id,start+text.encode_utf16().count())?, "time":2000});
        handle(d, &q)
    }

    #[test]
    fn comments_follow_the_last_scalar_and_can_move_only_after_a_rewrite() -> Result<()> {
        let mut a = Replica::new();
        a.set_writer(Some("noether"))?;
        let id = a.new_text("proof.tex", "A 👍. word word")?;
        let k = suggest(&mut a, &id, 0, "A 👍", "A 👍", "Is this clear?")?;
        let original = first(&mut a, &id);
        a.splice(&id, 4, 1, "!")?;
        assert!(move_to(&mut a, &id, &k, 6, "word", &original["version"]).is_err());
        a.splice(&id, 0, 4, "Then")?;
        act(&mut a, &id, &k, "replySuggestion", "Clearer now")?;
        let before = a.entries()?;
        let head = a.version();
        assert!(move_to(&mut a, &id, &k, 6, "worm", &original["version"]).is_err());
        assert!(move_to(&mut a, &id, &k, 6, "word", &json!("stale")).is_err());
        assert_eq!(a.version(), head);
        a.set_writer(Some("hilbert"))?;
        move_to(&mut a, &id, &k, 11, "word", &original["version"])?;
        let mut b = Replica::load(&a.snapshot())?;
        let row = first(&mut b, &id);
        assert_eq!(row["proposal"]["a"], b.mark(&id, 11)?);
        assert_ne!(row["version"], original["version"]);
        assert_eq!(row["proposal"]["note"]["author"], "noether");
        assert_eq!(row["placement"]["author"], "hilbert");
        assert_eq!(row["placement"]["from"], "A 👍");
        assert_eq!(row["replies"][0]["text"], "Clearer now");
        assert_eq!(row["id"], k);
        assert_eq!(b.entries()?, before);
        assert_eq!(b.text(&id)?, "Then! word word");
        assert!(act(&mut b, &id, &k, "closeSuggestion", "").is_err());
        handle(
            &mut b,
            &json!({"op":"closeSuggestion","id":id,"thread":k,"version":row["version"]}),
        )?;
        assert_eq!(first(&mut b, &id)["state"], "closed");
        Ok(())
    }

    #[test]
    fn conflicting_comment_locations_require_an_explicit_choice() -> Result<()> {
        let mut a = Replica::new();
        let id = a.new_text("proof.tex", "one two three")?;
        let key = suggest(&mut a, &id, 0, "one", "one", "Replace?")?;
        a.splice(&id, 0, 3, "One")?;
        let original = first(&mut a, &id);
        let mut b = a.fork();
        move_to(&mut a, &id, &key, 4, "two", &original["version"])?;
        let moved = first(&mut a, &id);
        move_to(&mut b, &id, &key, 8, "three", &original["version"])?;
        a.merge(&mut b)?;
        b.merge(&mut a)?;
        let conflict = first(&mut a, &id);
        assert_eq!(conflict, first(&mut b, &id));
        assert_eq!(conflict["placement"]["ambiguous"], true);
        assert!(move_to(&mut a, &id, &key, 0, "One", &moved["version"]).is_err());
        move_to(&mut a, &id, &key, 0, "One", &conflict["version"])?;
        b.merge(&mut a)?;
        let resolved = first(&mut b, &id);
        assert_eq!(resolved["proposal"]["original"], "One");
        assert!(resolved["placement"]["ambiguous"].is_null());
        assert_eq!(b.text(&id)?, "One two three");
        Ok(())
    }

    #[test]
    fn reopens_the_same_discussion_and_refuses_a_later_decision() -> Result<()> {
        let mut a = Replica::new();
        let id = a.new_text("main.tex", "A short proof")?;
        let key = suggest(&mut a, &id, 2, "short", "short", "Is this needed?")?;
        let files = a.entries()?;
        act(&mut a, &id, &key, "replySuggestion", "Maybe")?;
        act(&mut a, &id, &key, "closeSuggestion", "")?;
        let closed = first(&mut a, &id);
        let reopen = json!({"op":"reopenSuggestion","thread":key,"id":id,"round":closed["round"]});
        let mut b = a.fork();
        let prior = a.version();
        handle(&mut a, &reopen)?;
        handle(&mut b, &reopen)?;
        a.receive(&b.delta(&prior)?)?;
        let opened = first(&mut a, &id);
        assert_eq!(opened["state"], "open");
        assert_eq!(opened["replies"][0]["text"], "Maybe");
        assert!(act(&mut a, &id, &key, "closeSuggestion", "").is_err());
        handle(
            &mut a,
            &json!({"op":"closeSuggestion","thread":key,"id":id,"round":opened["round"]}),
        )?;
        let before = a.version();
        assert!(handle(&mut a, &reopen).is_err());
        assert_eq!(before, a.version());
        assert_eq!(files, a.entries()?);
        assert_eq!(a.text(&id)?, "A short proof");
        Ok(())
    }
    #[test]
    fn rejected_edits_reopen_only_at_the_original_text_and_never_undo_acceptance() -> Result<()> {
        let mut a = Replica::new();
        let id = a.new_text("main.tex", "A short proof")?;
        let key = suggest(&mut a, &id, 2, "short", "new", "")?;
        let mut reviewer = a.fork();
        let prior = a.version();
        act(&mut a, &id, &key, "closeSuggestion", "")?;
        let closed = first(&mut a, &id);
        let reopen = json!({"op":"reopenSuggestion","thread":key,"id":id,"round":closed["round"]});
        let mut stale = a.fork();
        stale.splice(&id, 2, 5, "long")?;
        assert!(handle(&mut stale, &reopen).is_err());
        handle(&mut a, &reopen)?;
        assert_eq!(first(&mut a, &id)["state"], "open");
        assert_eq!(a.text(&id)?, "A short proof");
        act(&mut reviewer, &id, &key, "acceptSuggestion", "")?;
        a.receive(&reviewer.delta(&prior)?)?;
        assert_eq!(first(&mut a, &id)["state"], "accepted");
        assert!(handle(&mut a, &reopen).is_err());
        assert_eq!(a.text(&id)?, "A new proof");
        Ok(())
    }
    #[test]
    fn insert_delete_and_resolve_without_text_are_distinct() -> Result<()> {
        let mut a = Replica::new();
        let id = a.new_text("main.tex", "abc")?;
        let k = suggest(&mut a, &id, 1, "", "new", "")?;
        act(&mut a, &id, &k, "acceptSuggestion", "")?;
        assert_eq!(a.text(&id)?, "anewbc");
        let k = suggest(&mut a, &id, 1, "new", "", "")?;
        act(&mut a, &id, &k, "acceptSuggestion", "")?;
        assert_eq!(a.text(&id)?, "abc");
        let k = suggest(&mut a, &id, 0, "abc", "abc", "Question")?;
        let files = a.entries()?;
        assert!(act(&mut a, &id, &k, "acceptSuggestion", "").is_err());
        act(&mut a, &id, &k, "closeSuggestion", "")?;
        assert_eq!(files, a.entries()?);
        assert!(suggest(&mut a, &id, 0, "abc", "abc", "  ").is_err());
        assert!(suggest(&mut a, &id, 0, "abc", "\0", "").is_err());
        assert!(suggest(&mut a, &id, 0, "abc", &"x".repeat(MAX_TEXT + 1), "").is_err());
        Ok(())
    }
}
