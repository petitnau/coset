//! Read older private recovery drafts. New files go through external.rs.
use super::{read_checked, Base, Workspace};
use anyhow::{ensure, Context, Result};
use coset_core::{digest, Version};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};

impl Base {
    pub(super) fn prior_heads(&self, changed: bool) -> Vec<Version> {
        let mut earlier = self.earlier.clone();
        if changed && earlier.last() != Some(&self.version) {
            // Remember the start of the session as well as recent projections.
            // These are heads in an existing journal, not copies of the paper.
            if earlier.len() >= 4 {
                earlier.remove(1);
            }
            earlier.push(self.version.clone());
        }
        earlier
    }
}

impl Workspace {
    pub(super) fn prior_versions(&self, id: &str, prior: Option<&Base>) -> Result<Vec<Version>> {
        let Some(prior) = prior.filter(|p| !p.asset) else {
            return Ok(Vec::new());
        };
        let incoming: bool = self.store.0.query_row(
            "SELECT EXISTS(SELECT 1 FROM incoming_files WHERE id=? AND seq>?)",
            params![id, prior.through],
            |r| r.get(0),
        )?;
        Ok(prior.prior_heads(incoming))
    }

    pub fn reviews(&self) -> Result<Vec<Value>> {
        let mut stmt = self
            .store
            .0
            .prepare("SELECT token,id,path,recorded FROM reviews ORDER BY recorded DESC,token")?;
        let rows = stmt.query_map([], |r| {
            Ok(
                json!({"token":r.get::<_,String>(0)?, "id":r.get::<_,String>(1)?,
                "path":r.get::<_,String>(2)?, "recorded":r.get::<_,i64>(3)?}),
            )
        })?;
        let mut result = self.external_rows();
        for row in rows {
            let item = row?;
            if self.file_is_allowed(item["path"].as_str().unwrap_or("")) {
                result.push(item);
            }
        }
        Ok(result)
    }

    pub fn review(&self, id: &str, token: &str) -> Result<Value> {
        let (path, hash): (String, String) = self
            .store
            .0
            .query_row(
                "SELECT path,hash FROM reviews WHERE token=? AND id=?",
                params![token, id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?
            .context("This save has already been reviewed.")?;
        ensure!(
            self.file_is_allowed(&path),
            "That path is excluded on this computer."
        );
        let bytes = read_checked(&self.recovered_path(&path, &hash)?, false)
            .context("The recovery copy could not be opened.")?;
        ensure!(
            digest(&bytes) == hash,
            "The recovery copy has changed. Check Recovered Files."
        );
        Ok(json!({"path":path,"seq":self.store.latest()?,"text":String::from_utf8(bytes)?}))
    }

    pub fn dismiss(&self, id: &str, token: &str) -> Result<()> {
        ensure!(
            self.store.0.execute(
                "DELETE FROM reviews WHERE token=? AND id=?",
                params![token, id]
            )? == 1,
            "This save has already been reviewed."
        );
        Ok(())
    }
}
