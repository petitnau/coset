//! Both the editor and service apply this filter. It only parses rules and
//! checks relative paths. Reading local files is the host's responsibility.
use crate::check_path;
use anyhow::Result;
use ignore::gitignore::{Gitignore, GitignoreBuilder};
use std::path::Path;

#[derive(Clone)]
pub struct Policy {
    ignore: Gitignore,
    pub rules: String,
}
impl Policy {
    pub fn parse(rules: &str) -> Result<Self> {
        let mut builder = GitignoreBuilder::new("");
        for line in rules.lines() {
            builder.add_line(None, line)?;
        }
        Ok(Self {
            ignore: builder.build()?,
            rules: rules.to_owned(),
        })
    }
    pub fn reserved(path: &str) -> bool {
        check_path(path).is_err()
            || path.split('/').any(|p| {
                matches!(
                    p,
                    "node_modules"
                        | "build"
                        | "target"
                        | "dist"
                        | "out"
                        | "__pycache__"
                        | "DerivedData"
                        | "vendor"
                )
            })
    }
    pub fn skip(&self, path: &str, dir: bool) -> bool {
        Self::reserved(path) || self.ignored(path, dir)
    }
    pub fn ignored(&self, path: &str, dir: bool) -> bool {
        self.ignore
            .matched_path_or_any_parents(Path::new(path), dir)
            .is_ignore()
    }
    pub fn allowed(&self, path: &str) -> bool {
        !self.skip(path, false) && file_type(path).is_some()
    }
}

/// true = opaque, immutable asset. Only explicitly supported file types cross
/// the collaboration boundary. A .cosetignore file can narrow this further.
pub fn file_type(path: &str) -> Option<bool> {
    let ext = path.rsplit_once('.')?.1.to_ascii_lowercase();
    match ext.as_str() {
        "tex" | "bib" | "cls" | "sty" | "bst" | "clo" | "bbx" | "cbx" | "ltx" | "dtx" | "cfg"
        | "def" | "ins" | "md" | "markdown" | "txt" | "typ" | "csv" | "tsv" | "dat" | "tikz"
        | "pgf" | "rst" | "org" | "rmd" | "qmd" | "rs" | "py" | "swift" | "jl" | "r" | "m"
        | "cpp" | "h" | "c" | "js" | "ts" | "html" | "css" | "texi" => Some(false),
        "pdf" | "png" | "jpg" | "jpeg" | "eps" | "svg" | "webp" | "gif" | "tif" | "tiff"
        | "otf" | "ttf" => Some(true),
        _ => None,
    }
}
