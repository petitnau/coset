use super::text::{self, Part};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{
    digest,
    merge::{Changes, Document},
    path_key,
    paths::Policy,
    Replica, Version,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Deserialize)]
pub(super) struct Choice {
    choice: String,
    text: Option<String>,
}
pub(super) type Choices = BTreeMap<String, Choice>;
impl Choice {
    fn text(&self, ours: &str, theirs: &str) -> Result<String> {
        Ok(match self.choice.as_str() {
            "ours" => ours.to_owned(),
            "theirs" => theirs.to_owned(),
            "edit" => self.text.clone().context("Enter the resolution.")?,
            _ => bail!("Choose a resolution for this passage."),
        })
    }
}

#[derive(Debug, Serialize)]
pub(super) struct Item {
    pub id: String,
    pub path: String,
    pub base: Option<Document>,
    pub ours: Option<Document>,
    pub theirs: Option<Document>,
    pub result: Option<Document>,
    pub key: Option<String>,
    pub parts: Vec<Part>,
    #[serde(skip)]
    replace_id: Option<String>,
}

impl Item {
    pub(super) fn simple(id: String, ours: Option<Document>, result: Option<Document>) -> Self {
        let path = result
            .as_ref()
            .or(ours.as_ref())
            .map(|d| d.path.clone())
            .unwrap_or_else(|| id.clone());
        Self {
            id,
            path,
            ours,
            result,
            base: None,
            theirs: None,
            key: None,
            parts: vec![],
            replace_id: None,
        }
    }

    pub(super) fn three(
        id: String,
        base: Option<Document>,
        ours: Option<Document>,
        theirs: Option<Document>,
        git_conflict: bool,
    ) -> Result<Self> {
        let path = theirs
            .as_ref()
            .or(ours.as_ref())
            .context("Both files were removed.")?
            .path
            .clone();
        let mut item = Self {
            id,
            path,
            base,
            ours,
            theirs,
            result: None,
            key: None,
            parts: vec![],
            replace_id: None,
        };
        if !git_conflict && item.ours == item.base {
            item.result.clone_from(&item.theirs);
        } else if let (Some(old), Some(a), Some(b)) = (&item.base, &item.ours, &item.theirs) {
            let path = if old.path == a.path {
                &b.path
            } else if old.path == b.path || a.path == b.path {
                &a.path
            } else {
                return item.choose_file();
            };
            let mut result = a.clone();
            result.path.clone_from(path);
            if !git_conflict && (&a.text, &a.blob) == (&old.text, &old.blob) {
                result.text.clone_from(&b.text);
                result.blob.clone_from(&b.blob);
            } else if git_conflict
                || ((&b.text, &b.blob) != (&old.text, &old.blob)
                    && (&b.text, &b.blob) != (&a.text, &a.blob))
            {
                let (Some(original), Some(current), Some(incoming)) = (&old.text, &a.text, &b.text)
                else {
                    return item.choose_file();
                };
                let parts = text::split(path, original, current, incoming)?;
                if let [Part::Plain { text }] = parts.as_slice() {
                    if git_conflict {
                        // Git still classified the file as conflicted (e.g.
                        // two adjacent lines). Show the combined candidate,
                        // but require the reviewer to explicitly approve it.
                        let key =
                            digest(&serde_json::to_vec(&(path, original, current, incoming))?);
                        item.parts = vec![Part::Conflict {
                            key,
                            line: 1,
                            base: original.clone(),
                            ours: current.clone(),
                            theirs: incoming.clone(),
                        }];
                    }
                    result.text = Some(text.clone());
                } else {
                    result.text = Some(
                        parts
                            .iter()
                            .map(|p| match p {
                                Part::Plain { text } => text.as_str(),
                                Part::Conflict { ours, .. } => ours.as_str(),
                            })
                            .collect(),
                    );
                    item.parts = parts;
                }
            }
            item.path.clone_from(path);
            item.result = Some(result);
        } else {
            return item.choose_file();
        }
        Ok(item)
    }

    fn choose_file(mut self) -> Result<Self> {
        self.key = Some(digest(&serde_json::to_vec(&(
            &self.path,
            &self.base,
            &self.ours,
            &self.theirs,
        ))?));
        self.result.clone_from(&self.ours);
        Ok(self)
    }

    pub(super) fn resolve(&self, choices: &mut Choices) -> Result<Option<Document>> {
        let mut document = self.result.clone();
        if let Some(key) = &self.key {
            let decision = choices
                .remove(key)
                .with_context(|| format!("Choose a version of {}.", self.path))?;
            document = match decision.choice.as_str() {
                "ours" => self.ours.clone(),
                "theirs" => self.theirs.clone(),
                _ => bail!("Choose one of the files for {}.", self.path),
            };
        } else if !self.parts.is_empty() {
            let mut output = String::new();
            for part in &self.parts {
                match part {
                    Part::Plain { text } => output.push_str(text),
                    Part::Conflict {
                        key, ours, theirs, ..
                    } => output.push_str(
                        &choices
                            .remove(key)
                            .with_context(|| format!("Resolve all conflicts in {}.", self.path))?
                            .text(ours, theirs)?,
                    ),
                }
                ensure!(
                    output.len() <= 4 * 1024 * 1024,
                    "The resolution for {} is too large.",
                    self.path
                );
            }
            ensure!(
                !output.contains('\0'),
                "The resolution contains an invalid character."
            );
            document.as_mut().context("Missing file result.")?.text = Some(output);
        }
        Ok(document)
    }
}

pub(super) type Tree = BTreeMap<String, Document>;

pub(super) fn read(doc: &mut Replica, version: Option<&Version>) -> Result<Tree> {
    let list = match version {
        Some(v) => doc.entries_at(v)?,
        None => doc.entries()?,
    };
    let mut tree = Tree::new();
    for file in list {
        ensure!(
            !file.conflicted,
            "Resolve the file conflict in {} before merging.",
            file.path
        );
        let text = if !file.is_text() {
            None
        } else {
            Some(match version {
                Some(v) => doc.text_at(&file.id, v)?,
                None => doc.text(&file.id)?,
            })
        };
        tree.insert(
            file.id,
            Document {
                path: file.path,
                text,
                blob: file.blob,
            },
        );
    }
    Ok(tree)
}

#[derive(Serialize)]
pub(super) struct Plan {
    pub files: Vec<Item>,
    pub unchanged: Vec<Document>,
}
impl Plan {
    pub fn build(base: Tree, ours: Tree, theirs: Tree, policy: &Policy) -> Result<Self> {
        let mut files = vec![];
        let mut touched = BTreeSet::new();
        let added: BTreeMap<_, _> = ours
            .iter()
            .filter(|(id, _)| !base.contains_key(*id))
            .map(|(id, d)| (path_key(&d.path), id))
            .collect();
        for id in base.keys().chain(theirs.keys()).collect::<BTreeSet<_>>() {
            let old = base.get(id);
            let current = ours.get(id);
            let source = theirs.get(id);
            if old == source || current == source {
                continue;
            }
            for file in [old, current, source].into_iter().flatten() {
                ensure!(
                    policy.allowed(&file.path),
                    "The merge changes {} which this folder excludes. Check .cosetignore first.",
                    file.path
                );
            }
            let mut replaced = None;
            let mut target = current;
            if old.is_none() && current.is_none() {
                if let Some(prior) = source.and_then(|s| added.get(&path_key(&s.path))) {
                    ensure!(
                        !theirs.contains_key(*prior),
                        "Two branches use the same path for different files. Rename one first."
                    );
                    replaced = Some((*prior).clone());
                    target = ours.get(*prior);
                    touched.insert((*prior).clone());
                }
            }
            let mut item = Item::three(
                id.clone(),
                old.cloned(),
                target.cloned(),
                source.cloned(),
                false,
            )?;
            item.replace_id = replaced;
            if item.key.is_some() || !item.parts.is_empty() || item.result != item.ours {
                touched.insert(id.clone());
                files.push(item);
            }
        }
        files.sort_by_cached_key(|f| path_key(&f.path));
        let unchanged = ours
            .into_iter()
            .filter(|(id, f)| !touched.contains(id) && policy.allowed(&f.path))
            .map(|(_, file)| file)
            .collect();
        Ok(Self { files, unchanged })
    }

    pub fn resolve(&self, mut choices: Choices) -> Result<Changes> {
        let mut changes = Changes::new();
        for item in &self.files {
            let resolved = item.resolve(&mut choices)?;
            if resolved != item.ours {
                if let Some(old) = &item.replace_id {
                    changes.insert(old.clone(), None);
                }
                changes.insert(item.id.clone(), resolved);
            }
        }
        ensure!(
            choices.is_empty(),
            "A resolution no longer matches the review. Refresh the merge."
        );
        Ok(changes)
    }
}
