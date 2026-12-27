//! Map an explicit selection from a *reviewed live snapshot* to today's
//! live text. The outside editor's starting version is deliberately unknown.
use super::*;

#[derive(Clone, Debug, Deserialize)]
pub struct ReviewedEdit {
    pub start: usize,
    pub delete: usize,
    pub text: String,
}

const CHANGED: &str = "A selected passage changed. Compare that passage again.";
const INVALID: &str = "The selected changes are invalid. Compare again.";

impl Replica {
    pub fn reviewed_edits(
        &mut self,
        id: &str,
        version: &Version,
        edits: &[ReviewedEdit],
    ) -> Result<Vec<ReviewedEdit>> {
        ensure!(!edits.is_empty() && edits.len() <= 1500, INVALID);
        let before = self
            .text_at(id, version)?
            .encode_utf16()
            .collect::<Vec<_>>();
        let current = self.text(id)?.encode_utf16().collect::<Vec<_>>();
        let heads = Self::hashes(version)?;
        let body = self.body(id)?;
        let boundary = |at: usize| {
            ensure!(
                at <= before.len() && !matches!(before.get(at), Some(0xdc00..=0xdfff)),
                INVALID
            );
            Ok::<_, anyhow::Error>(())
        };
        let locate = |at: usize| -> Result<usize> {
            let mark = self.doc.get_cursor(&body, at, Some(&heads))?;
            let pos = self.doc.get_cursor_position(&body, &mark, None)?;
            // A deleted cursor can resolve to its successor. Equal spelling
            // alone does not identify a passage, especially in repeated prose.
            ensure!(
                pos < current.len() && self.doc.get_cursor(&body, pos, None)? == mark,
                CHANGED
            );
            Ok(pos)
        };
        let left_edge = |end: usize| -> Result<usize> {
            if end == 0 {
                return Ok(0);
            }
            let width = if matches!(before[end - 1], 0xdc00..=0xdfff) {
                2
            } else {
                1
            };
            Ok(locate(end - width)? + width)
        };
        let mut result = Vec::new();
        let mut prior = 0;
        let mut next = 0;
        for edit in edits {
            let end = edit.start.checked_add(edit.delete).context(INVALID)?;
            boundary(edit.start)?;
            boundary(end)?;
            ensure!(edit.start >= prior && !edit.text.contains('\0'), INVALID);
            let start = if edit.start == before.len() {
                current.len()
            } else {
                locate(edit.start)?
            };
            // Both sides of an insertion must still touch. For replacements
            // use the actual last selected scalar so adjacent text survives.
            let stop = left_edge(end)?;
            ensure!(
                start >= next
                    && stop == start + edit.delete
                    && current.get(start..stop) == Some(&before[edit.start..end]),
                CHANGED
            );
            result.push(ReviewedEdit {
                start,
                delete: edit.delete,
                text: edit.text.clone(),
            });
            prior = end;
            next = stop;
        }
        Ok(result)
    }

    pub fn apply_reviewed_edits(&mut self, id: &str, edits: &[ReviewedEdit]) -> Result<()> {
        self.splice_many(
            id,
            &edits
                .iter()
                .map(|e| (e.start, e.delete, e.text.as_str()))
                .collect::<Vec<_>>(),
        )?;
        self.mark_external();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn selections_follow_text_and_reject_deleted_anchors() -> Result<()> {
        let mut doc = Replica::new();
        let file = doc.new_text("proof.tex", "a 🦋 proof\nSecond proof")?;
        let initial = doc.version();
        let edit = ReviewedEdit {
            start: 5,
            delete: 5,
            text: "lemma".into(),
        };
        let insert = ReviewedEdit {
            start: 4,
            delete: 0,
            text: "!".into(),
        };
        doc.splice(&file, 0, 0, "Header\n")?;
        let moved = doc.reviewed_edits(&file, &initial, &[insert.clone(), edit.clone()])?;
        doc.apply_reviewed_edits(&file, &moved)?;
        assert_eq!(doc.text(&file)?, "Header\na 🦋! lemma\nSecond proof");
        assert!(doc.reviewed_edits(&file, &initial, &[insert]).is_err());
        assert!(doc
            .reviewed_edits(&file, &initial, std::slice::from_ref(&edit))
            .is_err());
        doc.splice(&file, 13, 5, "proof")?;
        assert!(doc.reviewed_edits(&file, &initial, &[edit]).is_err());
        Ok(())
    }
}
