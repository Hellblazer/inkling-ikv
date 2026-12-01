// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Hal Hildebrand

//! clippy's `disallowed_methods` (clippy.toml) sees method calls, not macros, so a raw Objective-C send of the bare wait,
//! `msg_send![cb, waitUntilCompleted]`, would get past it. No code here needs `msg_send`; this keeps it that way.

use std::fs;
use std::path::{Path, PathBuf};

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

#[test]
fn src_has_no_raw_msg_send() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    rs_files(&root, &mut files);
    assert!(files.len() >= 4, "scanned only {} files under {}", files.len(), root.display());
    let needle = ["msg", "_send"].concat();
    let bad: Vec<String> = files
        .iter()
        .filter(|f| fs::read_to_string(f).expect("read").contains(&needle))
        .map(|f| f.display().to_string())
        .collect();
    assert!(bad.is_empty(), "raw Objective-C sends bypass the disallowed-methods lint: {bad:?}");
}
