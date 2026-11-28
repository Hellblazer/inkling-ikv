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

/// The identifier of the bare wait, assembled so this file never contains it as one token.
fn needle() -> String {
    ["wait", "UntilCompleted"].concat()
}

/// `line` with a trailing `//` comment removed. A `//` inside a string or char literal is not a comment (`"http://x"`).
/// State is per line, so a misparse cannot hide a later line.
fn strip_line_comment(line: &str) -> &str {
    let b = line.as_bytes();
    let (mut i, mut in_str) = (0, false);
    while i < b.len() {
        match b[i] {
            b'\\' if in_str => i += 1,
            b'"' => in_str = !in_str,
            b'\'' if !in_str => {
                // char literal ('"', '\\n', 'x'); anything else is a lifetime
                if b.get(i + 1) == Some(&b'\\') {
                    if let Some(end) = line[i + 2..].find('\'') {
                        i += 2 + end;
                    }
                } else if b.get(i + 2) == Some(&b'\'') {
                    i += 2;
                }
            }
            b'/' if !in_str && b.get(i + 1) == Some(&b'/') => return &line[..i],
            _ => {}
        }
        i += 1;
    }
    line
}

/// Offending `(line number, trimmed line)` pairs: any mention of the bare wait identifier on code, as erisinky's own guard
/// does (src/metal.rs). Not just `name(`: `name ()`, a path (`MTLCommandBuffer::name`), `msg_send![cb, name]` and a name
/// whose `()` is on the next line all bypass `wait_ok`. Real `//` comments are ignored.
fn bare_waits(src: &str) -> Vec<(usize, String)> {
    let needle = needle();
    src.lines()
        .enumerate()
        .filter(|(_, l)| strip_line_comment(l).contains(&needle))
        .map(|(i, l)| (i + 1, l.trim().to_string()))
        .collect()
}

/// `(file relative to src/, exact trimmed line)` of the only mentions that are not calls: string literals that grade an
/// answer text in task_bench. Exempted by line content, not by file, so a call added to task_bench.rs is still caught.
const EXEMPT_LINES: &[(&str, &str)] = &[
    ("task_bench.rs", "CheckRule::Sub(&[\"waitUntilCompleted\", \"wait\", \"p2 + 1\"]),"),
    (
        "task_bench.rs",
        "assert!(grade_answer(\"Holds a sampled token not yet fed through the model so the next prefill prepends pending.take(); on stop, cb2 calls waitUntilCompleted, sets n_past = p2 + 1 and pending = None.\", SUITE_A_TASKS[12].rules).0);",
    ),
];

#[test]
fn no_bare_command_buffer_waits_in_src() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    rs_files(&root, &mut files);
    files.sort();
    assert!(files.len() >= 4, "scanned only {} files under {}: path wrong?", files.len(), root.display());

    let mut bad = Vec::new();
    let mut exempted = vec![0usize; EXEMPT_LINES.len()];
    for f in &files {
        let rel = f.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/");
        if ALLOWLIST.iter().any(|(p, _)| *p == rel) {
            continue;
        }
        let text = fs::read_to_string(f).expect("read");
        for (n, l) in bare_waits(&text) {
            if let Some(k) = EXEMPT_LINES.iter().position(|(p, x)| *p == rel && *x == l) {
                exempted[k] += 1;
                continue;
            }
            bad.push(format!("src/{rel}:{n}: {l}"));
        }
    }
    // non-vacuity: an exemption that no longer matches is stale and must be removed
    for (k, (p, x)) in EXEMPT_LINES.iter().enumerate() {
        assert!(exempted[k] > 0, "stale exemption, no longer in src/{p}: {x}");
    }
    assert!(
        bad.is_empty(),
        "bare command-buffer waits found; use inkling::metal::CmdBufWait::wait_ok / wait_check:\n{}",
        bad.join("\n")
    );
}

#[test]
fn detector_flags_every_spelling_of_a_bare_wait() {
    let n = needle();
    let cases = [
        format!("cb.{n}();"),
        format!("cb.{n} ();"),
        format!("cb\n    .{n}\n    ();"),
        format!("cbs.iter().for_each(MTLCommandBuffer::{n})"),
        format!("msg_send![&*cb, {n}]"),
        format!("let u = \"http://x\"; cb.{n}();"),
        format!("let c = '\"'; cb.{n}(); // trailing"),
    ];
    for src in &cases {
        assert!(!bare_waits(src).is_empty(), "not flagged: {src:?}");
    }
    // the position and trimmed text are reported
    assert_eq!(bare_waits(&format!("cb.commit();\n  cb.{n}();\n")), vec![(2, format!("cb.{n}();"))]);
}

#[test]
fn detector_ignores_comments_and_checked_waits() {
    let n = needle();
    let cases = [
        format!("// cb.{n}();"),
        format!("    /// docs mention {n}"),
        format!("cb.wait_ok(); // {n}"),
        format!("let s = \"// x\"; cb.wait_ok(); // {n}"),
        "cb.wait_check()?;".to_string(),
        "log.check_ok();".to_string(),
    ];
    for src in &cases {
        assert!(bare_waits(src).is_empty(), "wrongly flagged: {src:?}");
    }
}
