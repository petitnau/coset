//! Coset's portable data model. No filesystem, editor, TeX, or transport dependencies.
//!
//! A project is one causal graph. The root maps stable identifiers to a map of
//! metadata plus a text object *or* a digest of a separately transferred asset.
//! NSString and our CRDT use the same UTF-16 offsets.

pub mod authorship;
pub mod editor;
mod external;
pub use external::ReviewedEdit;
pub mod history;
pub mod merge;
pub mod password;
pub mod paths;
pub mod records;
mod suggestions;
use anyhow::{anyhow, bail, ensure, Context, Result};
use automerge::{
    transaction::Transactable, AutoCommit, ChangeHash, Cursor, ObjId, ObjType, ReadDoc, ROOT,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
pub use suggestions::Passage;
use unicode_normalization::UnicodeNormalization;

pub fn encode(v: &[u8]) -> String {
    B64.encode(v)
}
pub fn decode(s: &str) -> Result<Vec<u8>> {
    Ok(B64.decode(s)?)
}
pub fn digest(b: &[u8]) -> String {
    blake3::hash(b).to_hex().to_string()
}
pub fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).expect("System random source unavailable");
    bytes
}
pub fn uid() -> String {
    encode(&random::<16>())
}
pub type Version = Vec<String>;

#[derive(Debug, Clone, Serialize, Deserialize, Eq, PartialEq)]
pub struct File {
    pub id: String,
    pub path: String,
    /// Content marker for clients that cache unchanged source text. All
    /// concurrent live values participate, including a racing deletion.
    pub revision: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blob: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub alternatives: Vec<String>,
    #[serde(default)]
    pub conflicted: bool,
}
impl File {
    pub fn is_text(&self) -> bool {
        self.blob.is_none()
    }
}

/// This restriction is part of the shared format. Nested dotfiles (including
/// .git), parent traversal, Windows-style separators and Finder ':' are invalid.
pub fn check_path(path: &str) -> Result<()> {
    ensure!(
        path.len() <= 1024 && path.split('/').count() <= 32,
        "Path too long"
    );
    for part in path.split('/') {
        ensure!(
            !part.is_empty()
                && part.trim() == part
                && !part.starts_with('.')
                && part.len() <= 240
                && !part.contains(['\\', ':'])
                && !part.chars().any(|c| c.is_control()),
            "Unsafe project path {path:?}"
        );
    }
    Ok(())
}

pub fn path_key(path: &str) -> String {
    path.nfc().collect::<String>().to_lowercase()
}

pub fn variant(path: &str, tag: &str) -> String {
    let (parent, name) = path
        .rsplit_once('/')
        .map(|(p, n)| (format!("{p}/"), n))
        .unwrap_or((String::new(), path));
    let (stem, ext) = name
        .rsplit_once('.')
        .map(|(s, e)| (s, format!(".{e}")))
        .unwrap_or((name, String::new()));
    let mut stem = stem.to_owned();
    while stem.len() + tag.len() + ext.len() > 230 && !stem.is_empty() {
        stem.pop();
    }
    format!("{parent}{stem} ({tag}){ext}")
}

#[derive(Default)]
pub struct Replica {
    doc: AutoCommit,
}
impl Replica {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn load(data: &[u8]) -> Result<Self> {
        Ok(Self {
            doc: AutoCommit::load(data)?,
        })
    }
    pub fn snapshot(&mut self) -> Vec<u8> {
        self.doc.save()
    }
    pub fn version(&mut self) -> Version {
        self.doc
            .get_heads()
            .iter()
            .map(ToString::to_string)
            .collect()
    }
    fn hashes(heads: &Version) -> Result<Vec<ChangeHash>> {
        heads
            .iter()
            .map(|s| s.parse().map_err(|e| anyhow!("{e}")))
            .collect()
    }
    pub fn delta(&mut self, heads: &Version) -> Result<Vec<u8>> {
        if self.version() == *heads {
            return Ok(vec![]);
        }
        Ok(self.doc.save_after(&Self::hashes(heads)?))
    }
    pub fn receive(&mut self, bytes: &[u8]) -> Result<()> {
        if !bytes.is_empty() {
            self.doc.load_incremental(bytes)?;
        }
        Ok(())
    }
    pub fn missing_dependencies(&mut self) -> bool {
        !self.doc.get_missing_deps(&[]).is_empty()
    }
    pub fn fork(&mut self) -> Self {
        let mut branch = Self {
            doc: self.doc.fork(),
        };
        // A fork always has a new actor, including external saves and restores.
        branch.set_writer(self.writer()).expect("validated writer");
        branch
    }
    /// Edit exactly the version last written to an external tool. The return
    /// values describe its new disk base and the changes to import, respectively.
    pub fn edit_at(
        &mut self,
        base: &Version,
        edit: impl FnOnce(&mut Self) -> Result<()>,
    ) -> Result<(Version, Vec<u8>)> {
        let current = self.version();
        let mut branch = self.fork();
        // Keep a failing import confined to this disposable branch. The
        // live replica, incoming changes and editor journal stay available.
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            if *base != current {
                let heads = Self::hashes(base)?;
                ensure!(
                    heads
                        .iter()
                        .all(|h| branch.doc.get_change_meta_by_hash(h).is_some()),
                    "The saved file version is missing from local history"
                );
                // fork_at reconstructs old changes and can panic with MissingOps
                // on long edited text. Isolation keeps reads and writes at the
                // disk version without re-encoding the project's entire history.
                branch.doc.isolate(&heads);
            }
            edit(&mut branch)?;
            branch.mark_external();
            let version = branch.version();
            // save_after sees the whole graph, including concurrent edits hidden
            // by isolate. Exclude everything we already held before this import.
            let bytes = if version == *base {
                Vec::new()
            } else {
                branch.delta(&current)?
            };
            Ok((version, bytes))
        }))
        .map_err(|_| anyhow!("The external save could not be merged. Its file is still on disk."))?
    }
    pub fn merge(&mut self, other: &mut Replica) -> Result<()> {
        self.doc.merge(&mut other.doc)?;
        Ok(())
    }
    fn object(&self, id: &str) -> Result<ObjId> {
        self.doc
            .get(ROOT, id)?
            .map(|(_, obj)| obj)
            .context("Unknown file")
    }
    fn body(&self, id: &str) -> Result<ObjId> {
        self.doc
            .get(self.object(id)?, "body")?
            .map(|(_, obj)| obj)
            .context("Expected text file")
    }
    pub fn text(&self, id: &str) -> Result<String> {
        Ok(self.doc.text(self.body(id)?)?)
    }
    pub fn length(&self, id: &str) -> Result<usize> {
        Ok(self.doc.length(self.body(id)?))
    }
    pub fn mark(&self, id: &str, pos: usize) -> Result<String> {
        let obj = self.body(id)?;
        // In a UTF-16 document, length can scan the entire file. A normal
        // character lookup is indexed. Only pay for the explicit end marker
        // when there is no character at this offset.
        let cursor = match self.doc.get_cursor(&obj, pos, None) {
            Ok(cursor) => cursor,
            Err(_) if pos >= self.doc.length(&obj) => Cursor::End,
            Err(err) => return Err(err.into()),
        };
        Ok(encode(&cursor.to_bytes()))
    }
    pub fn resolve(&self, id: &str, mark: &str) -> Result<usize> {
        let c = Cursor::try_from(decode(mark)?.as_slice())?;
        Ok(self.doc.get_cursor_position(self.body(id)?, &c, None)?)
    }
    fn touch(&mut self, obj: &ObjId) -> Result<()> {
        // A concurrent edit wins over a delete. A new value is necessary
        // because Automerge may elide a write of the existing value.
        self.doc.put(obj, "live", uid())?;
        Ok(())
    }
    pub fn entries(&self) -> Result<Vec<File>> {
        self.entries_for(None)
    }
    // Read a version with exactly the same conflict and path resolution as
    // the live folder. Avoid mutating or isolating the writer for a read.
    fn entries_for(&self, heads: Option<&[ChangeHash]>) -> Result<Vec<File>> {
        let get = |obj: &ObjId, prop: &str| match heads {
            Some(h) => self.doc.get_at(obj, prop, h),
            None => self.doc.get(obj, prop),
        };
        let all = |obj: &ObjId, prop: &str| match heads {
            Some(h) => self.doc.get_all_at(obj, prop, h),
            None => self.doc.get_all(obj, prop),
        };
        let mut files = vec![];
        let ids = match heads {
            Some(h) => self.doc.keys_at(ROOT, h),
            None => self.doc.keys(ROOT),
        };
        for id in ids {
            ensure!(
                id.len() == 22
                    && id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'),
                "Invalid file identifier"
            );
            let obj = get(&ROOT, &id)?.context("Unknown file")?.1;
            let live = all(&obj, "live")?;
            let mut versions = BTreeSet::new();
            for (value, _) in &live {
                let s = value.to_str().context("Malformed live flag")?;
                ensure!(s.is_empty() || s.len() == 22, "Malformed live marker");
                versions.insert(s);
            }
            if !versions.iter().any(|s| !s.is_empty()) {
                continue;
            }
            let deleted = versions.contains("");
            let revision = versions.into_iter().collect::<Vec<_>>().join(".");
            let path = get(&obj, "path")?
                .and_then(|(v, _)| v.to_str().map(str::to_owned))
                .context("Missing file path")?;
            check_path(&path)?;
            let blob = get(&obj, "blob")?.and_then(|(v, _)| v.to_str().map(str::to_owned));
            let mut alternatives = BTreeSet::new();
            for (v, _) in all(&obj, "blob")? {
                let b = v.to_str().context("Invalid asset")?;
                ensure!(
                    b.len() == 64 && b.bytes().all(|x| x.is_ascii_hexdigit()),
                    "Invalid asset digest"
                );
                if Some(b) != blob.as_deref() {
                    alternatives.insert(b.to_string());
                }
            }
            ensure!(
                blob.is_some() ^ get(&obj, "body")?.is_some(),
                "Invalid file body"
            );
            let conflicted = !alternatives.is_empty() || all(&obj, "path")?.len() > 1 || deleted;
            files.push(File {
                id,
                path,
                revision,
                blob,
                alternatives: alternatives.into_iter().collect(),
                conflicted,
            });
        }
        // Identical and case-equivalent concurrent additions must never
        // silently replace the other file on a case-insensitive volume.
        files.sort_by(|a, b| a.id.cmp(&b.id));
        let mut taken = BTreeSet::new();
        // A file on one peer can be a directory prefix on another. Reserve
        // directory names first so neither project can block the other.
        for f in &files {
            for (end, _) in f.path.match_indices('/') {
                taken.insert(path_key(&f.path[..end]));
            }
        }
        for f in files.iter_mut() {
            let old = f.path.clone();
            let mut n = 0;
            while !taken.insert(path_key(&f.path)) {
                n += 1;
                f.conflicted = true;
                f.path = variant(&old, &format!("copy {}-{n}", &f.id[..6]));
            }
            check_path(&f.path)?;
        }
        files.sort_by_cached_key(|f| path_key(&f.path));
        Ok(files)
    }
    pub fn check_name(&self, id: Option<&str>, path: &str) -> Result<()> {
        check_path(path)?;
        let k = path_key(path);
        for f in self.entries()? {
            if Some(f.id.as_str()) == id {
                continue;
            }
            let p = path_key(&f.path);
            ensure!(
                p != k && !k.starts_with(&(p.clone() + "/")) && !p.starts_with(&(k.clone() + "/")),
                "A file already occupies {path}"
            );
        }
        Ok(())
    }
    fn create(&mut self, path: &str) -> Result<(String, ObjId)> {
        self.check_name(None, path)?;
        let id = uid();
        let obj = self.doc.put_object(ROOT, id.as_str(), ObjType::Map)?;
        self.doc.put(&obj, "path", path)?;
        self.touch(&obj)?;
        Ok((id, obj))
    }
    pub fn new_text(&mut self, path: &str, text: &str) -> Result<String> {
        let (id, obj) = self.create(path)?;
        let body = self.doc.put_object(&obj, "body", ObjType::Text)?;
        self.doc.splice_text(&body, 0, 0, text)?;
        Ok(id)
    }
    pub fn new_asset(&mut self, path: &str, hash: &str) -> Result<String> {
        ensure!(
            hash.len() == 64 && hash.bytes().all(|x| x.is_ascii_hexdigit()),
            "Invalid asset digest"
        );
        let (id, obj) = self.create(path)?;
        self.doc.put(obj, "blob", hash)?;
        Ok(id)
    }
    pub fn rename(&mut self, id: &str, path: &str) -> Result<()> {
        self.check_name(Some(id), path)?;
        let obj = self.object(id)?;
        self.doc.put(&obj, "path", path)?;
        self.touch(&obj)
    }
    pub fn remove(&mut self, id: &str) -> Result<()> {
        let obj = self.object(id)?;
        self.doc.put(obj, "live", "")?;
        Ok(())
    }
    pub fn update_asset(&mut self, id: &str, hash: &str) -> Result<()> {
        ensure!(
            hash.len() == 64 && hash.bytes().all(|x| x.is_ascii_hexdigit()),
            "Invalid asset digest"
        );
        let obj = self.object(id)?;
        ensure!(self.doc.get(&obj, "blob")?.is_some(), "Not an asset");
        self.doc.put(&obj, "blob", hash)?;
        self.touch(&obj)
    }
    /// For whole-file imports from external tools.
    pub fn update(&mut self, id: &str, text: &str) -> Result<()> {
        let body = self.body(id)?;
        if self.doc.text(&body)? == text {
            return Ok(());
        }
        self.doc.update_text(&body, text)?;
        self.touch(&self.object(id)?)
    }
    /// Apply disjoint UTF-16 ranges in a single change. Keeping the span
    /// between delimiters intact preserves its character IDs for coauthors,
    /// anchors and undo. Ranges refer to the same pre-edit document.
    fn splice_many(&mut self, id: &str, edits: &[(usize, usize, &str)]) -> Result<()> {
        ensure!(!edits.is_empty(), "Empty edit list");
        let body = self.body(id)?;
        let original = self.doc.text(&body)?;
        let units: Vec<_> = original.encode_utf16().collect();
        let boundary =
            |n: usize| n <= units.len() && !matches!(units.get(n), Some(0xdc00..=0xdfff));
        let mut previous = 0;
        let mut bytes = original.len();
        for &(start, delete, text) in edits {
            let stop = start.checked_add(delete).context("Invalid edit range")?;
            ensure!(
                start >= previous && boundary(start) && boundary(stop),
                "Invalid or overlapping UTF-16 edits"
            );
            ensure!(!text.contains('\0'), "Invalid source text");
            bytes -= String::from_utf16(&units[start..stop])?.len();
            bytes += text.len();
            previous = stop;
        }
        ensure!(bytes <= 4 * 1024 * 1024, "Source file too large");
        let obj = self.object(id)?;
        // The adapter closes prior transactions before requesting this batch.
        let result = (|| {
            for &(start, delete, text) in edits.iter().rev() {
                self.doc.splice_text(&body, start, delete as isize, text)?;
            }
            self.touch(&obj)
        })();
        if result.is_err() {
            self.doc.rollback();
        }
        result
    }
    pub fn splice(&mut self, id: &str, start: usize, delete: usize, value: &str) -> Result<()> {
        let body = self.body(id)?;
        let len = self.doc.length(&body);
        if start > len || delete > len - start {
            bail!("Edit outside text bounds")
        }
        self.doc.splice_text(&body, start, delete as isize, value)?;
        self.touch(&self.object(id)?)
    }
}

#[cfg(test)]
mod tests;
