use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};

use serde_json::{Value, json};

// Myers and histogram split this edit differently (found by search).
const OLD: &str = "end\nreturn x\n{\n{\n{\nreturn x\nreturn x\n";
const NEW: &str = "end\nfoo()\n{\nend\nreturn x\nreturn x\n";

fn git(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .args(args)
        .current_dir(dir)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?}");
}

fn fixture(algorithm: Option<&str>) -> tempfile::TempDir {
    let dir = tempfile::TempDir::new().unwrap();
    let p = dir.path();
    git(p, &["init", "-q", "-b", "main"]);
    git(p, &["config", "user.email", "t@example.com"]);
    git(p, &["config", "user.name", "t"]);
    if let Some(a) = algorithm {
        git(p, &["config", "diff.algorithm", a]);
    }
    std::fs::write(p.join("f.txt"), OLD).unwrap();
    git(p, &["add", "."]);
    git(p, &["commit", "-qm", "old"]);
    std::fs::write(p.join("f.txt"), NEW).unwrap();
    git(p, &["commit", "-qam", "new"]);
    dir
}

struct Serve {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
    next: u64,
}

impl Serve {
    fn start(repo: &Path) -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_dfrn"))
            .args(["serve", "--repo"])
            .arg(repo)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let stdin = child.stdin.take().unwrap();
        let stdout = BufReader::new(child.stdout.take().unwrap());
        Serve {
            child,
            stdin,
            stdout,
            next: 0,
        }
    }

    fn call(&mut self, method: &str, params: Value) -> Value {
        self.next += 1;
        let req = json!({"id": self.next, "method": method, "params": params});
        writeln!(self.stdin, "{req}").unwrap();
        let mut line = String::new();
        self.stdout.read_line(&mut line).unwrap();
        let reply: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(reply["id"], json!(self.next));
        reply
    }
}

impl Drop for Serve {
    fn drop(&mut self) {
        let _ = self.child.kill();
    }
}

fn spans(open: &Value) -> Vec<(u64, u64, u64, u64)> {
    open["result"]["document"]["hunks"]
        .as_array()
        .unwrap()
        .iter()
        .map(|h| {
            let n = |k: &str| h[k].as_u64().unwrap();
            (n("old_start"), n("old_count"), n("new_start"), n("new_count"))
        })
        .collect()
}

#[test]
fn hunks_follow_the_configured_diff_algorithm() {
    let repo = fixture(Some("histogram"));
    let mut s = Serve::start(repo.path());
    let open = s.call("open", json!({"range": ["HEAD~1..HEAD"]}));
    assert_eq!(open["result"]["diff_algorithm"], json!("histogram"));
    assert_eq!(spans(&open), vec![(1, 0, 2, 3), (3, 4, 5, 0)]);
}

#[test]
fn without_config_hunks_are_myers() {
    let repo = fixture(None);
    let mut s = Serve::start(repo.path());
    let open = s.call("open", json!({"range": ["HEAD~1..HEAD"]}));
    assert_eq!(open["result"]["diff_algorithm"], Value::Null);
    assert_eq!(spans(&open), vec![(2, 3, 2, 1), (5, 0, 4, 1)]);
}

#[test]
fn open_carries_each_hunks_lines_and_file_sides_both_texts() {
    let repo = fixture(Some("histogram"));
    let mut s = Serve::start(repo.path());
    let open = s.call("open", json!({"range": ["HEAD~1..HEAD"]}));
    let content = &open["result"]["content"];
    assert_eq!(content["h0"]["added"], json!(["foo()", "{", "end"]));
    assert_eq!(
        content["h1"]["removed"],
        json!(["{", "{", "{", "return x"])
    );
    let sides = s.call("file_sides", json!({"paths": ["f.txt"]}));
    assert_eq!(sides["result"]["f.txt"]["old"], json!(OLD));
    assert_eq!(sides["result"]["f.txt"]["new"], json!(NEW));
}

#[test]
fn a_worktree_review_sees_uncommitted_and_untracked_work() {
    let repo = fixture(None);
    std::fs::write(repo.path().join("f.txt"), format!("{NEW}tail\n")).unwrap();
    std::fs::write(repo.path().join("new.txt"), "fresh\n").unwrap();
    let mut s = Serve::start(repo.path());
    let open = s.call("open", json!({"worktree_base": "HEAD"}));
    let files: Vec<&str> = open["result"]["document"]["files"]
        .as_array()
        .unwrap()
        .iter()
        .map(|f| f["path"].as_str().unwrap())
        .collect();
    assert_eq!(files, vec!["f.txt", "new.txt"]);
    let sides = s.call("file_sides", json!({"paths": ["new.txt"]}));
    assert_eq!(sides["result"]["new.txt"]["old"], Value::Null);
    assert_eq!(sides["result"]["new.txt"]["new"], json!("fresh\n"));
}

#[test]
fn errors_come_back_on_the_request_and_the_server_stays_up() {
    let repo = fixture(None);
    let mut s = Serve::start(repo.path());
    let bad = s.call("file_sides", json!({"paths": ["f.txt"]}));
    assert!(bad["error"].as_str().unwrap().contains("open first"));
    let open = s.call("open", json!({"range": ["nope..HEAD"]}));
    assert!(open["error"].is_string());
    let ok = s.call("open", json!({"range": ["HEAD~1..HEAD"]}));
    assert!(ok["result"]["document"].is_object());
}
