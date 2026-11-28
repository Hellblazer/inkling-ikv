//! Guard: every command-buffer wait in src/ must go through `inkling::metal::CmdBufWait`.
//!
//! A bare `cb.waitUntilCompleted()` returns normally when Metal fails the buffer (GPU memory pressure is
//! status=Error, code 8), so the program carries on with stale or zero output buffers and exits 0 (bead guy8).
//! `wait_ok` / `wait_check` read the status after the wait and fail loudly.

use std::fs;
use std::path::{Path, PathBuf};

/// Files (relative to src/) allowed to contain a bare call, each with the reason. Empty: every site can be checked.
const ALLOWLIST: &[(&str, &str)] = &[];

fn rs_files(dir: &Path, out: &mut Vec<PathBuf>) {
    for e in fs::read_dir(dir).expect("read_dir") {
        let p = e.expect("entry").path();
        if p.is_dir() {
            rs_files(&p, out);
        } else if p.extension().is_some_and(|x| x == "rs") {
            out.push(p);
        }
    }
}

/// Offending `(line number, trimmed line)` pairs: a call to the bare wait on code, not on a `//` comment.
fn bare_waits(src: &str) -> Vec<(usize, String)> {
    let needle = ["wait", "UntilCompleted", "("].concat();
    src.lines()
        .enumerate()
        .filter(|(_, l)| {
            let code = l.split("//").next().unwrap_or("");
            code.contains(&needle)
        })
        .map(|(i, l)| (i + 1, l.trim().to_string()))
        .collect()
}

#[test]
fn no_bare_command_buffer_waits_in_src() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    rs_files(&root, &mut files);
    files.sort();
    assert!(files.len() >= 4, "scanned only {} files under {}: path wrong?", files.len(), root.display());

    let mut bad = Vec::new();
    for f in &files {
        let rel = f.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/");
        if ALLOWLIST.iter().any(|(p, _)| *p == rel) {
            continue;
        }
        let text = fs::read_to_string(f).expect("read");
        for (n, l) in bare_waits(&text) {
            bad.push(format!("src/{rel}:{n}: {l}"));
        }
    }
    assert!(
        bad.is_empty(),
        "bare command-buffer waits found; use inkling::metal::CmdBufWait::wait_ok / wait_check:\n{}",
        bad.join("\n")
    );
}

#[test]
fn detector_flags_a_bare_wait_and_ignores_comments_and_checked_waits() {
    let needle = ["wait", "UntilCompleted"].concat();
    let src = format!(
        "cb.commit();\ncb.{needle}();\n// cb.{needle}();\ncb.wait_ok();\nlet s = \"{needle}\";\n"
    );
    assert_eq!(bare_waits(&src), vec![(2, format!("cb.{needle}();"))]);
}
