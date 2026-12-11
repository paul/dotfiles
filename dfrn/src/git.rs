//! The engine's `Repo`, with the diff algorithm from the user's git config.
//!
//! `git diff-tree` is plumbing, and plumbing ignores `diff.algorithm`, so the
//! engine's hunks are always Myers. Only `canonical_patch` produces hunks, so
//! it is the one method that changes; the rest delegate.

use std::path::Path;
use std::process::{Command, Stdio};

use differential_engine::EngineError;
use differential_engine::gitio::Repo;
use differential_engine::ports::{
    AttrValue, AttributeSource, DiffSource, ObjectReader, RangeResolver,
};

pub struct Git {
    pub repo: Repo,
    algorithm: Option<String>,
}

impl Git {
    pub fn open(dir: &Path) -> Result<Self, EngineError> {
        let repo = Repo::open(dir)?;
        let algorithm = configured_algorithm(repo.root());
        Ok(Git { repo, algorithm })
    }

    pub fn algorithm(&self) -> Option<&str> {
        self.algorithm.as_deref()
    }
}

/// `git config diff.algorithm`, or `None` when unset (git's default, Myers).
fn configured_algorithm(root: &Path) -> Option<String> {
    let out = Command::new("git")
        .args(["config", "--get", "diff.algorithm"])
        .current_dir(root)
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let value = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (out.status.success() && !value.is_empty()).then_some(value)
}

impl DiffSource for Git {
    fn raw_records(&self, base: &str, head: &str) -> Result<Vec<u8>, EngineError> {
        self.repo.raw_records(base, head)
    }

    fn canonical_patch(&self, base: &str, head: &str) -> Result<Vec<u8>, EngineError> {
        let Some(algorithm) = &self.algorithm else {
            return self.repo.canonical_patch(base, head);
        };
        // The engine's argv (gitio.rs), plus the algorithm.
        let mut cmd = Command::new("git");
        cmd.args(["-c", "core.quotepath=false", "diff-tree", "-r", "-U0"])
            .arg(format!("--diff-algorithm={algorithm}"))
            .args(["--no-renames", "--no-color", "--no-ext-diff", base, head])
            .current_dir(self.repo.root())
            .stdin(Stdio::null());
        let out = cmd
            .output()
            .map_err(|source| EngineError::GitSpawn { source })?;
        if !out.status.success() {
            return Err(EngineError::GitCommand {
                command: format!("git diff-tree --diff-algorithm={algorithm} {base} {head}"),
                code: out.status.code(),
                stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            });
        }
        Ok(out.stdout)
    }

    fn rename_records(&self, base: &str, head: &str) -> Result<Vec<u8>, EngineError> {
        self.repo.rename_records(base, head)
    }
}

impl RangeResolver for Git {
    fn merge_base(&self, a: &str, b: &str) -> Result<String, EngineError> {
        self.repo.merge_base(a, b)
    }

    fn resolve_endpoint(&self, rev: &str) -> Result<String, EngineError> {
        self.repo.resolve_endpoint(rev)
    }
}

impl AttributeSource for Git {
    fn check_attr(&self, attr: &str, paths: &[&[u8]]) -> Result<Vec<AttrValue>, EngineError> {
        self.repo.check_attr(attr, paths)
    }
}

impl ObjectReader for Git {
    fn blob(&self, rev: &str, path: &[u8]) -> Result<Option<Vec<u8>>, EngineError> {
        self.repo.blob(rev, path)
    }

    fn blobs(&self, specs: &[(&str, &[u8])]) -> Result<Vec<Option<Vec<u8>>>, EngineError> {
        self.repo.blobs(specs)
    }

    fn require_object(&self, oid: &str) -> Result<(), EngineError> {
        self.repo.require_object(oid)
    }
}
