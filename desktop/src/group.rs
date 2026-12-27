//! An Insert session or one macro can touch several disjoint passages.
//! Keep the exact runs of untouched text while the command executes. This
//! preserves collaborators' later insertions between our changes, even for
//! repeated words where an after-the-fact text diff would be ambiguous.
use crate::history::{History, Inverse, Step};
use anyhow::{ensure, Context, Result};
use coset_core::Replica;

struct Run {
    original: usize,
    current: usize,
    len: usize,
}

pub(crate) struct Command {
    depth: usize,
    original: Vec<u16>,
    untouched: Vec<Run>,
}

impl History {
    pub(super) fn evict(&mut self) {
        if let Some(c) = self.command.as_mut() {
            if c.depth > 0 {
                c.depth -= 1;
            } else {
                self.command = None;
            }
        }
    }

    pub fn begin(&mut self, text: &str) {
        self.split();
        let original: Vec<_> = text.encode_utf16().collect();
        let untouched = vec![Run {
            original: 0,
            current: 0,
            len: original.len(),
        }];
        self.command = Some(Command {
            depth: self.undo.len(),
            original,
            untouched,
        });
    }

    pub fn splice(&mut self, from: usize, removed: usize, added: usize) {
        let Some(command) = self.command.as_mut() else {
            return;
        };
        let end = from + removed;
        let mut next = Vec::with_capacity(command.untouched.len() + 1);
        for run in std::mem::take(&mut command.untouched) {
            let stop = run.current + run.len;
            if run.current < from {
                next.push(Run {
                    len: stop.min(from) - run.current,
                    ..run
                });
            }
            if stop > end {
                let start = run.current.max(end);
                next.push(Run {
                    original: run.original + (start - run.current),
                    current: start - removed + added,
                    len: stop - start,
                });
            }
        }
        command.untouched = next;
    }

    pub fn finish(&mut self, doc: &Replica, id: &str) -> Result<()> {
        let Some(mut cmd) = self.command.take() else {
            return Ok(());
        };
        if self.undo.len() <= cmd.depth + 1 {
            self.split();
            return Ok(());
        }
        let current: Vec<_> = doc.text(id)?.encode_utf16().collect();
        let mut edits = vec![];
        let (mut original, mut at) = (0, 0);
        cmd.untouched.push(Run {
            original: cmd.original.len(),
            current: current.len(),
            len: 0,
        });
        for run in cmd.untouched {
            let before = cmd
                .original
                .get(original..run.original)
                .context("Invalid original range")?;
            let after = current
                .get(at..run.current)
                .context("Invalid edited range")?;
            if before != after {
                edits.push(Inverse {
                    start: doc.mark(id, at)?,
                    end: doc.mark(id, run.current)?,
                    expected: String::from_utf16(after)?,
                    replace: String::from_utf16(before)?,
                    group: None,
                });
            }
            original = run.original + run.len;
            at = run.current + run.len;
            // A mismatched run means we observed a different source. Leave
            // the individual inverse edits intact in that case.
            ensure!(
                cmd.original
                    .get(run.original..original)
                    .context("Invalid original span")?
                    == current
                        .get(run.current..at)
                        .context("Invalid source span")?,
                "The command's source changed."
            );
        }
        self.undo.truncate(cmd.depth);
        if !edits.is_empty() {
            self.record(Step::Batch(vec![(id.into(), edits)]));
        }
        self.split();
        Ok(())
    }
}
