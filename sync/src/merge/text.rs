//! Exact line ranges from Git's histogram diff. Combine non-overlapping
//! changes (including adjacent lines). Conflicts are structured alternatives,
//! never marker text. Preserve CRLF, missing final newlines and literal
//! marker-looking text, even inside verbatim environments.
use anyhow::{ensure, Context, Result};
use coset_core::digest;
use serde::Serialize;
use std::{fs, path::Path};

#[derive(Debug, Serialize)]
#[serde(untagged)]
pub(crate) enum Part {
    Plain {
        text: String,
    },
    Conflict {
        key: String,
        line: usize,
        base: String,
        ours: String,
        theirs: String,
    },
}

struct Edit<'a> {
    start: usize,
    end: usize,
    incoming: bool,
    new: &'a [&'a str],
}

fn interval(s: &str) -> Result<(usize, usize)> {
    let (a, b) = s.split_once(',').unwrap_or((s, "1"));
    let count: usize = b.parse()?;
    let start = a
        .parse::<usize>()?
        .checked_sub(usize::from(count > 0))
        .context("Invalid Git range.")?;
    Ok((
        start,
        start.checked_add(count).context("Invalid Git range.")?,
    ))
}

fn read<'a>(
    root: &Path,
    base: &[&str],
    lines: &'a [&'a str],
    incoming: bool,
    edits: &mut Vec<Edit<'a>>,
) -> Result<()> {
    let file = if incoming { "source" } else { "destination" };
    fs::write(root.join(file), lines.concat())?;
    let out = crate::disk::local_git::command(root)?
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CEILING_DIRECTORIES", root)
        .args([
            "diff",
            "--no-index",
            "--histogram",
            "--no-indent-heuristic",
            "--no-ext-diff",
            "--no-textconv",
            "--no-color",
            "--text",
            "-U0",
            "--",
            "base",
            file,
        ])
        .output()
        .context("Install Git to merge text.")?;
    ensure!(
        matches!(out.status.code(), Some(0 | 1)),
        "Git couldn’t compare these source files."
    );
    let mut x = 0;
    let mut y = 0;
    for header in std::str::from_utf8(&out.stdout)?
        .lines()
        .filter_map(|s| s.strip_prefix("@@ -"))
    {
        let (a, b) = header.split_once(" +").context("Missing Git range.")?;
        let (start, end) = interval(a)?;
        let (first, last) = interval(b.split_once(" @@").context("Malformed Git range.")?.0)?;
        ensure!(
            start >= x
                && first >= y
                && end <= base.len()
                && last <= lines.len()
                && base[x..start] == lines[y..first],
            "Git returned inconsistent line ranges."
        );
        edits.push(Edit {
            start,
            end,
            incoming,
            new: &lines[first..last],
        });
        x = end;
        y = last;
    }
    ensure!(
        base[x..] == lines[y..],
        "Couldn’t verify all changed lines."
    );
    Ok(())
}

fn apply(base: &[&str], mut at: usize, end: usize, edits: &[Edit<'_>], incoming: bool) -> String {
    let mut out = String::new();
    for edit in edits.iter().filter(|e| e.incoming == incoming) {
        out.extend(base[at..edit.start].iter().copied());
        out.extend(edit.new.iter().copied());
        at = edit.end;
    }
    out.extend(base[at..end].iter().copied());
    out
}

pub(crate) fn split(path: &str, old: &str, current: &str, source: &str) -> Result<Vec<Part>> {
    let dir = coset_files::PrivateTempDir::new(&std::env::temp_dir(), "coset-merge-")?;
    fs::write(dir.path().join("base"), old)?;
    let base: Vec<_> = old.split_inclusive('\n').collect();
    let ours: Vec<_> = current.split_inclusive('\n').collect();
    let theirs: Vec<_> = source.split_inclusive('\n').collect();
    let mut edits = Vec::new();
    read(dir.path(), &base, &ours, false, &mut edits)?;
    read(dir.path(), &base, &theirs, true, &mut edits)?;
    edits.sort_by_key(|e| (e.start, e.end));
    let mut parts = vec![];
    let mut plain = String::new();
    let mut line = 1;
    let mut at = 0;
    let mut i = 0;
    while i < edits.len() {
        let start = edits[i].start;
        let mut end = edits[i].end;
        let mut j = i + 1;
        while j < edits.len()
            && (edits[j].start < end
                || (start == end && edits[j].start == start && edits[j].end == end))
        {
            end = end.max(edits[j].end);
            j += 1;
        }
        plain.extend(base[at..start].iter().copied());
        let a = apply(&base, start, end, &edits[i..j], false);
        let b = apply(&base, start, end, &edits[i..j], true);
        let original = base[start..end].concat();
        if a == b || b == original {
            plain.push_str(&a);
        } else if a == original {
            plain.push_str(&b);
        } else {
            if !plain.is_empty() {
                line += plain.bytes().filter(|b| *b == b'\n').count();
                parts.push(Part::Plain {
                    text: std::mem::take(&mut plain),
                });
            }
            let key = digest(&serde_json::to_vec(&(path, start, &original, &a, &b))?);
            let next_line = line + a.bytes().filter(|b| *b == b'\n').count();
            parts.push(Part::Conflict {
                key,
                line,
                base: original,
                ours: a,
                theirs: b,
            });
            line = next_line;
            ensure!(
                parts.len() < 8192,
                "Too many conflicts in {path} to review at once."
            );
        }
        i = j;
        at = end;
    }
    plain.extend(base[at..].iter().copied());
    if !plain.is_empty() || parts.is_empty() {
        parts.push(Part::Plain { text: plain });
    }
    Ok(parts)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_lines() -> Result<()> {
        for (old, ours, theirs, result) in [
            ("a\nb\nc\n", "A\nb\nc\n", "a\nB\nc\n", "A\nB\nc\n"),
            ("a\nb\nc\n", "b\nc\n", "a\nb\n", "b\n"),
            (
                "A\r\nB\r\nC",
                "A\r\nB\r\nC!",
                "🎓\r\nB\r\nC",
                "🎓\r\nB\r\nC!",
            ),
            ("α\n", "α\nβ\n", "γ\nα\n", "γ\nα\nβ\n"),
            ("a\nb\nc", "a\nb\n", "b\nc", "b\n"),
            ("a\nb\nc\n", "a\nx\nb\nc\n", "a\nx\nb\nC", "a\nx\nb\nC"),
        ] {
            let p = split("test", old, ours, theirs)?;
            assert!(
                matches!(&p[..],[Part::Plain{text}] if text==result),
                "{p:?}"
            );
        }
        Ok(())
    }

    #[test]
    fn independent_conflicts_and_literal_markers() -> Result<()> {
        let parts = split(
            "x",
            "top\nX\n=======\nY",
            "A\ntop\nO\n=======\nP",
            "top\nT\n=======\nU",
        )?;
        assert!(
            matches!(&parts[..], [Part::Plain{text:a},Part::Conflict{line:3,..},
            Part::Plain{text:b},Part::Conflict{line:5,ours,theirs,..}]
            if a=="A\ntop\n" && b=="=======\n" && ours=="P" && theirs=="U")
        );
        let p = split("x", "", "a", "b")?;
        assert!(matches!(&p[..],[Part::Conflict{base,..}] if base.is_empty()));
        Ok(())
    }
}
