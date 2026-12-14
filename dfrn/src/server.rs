//! `dfrn serve`: one JSON object per line on stdin and stdout.
//!
//! Request:  {"id": 1, "method": "open", "params": {...}}
//! Response: {"id": 1, "result": ...} or {"id": 1, "error": "..."}
//! Event:    {"event": "progress" | "grouped" | "group_failed", "params": {...}}
//!
//! Nothing else may write to stdout: the client reads every line as protocol.

use std::collections::BTreeMap;
use std::io::{BufRead, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use anyhow::{Context, anyhow, bail};
use differential_engine::artefact::symbols::SymbolReaders;
use differential_engine::config::Config;
use differential_engine::grouping::{GroupingOptions, Progress};
use differential_engine::lang::LanguageRegistry;
use differential_engine::pipeline::resolve_picked;
use differential_engine::plan::ReviewSource;
use differential_engine::EngineError;
use differential_engine::ports::{GroupingCache, ObjectReader, RangeResolver};
use differential_engine::store::{FsArtefactStore, FsGroupingCache, OsConfigSource};
use differential_engine::{resolve_range, run_grouped_pipeline, run_pipeline};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::backend::{self, BackendConfig};
use crate::git::Git;

type Out = Arc<Mutex<Box<dyn Write + Send>>>;

fn send(out: &Out, v: &Value) {
    let mut w = out.lock().expect("stdout lock");
    // A closed stdout means the client is gone; there is nobody to tell.
    let _ = writeln!(w, "{v}");
    let _ = w.flush();
}

struct Shared {
    git: Git,
    config: Config,
    langs: LanguageRegistry,
    symbols: SymbolReaders,
    backend: BackendConfig,
}

/// What `open` resolved, so `group` and `file_sides` answer for the same
/// endpoints even when the worktree moves on.
struct Opened {
    generation: u64,
    source: ReviewSource,
    base: String,
    head: String,
}

pub struct Server {
    shared: Arc<Shared>,
    out: Out,
    opened: Option<Opened>,
    generation: u64,
    cancel: Option<Arc<AtomicBool>>,
}

#[derive(Deserialize)]
struct Request {
    id: Value,
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Deserialize)]
struct OpenParams {
    /// A range as `dfr` takes it: `a..b`, `a...b`, or two revs.
    #[serde(default)]
    range: Vec<String>,
    /// Review the working tree against this rev instead of a range.
    worktree_base: Option<String>,
    /// With `worktree_base`, use its merge-base with HEAD.
    #[serde(default)]
    merge_base: bool,
}

#[derive(Deserialize)]
struct GroupParams {
    #[serde(default)]
    fresh: bool,
}

#[derive(Deserialize)]
struct FileParams {
    paths: Vec<String>,
}

impl Server {
    pub fn new(
        dir: &std::path::Path,
        backend: BackendConfig,
        out: Box<dyn Write + Send>,
    ) -> anyhow::Result<Self> {
        let git = Git::open(dir)?;
        let config = Config::load(&OsConfigSource, git.repo.root(), None, None)?;
        Ok(Server {
            shared: Arc::new(Shared {
                git,
                config,
                langs: LanguageRegistry::builtin(),
                symbols: differential_symbols::readers(),
                backend,
            }),
            out: Arc::new(Mutex::new(out)),
            opened: None,
            generation: 0,
            cancel: None,
        })
    }

    pub fn run(&mut self, input: impl BufRead) -> anyhow::Result<()> {
        for line in input.lines() {
            let line = line?;
            if line.trim().is_empty() {
                continue;
            }
            let reply = match serde_json::from_str::<Request>(&line) {
                Ok(req) => {
                    let id = req.id.clone();
                    match self.dispatch(req) {
                        Ok(result) => json!({"id": id, "result": result}),
                        Err(e) => json!({"id": id, "error": format!("{e:#}")}),
                    }
                }
                Err(e) => json!({"id": null, "error": format!("bad request: {e}")}),
            };
            send(&self.out, &reply);
        }
        // stdin closed: the editor is gone, so stop any agent still running.
        if let Some(c) = &self.cancel {
            c.store(true, Ordering::SeqCst);
        }
        Ok(())
    }

    fn dispatch(&mut self, req: Request) -> anyhow::Result<Value> {
        match req.method.as_str() {
            "open" => self.open(serde_json::from_value(req.params)?),
            "group" => self.group(serde_json::from_value(req.params)?),
            "cancel" => {
                if let Some(c) = self.cancel.take() {
                    c.store(true, Ordering::SeqCst);
                }
                Ok(json!(true))
            }
            "file_sides" => self.file_sides(serde_json::from_value(req.params)?),
            "info" => Ok(json!({
                "root": self.shared.git.repo.root(),
                "diff_algorithm": self.shared.git.algorithm(),
            })),
            other => bail!("unknown method {other}"),
        }
    }

    fn open(&mut self, p: OpenParams) -> anyhow::Result<Value> {
        let git = &self.shared.git;
        let source = match (&p.worktree_base, p.range.is_empty()) {
            (Some(base), true) => {
                let base = if p.merge_base {
                    git.merge_base(base, "HEAD")?
                } else {
                    git.resolve_endpoint(base)?
                };
                resolve_picked(&git.repo, base, true)?
            }
            (None, false) => {
                let spec: Vec<&str> = p.range.iter().map(String::as_str).collect();
                resolve_range(git, &spec)?
            }
            _ => bail!("give either `range` or `worktree_base`"),
        };
        let s = &self.shared;
        let out = run_pipeline(git, &source, &s.config, &s.langs, &s.symbols)?;
        let doc = out
            .document
            .ok_or_else(|| anyhow!("differential's invariants failed:\n{}", out.report))?;

        let mut content = BTreeMap::new();
        for (entry, hunk) in doc.hunks.iter().zip(&out.view.hunks) {
            content.insert(
                entry.id.clone(),
                json!({"removed": lines(&hunk.removed), "added": lines(&hunk.added)}),
            );
        }

        if let Some(c) = self.cancel.take() {
            c.store(true, Ordering::SeqCst);
        }
        self.generation += 1;
        self.opened = Some(Opened {
            generation: self.generation,
            source,
            base: out.base.clone(),
            head: out.head.clone(),
        });
        Ok(json!({
            "generation": self.generation,
            "base": out.base,
            "head": out.head,
            "diff_algorithm": git.algorithm(),
            "document": doc,
            "content": content,
        }))
    }

    /// Start grouping on a worker thread. The answer comes as events, because
    /// a cache miss is a model call that takes minutes.
    fn group(&mut self, p: GroupParams) -> anyhow::Result<Value> {
        let opened = self.opened.as_ref().context("call open first")?;
        if let Some(c) = self.cancel.take() {
            c.store(true, Ordering::SeqCst);
        }
        let cancel = Arc::new(AtomicBool::new(false));
        self.cancel = Some(cancel.clone());

        let shared = self.shared.clone();
        let out = self.out.clone();
        let source = opened.source.clone();
        let generation = opened.generation;
        std::thread::spawn(move || {
            let report = |progress: Progress| {
                let params = match progress {
                    Progress::Grouping { backend, cached } => {
                        json!({"generation": generation, "stage": "grouping", "backend": backend, "cached": cached})
                    }
                    other => json!({"generation": generation, "stage": format!("{other:?}").to_lowercase()}),
                };
                send(&out, &json!({"event": "progress", "params": params}));
            };
            let result = (|| -> anyhow::Result<Value> {
                let git = &shared.git;
                let fetch = backend::fetch_command()?;
                let backend =
                    backend::build(&shared.backend, &fetch, git.repo.root()).with_cancel(cancel);
                let artefacts = FsArtefactStore::for_repo(&git.repo)?;
                // A model sometimes answers with broken JSON, and a second
                // call usually does not. Neither attempt is cached unless it
                // parses (see HeldCache).
                let mut attempt = 0;
                let grouped = loop {
                    attempt += 1;
                    let cache = HeldCache::new(FsGroupingCache::for_repo(&git.repo)?, p.fresh || attempt > 1);
                    let run = run_grouped_pipeline(
                        git,
                        &source,
                        &shared.config,
                        &shared.langs,
                        &shared.symbols,
                        &GroupingOptions {
                            backend: &backend,
                            cache: &cache,
                            artefacts: &artefacts,
                            fetch: &fetch,
                            progress: Some(&report),
                        },
                    );
                    match run {
                        Ok(out) => {
                            cache.keep()?;
                            break out;
                        }
                        Err(EngineError::GroupingParse { .. }) if attempt == 1 => {
                            send(&out, &json!({"event": "progress", "params": {"generation": generation, "stage": "retrying"}}));
                        }
                        Err(e) => return Err(e.into()),
                    }
                };
                let doc = grouped
                    .document
                    .ok_or_else(|| anyhow!("invariants failed:\n{}", grouped.report))?;
                Ok(serde_json::to_value(doc)?)
            })();
            let event = match result {
                Ok(doc) => json!({"event": "grouped", "params": {"generation": generation, "document": doc}}),
                Err(e) => json!({"event": "group_failed", "params": {"generation": generation, "error": format!("{e:#}")}}),
            };
            send(&out, &event);
        });
        Ok(json!({"generation": generation}))
    }

    /// Both sides of each file, for context lines, syntax and re-anchoring,
    /// keyed by path. A side is `null` where the file does not exist.
    fn file_sides(&self, p: FileParams) -> anyhow::Result<Value> {
        let opened = self.opened.as_ref().context("call open first")?;
        let mut specs = Vec::with_capacity(p.paths.len() * 2);
        for path in &p.paths {
            specs.push((opened.base.as_str(), path.as_bytes()));
            specs.push((opened.head.as_str(), path.as_bytes()));
        }
        let blobs = self.shared.git.blobs(&specs)?;
        let text = |b: &Option<Vec<u8>>| b.as_ref().map(|b| String::from_utf8_lossy(b).into_owned());
        let mut out = serde_json::Map::new();
        for (path, sides) in p.paths.iter().zip(blobs.chunks(2)) {
            let side = if sides.iter().flatten().any(|b| b.contains(&0)) {
                json!({"binary": true})
            } else {
                json!({"old": text(&sides[0]), "new": text(&sides[1])})
            };
            out.insert(path.clone(), side);
        }
        Ok(Value::Object(out))
    }
}

/// The grouping cache, written only once the response has parsed.
///
/// The engine caches a model's response before it parses it, so one broken
/// answer would replay on every later run (thepartly/differential#132).
/// This holds the write until the caller calls `keep`. `skip_reads` makes a
/// fresh call whose good answer still replaces the cached one.
struct HeldCache {
    inner: FsGroupingCache,
    skip_reads: bool,
    held: Mutex<Vec<(String, String)>>,
}

impl HeldCache {
    fn new(inner: FsGroupingCache, skip_reads: bool) -> Self {
        HeldCache {
            inner,
            skip_reads,
            held: Mutex::new(Vec::new()),
        }
    }

    fn keep(&self) -> Result<(), EngineError> {
        for (key, response) in self.held.lock().expect("cache lock").drain(..) {
            self.inner.put(&key, &response)?;
        }
        Ok(())
    }
}

impl GroupingCache for HeldCache {
    fn get(&self, key: &str) -> Result<Option<String>, EngineError> {
        if self.skip_reads {
            return Ok(None);
        }
        self.inner.get(key)
    }

    fn put(&self, key: &str, response: &str) -> Result<(), EngineError> {
        self.held
            .lock()
            .expect("cache lock")
            .push((key.to_string(), response.to_string()));
        Ok(())
    }
}

fn lines(ls: &[Vec<u8>]) -> Vec<String> {
    ls.iter().map(|l| String::from_utf8_lossy(l).into_owned()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use differential_engine::gitio::Repo;

    fn cache(dir: &std::path::Path) -> FsGroupingCache {
        let ok = std::process::Command::new("git")
            .args(["init", "-q"])
            .current_dir(dir)
            .status()
            .unwrap()
            .success();
        assert!(ok);
        FsGroupingCache::for_repo(&Repo::open(dir).unwrap()).unwrap()
    }

    #[test]
    fn a_response_reaches_the_cache_only_when_kept() {
        let dir = tempfile::TempDir::new().unwrap();
        let held = HeldCache::new(cache(dir.path()), false);
        held.put("k", "broken").unwrap();
        drop(held);
        assert_eq!(cache(dir.path()).get("k").unwrap(), None);

        let held = HeldCache::new(cache(dir.path()), false);
        held.put("k", "good").unwrap();
        held.keep().unwrap();
        assert_eq!(cache(dir.path()).get("k").unwrap().as_deref(), Some("good"));
    }

    #[test]
    fn a_fresh_run_ignores_the_cache_but_replaces_it() {
        let dir = tempfile::TempDir::new().unwrap();
        cache(dir.path()).put("k", "old").unwrap();
        let held = HeldCache::new(cache(dir.path()), true);
        assert_eq!(held.get("k").unwrap(), None);
        held.put("k", "new").unwrap();
        held.keep().unwrap();
        assert_eq!(cache(dir.path()).get("k").unwrap().as_deref(), Some("new"));
    }
}
