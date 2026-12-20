//! Private, three-way comparison. All coordinates below are UTF-16. Follow
//! surviving Automerge characters, never search a new draft for the first
//! occurrence of the words a writer selected.
use super::*;
use automerge::PatchAction;
use std::collections::HashMap;
use std::ops::Range;
use std::sync::Arc;

const AMBIGUOUS: &str = "The surrounding text changed too. Coset can’t place this passage safely. Review it in the source.";
const LARGE: &str =
    "This passage is too large for one suggestion. Select a shorter passage in the editor.";
const LIMIT: usize = 4096;

#[derive(Debug, Serialize)]
pub struct Passage {
    pub start: usize,
    pub base: String,
    pub original: String,
    pub replacement: String,
    pub conflict: bool,
    pub blocked: Option<String>,
    pub token: String,
    pub thread: String,
    #[serde(skip)]
    file: String,
    #[serde(skip)]
    anchor: String,
    #[serde(skip)]
    fork: Arc<[ChangeHash]>,
    #[serde(skip)]
    author: String,
}

#[derive(Clone, Debug)]
struct Run {
    base: Range<usize>,
    tip: Range<usize>,
}

fn intersects(a: &Range<usize>, b: &Range<usize>) -> bool {
    a.start < b.end && b.start < a.end || a.start == b.start && (a.is_empty() || b.is_empty())
}

// Cuts between *whole lines* inside a pasted replacement. A user can paste
// an entire file in one splice, replacing even unchanged character IDs. In
// that case split at distinctive lines shared by the two texts. Bound both
// recursion and allocation, and never split on a guess among repeated lines.
fn refine(old: &[u16], new: &[u16], mut run: Run, depth: usize, out: &mut Vec<Run>) -> Result<()> {
    let a = &old[run.base.clone()];
    let b = &new[run.tip.clone()];
    if a == b {
        return Ok(());
    }
    let mut left = a.iter().zip(b).take_while(|(x, y)| x == y).count();
    let mut right = a[left..]
        .iter()
        .rev()
        .zip(b[left..].iter().rev())
        .take_while(|(x, y)| x == y)
        .count();
    // A shared surrogate is not a shared character.
    if left > 0 && (0xd800..=0xdbff).contains(&a[left - 1]) {
        left -= 1;
    }
    if right > 0 && (0xdc00..=0xdfff).contains(&a[a.len() - right]) {
        right -= 1;
    }
    run.base.start += left;
    run.tip.start += left;
    run.base.end -= right;
    run.tip.end -= right;
    let a = &old[run.base.clone()];
    let b = &new[run.tip.clone()];
    if depth < 16 && a.contains(&10) && b.contains(&10) {
        fn lines(text: &[u16]) -> HashMap<&[u16], usize> {
            let mut result = HashMap::new();
            let mut at = 0;
            for line in text.split_inclusive(|c| *c == 10) {
                if at > 0 && line.len() > 1 && line.last() == Some(&10) {
                    result
                        .entry(line)
                        .and_modify(|v| *v = usize::MAX)
                        .or_insert(at);
                }
                at += line.len();
            }
            result
        }
        let other = lines(b);
        let pivot = lines(a)
            .into_iter()
            .filter_map(|(line, i)| {
                let j = *other.get(line)?;
                (i != usize::MAX && j != usize::MAX).then_some((i, j, line.len()))
            })
            .min_by_key(|&(i, j, _)| (i.abs_diff(a.len() / 2) + j.abs_diff(b.len() / 2), i));
        if let Some((i, j, n)) = pivot {
            let x = run.base.start + i;
            let y = run.tip.start + j;
            refine(
                old,
                new,
                Run {
                    base: run.base.start..x,
                    tip: run.tip.start..y,
                },
                depth + 1,
                out,
            )?;
            return refine(
                old,
                new,
                Run {
                    base: x + n..run.base.end,
                    tip: y + n..run.tip.end,
                },
                depth + 1,
                out,
            );
        }
    }
    ensure!(
        out.len() < LIMIT,
        "Too many separate edits to compare this file safely."
    );
    out.push(run);
    Ok(())
}

impl Replica {
    fn changes_since(
        &mut self,
        id: &str,
        fork: &Version,
        base: &[u16],
        tip: &[u16],
    ) -> Result<Vec<Run>> {
        if base == tip {
            return Ok(vec![]);
        }
        let body = self.body(id)?;
        let heads = self.doc.get_heads();
        let patches = self
            .doc
            .diff_obj(&body, &Self::hashes(fork)?, &heads, false)?;
        let mut runs = vec![];
        let mut run = Run {
            base: 0..0,
            tip: 0..0,
        };
        for patch in patches {
            let (index, deleted, added) = match patch.action {
                PatchAction::DeleteSeq { index, length } => (index, length, 0),
                PatchAction::SpliceText { index, value, .. } => {
                    (index, 0, value.make_string().encode_utf16().count())
                }
                _ => bail!(AMBIGUOUS),
            };
            // Patch offsets refer to the intermediate string. Between
            // patches the same characters must survive on both sides.
            let gap = index.checked_sub(run.tip.end).context(AMBIGUOUS)?;
            if gap > 0 {
                let at = run.base.end + gap;
                ensure!(
                    at <= base.len()
                        && index <= tip.len()
                        && base[run.base.end..at] == tip[run.tip.end..index],
                    AMBIGUOUS
                );
                refine(base, tip, run, 0, &mut runs)?;
                run = Run {
                    base: at..at,
                    tip: index..index,
                };
            }
            run.base.end += deleted;
            run.tip.end += added;
            ensure!(
                run.base.end <= base.len() && run.tip.end <= tip.len(),
                AMBIGUOUS
            );
        }
        ensure!(base[run.base.end..] == tip[run.tip.end..], AMBIGUOUS);
        refine(base, tip, run, 0, &mut runs)?;
        Ok(runs)
    }
}

// A common proof can have several edited steps separated by an unchanged
// display. Only use explicit, paired, line-leading delimiters as a grouping
// hint. They never participate in mapping an offset between branches.
fn proof_interiors(text: &str) -> Vec<Range<usize>> {
    let mut spans = vec![];
    let mut start = None;
    let mut offset = 0;
    for line in text.split_inclusive('\n') {
        let end = offset + line.encode_utf16().count();
        let body = line.trim_start();
        if body.starts_with("\\begin{proof}") {
            start = Some(end);
        } else if body.starts_with("\\end{proof}") {
            if let Some(begin) = start.take() {
                spans.push(begin..offset);
            }
        }
        offset = end;
    }
    spans
}

// Keep intervening destination-only edits outside any proposed replacement.
// Outside an explicit proof, stop at a blank line, item or environment.
fn group(base: &[u16], source: Vec<Run>, parent: &[Run], proofs: &[Range<usize>]) -> Vec<Run> {
    let mut groups: Vec<Run> = vec![];
    for run in source {
        if let Some(last) = groups.last_mut() {
            let gap = last.base.end..run.base.start;
            let between = &base[gap.clone()];
            let proof = proofs.partition_point(|p| p.end <= last.base.start);
            let shared_proof = proofs.get(proof).is_some_and(|p| {
                p.start <= last.base.start && run.base.end <= p.end && run.base.start < p.end
            });
            let first = parent.partition_point(|p| p.base.end < gap.start);
            if between.len() < MAX_TEXT
                && run.tip.end - last.tip.start < MAX_TEXT
                && (shared_proof || between.iter().filter(|&&x| x == 10).take(2).count() < 2)
                && !parent[first..]
                    .iter()
                    .take_while(|p| p.base.start <= gap.end)
                    .any(|p| {
                        intersects(&p.base, &gap)
                            && !intersects(&p.base, &last.base)
                            && !intersects(&p.base, &run.base)
                    })
            {
                let context = String::from_utf16_lossy(between);
                if shared_proof
                    || (!context.contains("\\item")
                        && !context.contains("\\end{")
                        && !context.contains("\\begin{")
                        && !context.contains("\\section"))
                {
                    last.base.end = run.base.end;
                    last.tip.end = run.tip.end;
                    continue;
                }
            }
        }
        groups.push(run);
    }
    groups
}

// A parent insertion at the leading edge moves the selection to the right.
// Two insertions at the very same boundary are alternatives, not a shift.
fn before(p: &Range<usize>, s: &Range<usize>) -> bool {
    p.end <= s.start && !(p.is_empty() && s.is_empty() && p.start == s.start)
}

// A splice can be disjoint in UTF-16 and still change the very same word.
// In particular prefixing "finite" with "in" must not prefix a concurrent
// replacement "abelian". A separate sentence or paragraph ends in a
// separator, so adding it immediately before the passage remains safe.
fn same_word(base: &[u16], a: &Run, a_text: &[u16], b: &Run, b_text: &[u16]) -> bool {
    let word = |&unit: &u16| {
        char::from_u32(unit.into()).is_none_or(|c| {
            c.is_alphanumeric() || c == '_' || unicode_normalization::char::is_combining_mark(c)
        })
    };
    let edge = |r: &Run, text: &[u16], last: bool| {
        let part = if r.base.is_empty() {
            &text[r.tip.clone()]
        } else {
            &base[r.base.clone()]
        };
        (if last { part.last() } else { part.first() }).is_some_and(word)
    };
    a.base.end <= b.base.start
        && edge(a, a_text, true)
        && edge(b, b_text, false)
        && base[a.base.end..b.base.start].iter().all(word)
}

impl Replica {
    pub fn compare_passages(
        &mut self,
        child: &mut Replica,
        fork: &Version,
        source: &str,
        id: &str,
    ) -> Result<Vec<Passage>> {
        let original = self.text_at(id, fork)?;
        let base: Vec<_> = original.encode_utf16().collect();
        let from: Vec<_> = child.text(id)?.encode_utf16().collect();
        let current = self.text(id)?;
        let to: Vec<_> = current.encode_utf16().collect();
        if base == from || to == from {
            return Ok(vec![]);
        }
        let ours = self.changes_since(id, fork, &base, &to)?;
        // A shared correction next to a child-only edit should not turn
        // the latter into a conflict just because both fit in one paragraph.
        let mut changes = child.changes_since(id, fork, &base, &from)?;
        changes.retain(|edit| {
            let first = ours.partition_point(|p| p.base.start < edit.base.start);
            !ours
                .get(first)
                .is_some_and(|p| p.base == edit.base && to[p.tip.clone()] == from[edit.tip.clone()])
        });
        let theirs = group(&base, changes, &ours, &proof_interiors(&original));
        let fork: Arc<[ChangeHash]> = Self::hashes(fork)?.into();
        let child_body = child.body(id)?;
        let file = self.object(id)?;
        let mut pending = vec![];
        for key in self
            .doc
            .keys(&file)
            .filter(|k| k.starts_with(TRACKED) || k.starts_with(PREFIX))
        {
            let (_, obj) = self.doc.get(&file, key.as_str())?.context(STALE)?;
            let tracked = key.starts_with(TRACKED);
            let (p, rev) = self.proposal_version(&obj, tracked)?;
            if p.original != p.replacement && self.review_state(&obj, tracked, rev)?.0 == "open" {
                if let Ok((a, b)) = p.span(self, id, &to) {
                    pending.push(a..b);
                }
            }
        }
        let mut result = vec![];
        let mut quoted = 0;
        for (i, run) in theirs.iter().enumerate() {
            let mut first = ours.partition_point(|p| before(&p.base, &run.base));
            let mut stop = first + ours[first..].partition_point(|p| !before(&run.base, &p.base));
            while first > 0 && same_word(&base, &ours[first - 1], &to, run, &from) {
                first -= 1;
            }
            while stop < ours.len() && same_word(&base, run, &from, &ours[stop], &to) {
                stop += 1;
            }
            let overlap = &ours[first..stop];
            let n = overlap.len();
            let conflict = n != 0;
            let left = if conflict {
                run.base.start.min(overlap[0].base.start)
            } else {
                run.base.start
            };
            let right = if conflict {
                run.base.end.max(overlap[n - 1].base.end)
            } else {
                run.base.end
            };
            let translate = |at: usize, k: usize| -> usize {
                if k == 0 {
                    at
                } else {
                    let p = &ours[k - 1];
                    p.tip.end + (at - p.base.end)
                }
            };
            let start = translate(left, first);
            let end = translate(right, first + n);
            let ambiguous = i > 0 && theirs[i - 1].base.end > left
                || theirs.get(i + 1).is_some_and(|r| r.base.start < right)
                || base[left..run.base.start].contains(&10)
                || base[run.base.end..right].contains(&10);
            let (left, right, a, b) = if ambiguous {
                (run.base.start, run.base.end, run.tip.start, run.tip.end)
            } else {
                let a = run
                    .tip
                    .start
                    .checked_sub(run.base.start - left)
                    .context(AMBIGUOUS)?;
                let b = run.tip.end + (right - run.base.end);
                (left, right, a, b)
            };
            // One broad, ambiguous parent rewrite can overlap thousands
            // of child edits. Bound repeated quotations before allocating.
            quoted += end.saturating_sub(start) + (right - left) + (b - a);
            ensure!(
                quoted <= 12 * 1024 * 1024,
                "Too much overlapping text to compare this file safely."
            );
            let original = String::from_utf16(to.get(start..end).context(AMBIGUOUS)?)?;
            let replacement = String::from_utf16(from.get(a..b).context(AMBIGUOUS)?)?;
            if original == replacement {
                continue;
            }
            let common = String::from_utf16(&base[left..right])?;
            // Bind deduplication to a particular child edit, independent of
            // local sequence, destination shifts, or a later undo of acceptance.
            let identity = serde_json::to_vec(&(
                "Coset branch suggestion 1",
                source,
                id,
                &run.base,
                &from[run.tip.clone()],
            ))?;
            let thread = format!(
                "{TRACKED}{}",
                encode(&blake3::hash(&identity).as_bytes()[..16])
            );
            let blocked = if ambiguous {
                Some(AMBIGUOUS)
            } else if original.len().max(replacement.len()) > MAX_TEXT
                || current.len() - original.len() + replacement.len() > 4 * 1024 * 1024
            {
                Some(LARGE)
            } else if let Some((_, obj)) = self.doc.get(&file, thread.as_str())? {
                let (_, rev) = self.proposal_version(&obj, true)?;
                Some(match self.review_state(&obj, true, rev)?.0 {
                    "accepted" => "This change was already accepted.",
                    "open" => "This change is already in Suggestions.",
                    _ => "This suggestion was closed. Review it in Closed.",
                })
            } else if pending.iter().any(|p| intersects(p, &(start..end))) {
                Some("An open suggestion overlaps this passage. Review it first.")
            } else {
                None
            };
            let anchor = self.mark(id, start)?;
            let edge = |doc: &Replica, text: &str, end: usize| {
                doc.mark(id, end - text.chars().last().map_or(0, char::len_utf16))
            };
            let token = digest(&serde_json::to_vec(&(
                &thread,
                &anchor,
                edge(self, &original, end)?,
                &original,
                &replacement,
                conflict,
                child.mark(id, a)?,
                edge(child, &replacement, b)?,
            ))?);
            // Credit the writer of the changed text, independently of who
            // brings it across or approves it on the destination branch.
            let author = if run.tip.is_empty() {
                None
            } else {
                child
                    .doc
                    .get(&child_body, run.tip.start)?
                    .and_then(|(_, op)| match op {
                        ObjId::Id(_, actor, _) => authorship::name(&actor).map(str::to_owned),
                        _ => None,
                    })
            };
            result.push(Passage {
                start,
                base: common,
                original,
                replacement,
                conflict,
                blocked: blocked.map(str::to_owned),
                token,
                thread,
                file: id.to_owned(),
                anchor,
                fork: fork.clone(),
                author: author.unwrap_or_default(),
            });
        }
        Ok(result)
    }

    /// Only called with a freshly recomputed passage on a private replica.
    /// No offsets, source strings or thread IDs come from the client.
    pub fn suggest_passage(&mut self, p: &Passage, explicit: bool, time: i64) -> Result<Vec<u8>> {
        if let Some(reason) = &p.blocked {
            bail!("{reason}");
        }
        ensure!(
            !p.conflict || explicit,
            "Both drafts changed this passage. Inspect the result before suggesting it."
        );
        let id = &p.file;
        let end = p
            .start
            .checked_add(p.original.encode_utf16().count())
            .context(STALE)?;
        let mut draft = Proposal {
            a: p.anchor.clone(),
            b: self.mark(id, end)?,
            last: None,
            original: p.original.clone(),
            replacement: p.replacement.clone(),
            note: Note {
                author: p.author.clone(),
                time: 0,
                text: String::new(),
            },
        };
        ensure!(draft.valid(), STALE);
        draft.pin_last(self, id, end)?;
        ensure!(
            draft.span(self, id, &self.text(id)?.encode_utf16().collect::<Vec<_>>())?
                == (p.start, end),
            STALE
        );

        // Only depend on the fork and the characters actually selected on
        // main. Even after an explicit conflict resolution, two reviewers
        // with unrelated edits elsewhere must create the very same draft.
        let body = self.body(id)?;
        // One actor's latest selected operation covers all of its earlier
        // ones. A paragraph typed one key at a time needs one dependency.
        let mut latest = HashMap::new();
        let mut include = |op: ObjId| -> Result<()> {
            let ObjId::Id(counter, ref actor, _) = op else {
                bail!(STALE)
            };
            let item = latest.entry(actor.clone()).or_insert((0, ObjId::Root));
            if counter > item.0 {
                *item = (counter, op);
            }
            Ok(())
        };
        let mut at = p.start;
        if p.original.is_empty() {
            if let Some((_, op)) = self.doc.get(&body, at)? {
                include(op)?;
            }
        }
        for c in p.original.chars() {
            include(self.doc.get(&body, at)?.context(STALE)?.1)?;
            at += c.len_utf16();
        }
        let mut deps: BTreeSet<_> = p.fork.iter().copied().collect();
        for (_, op) in latest.into_values() {
            deps.insert(self.doc.hash_for_opid(&op).context(STALE)?);
        }
        let deps = deps.into_iter().collect::<Vec<_>>();
        let mut basis = self.fork();
        basis.doc.isolate(&deps);
        let mut pos = basis.resolve(id, &draft.a)?;
        let stop = match (&draft.last, draft.original.chars().last()) {
            (Some(last), Some(c)) => basis.resolve(id, last)? + c.len_utf16(),
            _ => pos,
        };
        // A deletion on main need not be in the history of the surviving
        // letters. Record any such gap in this immutable revision only.
        let mut gaps = vec![];
        if stop != pos + (end - p.start) {
            let mut offset = p.start;
            for (i, c) in p.original.chars().enumerate() {
                let next = basis.resolve(id, &self.mark(id, offset)?)?;
                ensure!(next >= pos, STALE);
                if next > pos {
                    gaps.push((i, next - pos));
                }
                pos = next + c.len_utf16();
                offset += c.len_utf16();
            }
            ensure!(pos == stop, STALE);
        }
        draft.b = basis.mark(id, stop)?;
        self.write_passage(id, &p.thread, draft, deps, &gaps, time)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::editor::handle;
    const EXAMPLE: &str = include_str!("../../../demo/sections/counting.tex");

    fn replace(d: &mut Replica, id: &str, before: &str, after: &str) -> Result<()> {
        let text = d.text(id)?;
        let start = text[..text.find(before).unwrap()].encode_utf16().count();
        d.splice(id, start, before.encode_utf16().count(), after)
    }

    #[test]
    fn one_proof_from_the_example_survives_a_shift_and_a_later_rewrite() -> Result<()> {
        for paste in 0..3 {
            let mut parent = Replica::new();
            let file = parent.new_text("sections/counting.tex", EXAMPLE)?;
            let base = parent.version();
            let mut child = parent.fork();
            let proof = EXAMPLE
                .split_once("\\begin{proof}\n")
                .unwrap()
                .1
                .split_once("\n\\end{proof}")
                .unwrap()
                .0;
            let shorter =
                "Left translation is bijective:\n\\[ h \\longmapsto ah. \\]\nNow count the cosets.";
            let exercise = "Prove that $aH$";
            let revised = EXAMPLE
                .replace(proof, shorter)
                .replace(exercise, "Verify that $aH$");
            match paste {
                0 => {
                    replace(&mut child, &file, proof, shorter)?;
                    replace(&mut child, &file, exercise, "Verify that $aH$")?;
                }
                1 => child.splice(&file, 0, EXAMPLE.encode_utf16().count(), &revised)?,
                _ => child.update(&file, &revised)?,
            }
            let passages = parent.compare_passages(&mut child, &base, "proof", &file)?;
            assert_eq!(passages.len(), 2, "{paste}: {passages:#?}");
            let token = &passages[0].token;
            let intro = "% 🌿 e\u{301}\r\n% A longer introduction.\n\n";
            parent.splice(&file, 0, 0, intro)?;
            let shifted = parent.compare_passages(&mut child, &base, "proof", &file)?;
            assert_eq!(&shifted[0].token, token);
            assert!(shifted.iter().all(|p| !p.conflict && p.blocked.is_none()));
            let text = parent.text(&file)?;
            let p = &shifted[0];
            let before = parent.version();
            let mut reviewer = parent.fork();
            let bytes = parent.suggest_passage(p, false, 1000)?;
            assert_eq!(parent.text(&file)?, text);
            reviewer.receive(&bytes)?;
            assert_eq!(parent.version(), reviewer.version());
            assert_ne!(parent.version(), before);
            assert!(parent.suggest_passage(p, false, 1000).is_err());
            assert!(
                parent.compare_passages(&mut child, &base, "proof", &file)?[0]
                    .blocked
                    .is_some()
            );
            replace(&mut child, &file, "Now count", "Next count")?;
            let row =
                handle(&mut reviewer, &json!({"op":"suggestions","id":file}))?["items"][0].clone();
            assert_eq!(row["id"], p.thread);
            handle(
                &mut reviewer,
                &json!({"op":"acceptSuggestion","thread":p.thread,"id":file,"version":row["version"]}),
            )?;
            assert_eq!(
                reviewer.text(&file)?,
                format!("{intro}{}", EXAMPLE.replace(proof, shorter))
            );
        }
        Ok(())
    }

    #[test]
    fn group_steps_across_a_display_but_never_revert_a_parent_step() -> Result<()> {
        let mut parent = Replica::new();
        let text = "\\begin{proof}\nFirst sentence.\n\\[\n a=b\n\\]\nLast sentence.\n\\end{proof}\n\\item Extra.\n";
        let id = parent.new_text("chapter.tex", text)?;
        let fork = parent.version();
        let mut child = parent.fork();
        replace(&mut child, &id, "First", "Initial")?;
        replace(&mut child, &id, "Last", "Final")?;
        replace(&mut child, &id, "Extra", "Exercise")?;
        let rows = parent.compare_passages(&mut child, &fork, "proof", &id)?;
        assert_eq!(rows.len(), 2);
        assert!(rows[0].replacement.contains("a=b"));
        assert!(!rows[0].replacement.contains("Exercise"));
        replace(&mut parent, &id, "a=b", "a=b=c")?;
        let rows = parent.compare_passages(&mut child, &fork, "proof", &id)?;
        assert_eq!(rows.len(), 3);
        assert!(rows
            .iter()
            .all(|r| !r.conflict && !r.original.contains("a=b")));
        Ok(())
    }

    #[test]
    fn conflicts_require_consent_and_a_fresh_passage() -> Result<()> {
        let mut d = Replica::new();
        let id = d.new_text("proof.tex", "Above.\nOld argument.\n\nExercise.\n")?;
        let fork = d.version();
        let mut c = d.fork();
        replace(&mut c, &id, "Old argument.", "Child proof.")?;
        let first = d.compare_passages(&mut c, &fork, "proof", &id)?;
        replace(&mut d, &id, "Old argument.", "My own proof.")?;
        let next = d.compare_passages(&mut c, &fork, "proof", &id)?;
        let p = &next[0];
        assert_ne!(first[0].token, p.token);
        assert!(p.conflict);
        assert!(d.suggest_passage(p, false, 1).is_err());
        d.suggest_passage(p, true, 1)?;
        replace(&mut c, &id, "Child proof.", "Later proof.")?;
        let later = d.compare_passages(&mut c, &fork, "proof", &id)?;
        assert_ne!(later[0].token, p.token);
        assert!(later[0].blocked.as_ref().unwrap().contains("overlap"));
        Ok(())
    }

    #[test]
    fn shared_correction_and_independent_retries_are_not_new_proposals() -> Result<()> {
        let mut d = Replica::new();
        let id = d.new_text("chapter.tex", "First step.\nSecond step.\n")?;
        let fork = d.version();
        let mut c = d.fork();
        replace(&mut d, &id, "First", "Initial")?;
        replace(&mut c, &id, "First", "Initial")?;
        replace(&mut c, &id, "Second", "Final")?;
        let passages = d.compare_passages(&mut c, &fork, "proof", &id)?;
        assert_eq!(passages.len(), 1);
        let p = &passages[0];
        assert!(!p.conflict);
        assert_eq!(p.original, "Second");
        let mut peer = d.fork();
        let left = d.suggest_passage(p, false, 1)?;
        let right = peer.suggest_passage(p, false, 2)?;
        peer.receive(&left)?;
        d.receive(&right)?;
        for replica in [&mut d, &mut peer] {
            let result = handle(replica, &json!({"op":"suggestions","id":id}))?;
            let rows = result["items"].as_array().unwrap();
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0]["id"], p.thread);
            assert!(replica.compare_passages(&mut c, &fork, "proof", &id)?[0]
                .blocked
                .is_some());
        }
        Ok(())
    }

    #[test]
    fn repeated_lines_use_character_identity_and_ambiguous_ranges_are_blocked() -> Result<()> {
        let mut d = Replica::new();
        let id = d.new_text("proof.tex", "One\nOne\nOne\n\nExercise.")?;
        let fork = d.version();
        let mut c = d.fork();
        c.splice(&id, 4, 4, "")?;
        d.splice(&id, 0, 0, "One\n")?;
        let rows = d.compare_passages(&mut c, &fork, "proof", &id)?;
        assert_eq!(rows[0].start, 8);
        assert!(rows[0].replacement.is_empty());
        replace(&mut c, &id, "Exercise.", "Question.")?;
        let n = d.length(&id)?;
        d.splice(&id, 0, n, "Lost both locations.")?;
        let rows = d.compare_passages(&mut c, &fork, "proof", &id)?;
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().all(|r| r.blocked.is_some()));
        Ok(())
    }

    #[test]
    fn insertions_at_the_same_position_and_canonical_unicode() -> Result<()> {
        for (old, parent, child) in [("", "β", "γ"), ("🌿", "🌿", "🌱"), ("é", "é", "e\u{301}")]
        {
            let mut d = Replica::new();
            let id = d.new_text("proof.tex", &format!("𐐷{old}.\r\n"))?;
            let fork = d.version();
            let mut c = d.fork();
            c.splice(&id, 2, old.encode_utf16().count(), child)?;
            if old != parent {
                d.splice(&id, 2, old.encode_utf16().count(), parent)?;
            }
            let rows = d.compare_passages(&mut c, &fork, "proof", &id)?;
            let p = &rows[0];
            assert_eq!(
                (
                    p.start,
                    p.original.as_str(),
                    p.replacement.as_str(),
                    p.conflict
                ),
                (2, parent, child, parent != old)
            );
            d.suggest_passage(p, true, 1)?;
        }
        Ok(())
    }
}
