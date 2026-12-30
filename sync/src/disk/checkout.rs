//! A workspace follows one checkout. A linked worktree has its own HEAD,
//! including when the Coset folder is a subdirectory of the working tree.
use super::{RootIdentity, Workspace};
use anyhow::{ensure, Result};

impl Workspace {
    pub(crate) fn git_head(&self) -> Result<Option<String>> {
        ensure!(
            self.root_id.matches(RootIdentity::read(&self.root)?),
            "Project folder was moved or replaced"
        );
        coset_files::git_head(&self.root)
    }

    pub fn check_branch(&self) -> Result<()> {
        ensure!(
            !self.switch_pending()?,
            "A branch switch was interrupted. Finish the switch in Coset before editing."
        );
        let pinned = self.store.get::<String>("branch")?;
        let Some(head) = self.git_head()? else {
            ensure!(
                pinned.is_none(),
                "Git checkout is missing. Restore the original checkout to resume this workspace."
            );
            return Ok(());
        };
        if let Some(stored) = pinned {
            ensure!(
                stored == head,
                "Git checkout changed. Return to {} to resume this workspace.",
                stored.trim_start_matches("ref: refs/heads/")
            );
        } else {
            self.store.set("branch", &head)?;
        }
        Ok(())
    }
}
