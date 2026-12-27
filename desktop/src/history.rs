//! Undo replays an inverse splice in the current replica. It may move past
//! another writer's insertion, but must never delete their intervening text.
use anyhow::{Context, Result};
use coset_core::Replica;

#[derive(Clone)]
pub struct Inverse {
    pub start: String,
    pub end: String,
    pub expected: String,
    pub replace: String,
    pub group: Option<u64>,
}

pub fn length(s: &str) -> usize {
    s.encode_utf16().count()
}

pub fn span(text: &str, start: usize, end: usize) -> Result<&str> {
    let mut pos = 0;
    let mut from = None;
    for (i, c) in text.char_indices().chain([(text.len(), '\0')]) {
        if pos == start {
            from = Some(i);
        }
        if pos == end {
            return Ok(&text[from.context("Invalid edit boundary")?..i]);
        }
        if pos > end {
            break;
        }
        pos += c.len_utf16();
    }
    anyhow::bail!("Invalid UTF-16 edit boundary")
}

impl Inverse {
    pub fn locate(&self, doc: &Replica, id: &str) -> Result<usize> {
        let text: Vec<_> = doc.text(id)?.encode_utf16().collect();
        Ok(coset_core::editor::undo_range(
            doc,
            id,
            &text,
            &self.start,
            Some(&self.end),
            &self.expected,
        )?
        .start)
    }
}

#[derive(Clone)]
pub enum Step {
    Text(Inverse),
    Batch(Vec<(String, Vec<Inverse>)>),
    Track {
        edits: Vec<serde_json::Value>,
        group: Option<u64>,
        caret: usize,
        other: usize,
    },
}

#[derive(Default)]
pub struct History {
    pub(crate) command: Option<crate::group::Command>,
    pub undo: Vec<Step>,
    pub redo: Vec<Step>,
}

impl History {
    pub fn split(&mut self) {
        self.command = None;
        match self.undo.last_mut() {
            Some(Step::Text(last)) => last.group = None,
            Some(Step::Track { group, .. }) => *group = None,
            _ => {}
        }
    }

    pub fn record(&mut self, step: Step) {
        if matches!(step, Step::Track { .. }) {
            self.command = None;
        }
        self.redo.clear();
        match (self.undo.last_mut(), &step) {
            (
                Some(Step::Track {
                    edits: old,
                    group: g,
                    other,
                    ..
                }),
                Step::Track {
                    edits,
                    group,
                    other: next,
                    ..
                },
            ) if g.is_some()
                && g == group
                && edits.len() == 1
                && old.len() == 1
                && old[0]["file"] == edits[0]["file"]
                && old[0]["thread"] == edits[0]["thread"] =>
            {
                old[0]["version"] = edits[0]["version"].clone();
                *other = *next;
                if old[0]["withdraw"] == true && old[0]["version"] == "withdrawn" {
                    self.undo.pop();
                }
                return;
            }
            _ => {}
        }
        if self.undo.len() >= 512 {
            self.evict();
            self.undo.remove(0);
        }
        self.undo.push(step);
    }

    pub fn replayed(&mut self, redo: bool, step: Step) {
        let (source, target) = if redo {
            (&mut self.redo, &mut self.undo)
        } else {
            (&mut self.undo, &mut self.redo)
        };
        let prior = source.pop();
        // Undo creates a fresh version even when the words match the version
        // before the last keystroke. Rebase only the directly preceding
        // local action for each thread. Never relax a remote version guard.
        if let (Some(Step::Track { edits, .. }), Step::Track { edits: updated, .. }) =
            (prior, &step)
        {
            for (applied, now) in edits.iter().zip(updated) {
                for earlier in source.iter_mut().rev() {
                    if let Step::Track { edits: rows, .. } = earlier {
                        if let Some(row) = rows.iter_mut().find(|row| {
                            row["file"] == applied["file"] && row["thread"] == applied["thread"]
                        }) {
                            if row["version"] == applied["prior"] {
                                row["version"] = now["version"].clone();
                            }
                            break;
                        }
                    }
                }
            }
        }
        target.push(step);
        self.split();
    }
}
