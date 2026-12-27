//! Atomic undo of disjoint source edits, including an environment's two
//! delimiters. A changed passage in any participating file aborts the
//! entire operation before its first splice.
use super::*;

struct Piece {
    from: usize,
    before: String,
    after: String,
}

impl Session {
    pub(super) fn batch(&mut self, cmd: &Value, replay: Option<bool>) -> Result<Value> {
        let op = field(cmd, "op")?;
        self.check(op)?;
        let focus = field(cmd, "id")?;
        let source = if op == "editFiles" {
            cmd["files"].as_array().context("Missing files")?.clone()
        } else if op == "acceptSuggestion" {
            let key = field(cmd, "thread")?;
            let listing = editor::handle(
                &mut self.doc,
                &json!({"op":"listSuggestions","files":[focus],
                "threads":[key],"ranges":true}),
            )?;
            let row = &listing["items"][0];
            ensure!(
                row["start"].is_u64() && row["state"] == "open" && row["version"] == cmd["version"],
                "This suggestion no longer matches the original."
            );
            vec![json!({"id":focus,"edits":[{"start":row["start"],
                "before":row["proposal"]["original"],"text":row["proposal"]["replacement"],
                "delete":length(field(&row["proposal"],"original")?)}]})]
        } else {
            vec![cmd.clone()]
        };
        ensure!(
            !source.is_empty() && source.len() <= 512 && source.iter().any(|e| e["id"] == focus),
            "Select the edited source first."
        );
        let mut plan = vec![];
        for file in &source {
            let id = field(file, "id")?;
            let input = file["edits"].as_array().context("Missing edits")?;
            ensure!(
                !input.is_empty() && input.len() <= 32768,
                "Choose fewer changes."
            );
            let text = self.doc.text(id)?.encode_utf16().collect::<Vec<_>>();
            let mut pieces: Vec<Piece> = Vec::new();
            for e in input {
                let from = e["start"].as_u64().context("Missing edit offset")? as usize;
                let n = e["delete"].as_u64().context("Missing edit length")? as usize;
                let to = from.checked_add(n).context("Invalid edit")?;
                let before = String::from_utf16(text.get(from..to).context("Invalid range")?)?;
                let after = field(e, "text")?;
                if let Some(expected) = e["before"].as_str() {
                    ensure!(
                        before == expected,
                        "This selection changed. Review it again."
                    );
                }
                if let Some(last) = pieces.last_mut() {
                    let end = last.from + length(&last.before);
                    ensure!(from >= end, "Changes overlap.");
                    if from == end {
                        last.before += &before;
                        last.after += after;
                        continue;
                    }
                }
                pieces.push(Piece {
                    from,
                    before,
                    after: after.to_owned(),
                });
            }
            plan.push((id.to_string(), pieces));
        }
        let mut delta = self.change(cmd)?;
        if field(&delta, "data")?.is_empty() {
            return Ok(delta);
        }
        self.failed = true;
        let h = self.histories.entry(focus.to_owned()).or_default();
        if plan.len() == 1 && replay.is_none() && op != "acceptSuggestion" {
            for p in plan[0].1.iter().rev() {
                h.splice(p.from, length(&p.before), length(&p.after));
            }
        } else {
            h.split();
        }
        let mut inverse = vec![];
        let mut caret = 0;
        for (id, pieces) in plan {
            let mut edits = vec![];
            let mut minus = 0;
            let mut plus = 0;
            for piece in pieces {
                let start = piece.from - minus + plus;
                let end = start + length(&piece.after);
                if id == focus && edits.is_empty() {
                    caret = end;
                }
                minus += length(&piece.before);
                plus += length(&piece.after);
                edits.push(Inverse {
                    start: self.doc.mark(&id, start)?,
                    end: self.doc.mark(&id, end)?,
                    expected: piece.after,
                    replace: piece.before,
                    group: None,
                });
            }
            inverse.push((id, edits));
        }
        let history = self.histories.entry(focus.to_owned()).or_default();
        let step = Step::Batch(inverse);
        if let Some(redo) = replay {
            history.replayed(redo, step)
        } else {
            history.record(step)
        }
        self.failed = false;
        delta["caret"] = json!(caret);
        delta["batch"] = json!(true);
        Ok(delta)
    }

    pub(super) fn replay_batch(
        &mut self,
        focus: &str,
        redo: bool,
        steps: Vec<(String, Vec<Inverse>)>,
    ) -> Result<Value> {
        let mut files = vec![];
        for (id, group) in steps {
            let mut edits = vec![];
            let current = self.doc.text(&id)?.encode_utf16().collect::<Vec<_>>();
            for item in group {
                let range = editor::undo_range(
                    &self.doc,
                    &id,
                    &current,
                    &item.start,
                    Some(&item.end),
                    &item.expected,
                )?;
                edits.push(json!({"start":range.start,"delete":range.len(),"before":item.expected,"text":item.replace}));
            }
            files.push(json!({"id":id,"edits":edits}));
        }
        self.batch(
            &json!({"id":focus,"op":"editFiles","files":files}),
            Some(redo),
        )
    }
}
