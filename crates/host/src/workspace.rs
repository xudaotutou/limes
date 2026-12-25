//! A workspace the model may destroy.
//!
//! Today `LIMES_WORKDIR` is a bind mount of a directory a person cares about, so `rm -rf` in
//! it is irreversible and a model that edits `deploy/*.yaml` changes the next deployment.
//! That is the one part of "irreversible actions" no approval prompt can fix (the harness
//! does not decide, by design), so it is answered by the environment instead: **copy the
//! tree in, let the session work on the copy, and return a diff.**
//!
//! The session sees an ordinary directory. Nothing in the guest or the prompt changes. The
//! person gets the original untouched plus a `workspace.diff` they can read, review and
//! apply — `--apply` is a person's flag, not something the model can reach.
//!
//! What a copy is: a recursive walk that copies regular files, recreates directories and
//! reproduces symlinks as symlinks (never dereferenced, so a link to `/etc` cannot be used to
//! pull host files into the copy). It skips build output and jj's `.jj/` metadata, but keeps a
//! `.git/`: inspecting history can be the task itself. Both metadata directories are ignored
//! by the diff. What it is not: a hardlink farm, a reflink clone or a filesystem snapshot —
//! those are cheaper but not portable, and this runs in a container.

use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path, PathBuf};

use anyhow::{Context, Result};

use crate::sessions;

/// Directories that are never worth copying into a throwaway workspace: they are large,
/// reproducible, and a session that needs one can regenerate it.
///
/// `.git` is deliberately **not** excluded by name alone — see [`SKIP_COPY_DIRS`]; a
/// repository that the task is about (git history inspection) would break. Instead the copy
/// keeps `.git` but a session that clones inside it is still contained, because the copy is
/// thrown away. Size is the reason this list exists, not secrecy.
const SKIP_DIRS: &[&str] = &[
    "target",
    "node_modules",
    ".mooncakes",
    "_build",
    "__pycache__",
];

/// Metadata that is never copied into a throwaway workspace.
///
/// `.jj/` is jj's working-copy metadata: it is large, records machine-local absolute paths,
/// and a copy would inherit state bound to the original path. A session that wants jj history
/// in the copy initialises its own repo there. `.git/` is **not** here on purpose (see
/// [`SKIP_DIRS`]): a task may be about git history, so a copy keeps it.
const SKIP_COPY_DIRS: &[&str] = &[".jj"];

/// Metadata the diff ignores on both sides.
///
/// A session that runs version control in the copy creates or updates object stores; none of
/// that belongs in the workspace diff a person reviews. `.jj/` is not copied in the first
/// place, and `.git/` is copied but excluded from the comparison, so a session's git commands
/// never show up as workspace changes.
const DIFF_SKIP_DIRS: &[&str] = &[".jj", ".git"];

/// True for a metadata directory [`copy_tree`] must not copy, at any depth.
fn is_skipped_copy_dir(name: &OsStr) -> bool {
    SKIP_COPY_DIRS.contains(&name.to_string_lossy().as_ref())
}

/// True for a metadata directory [`Ephemeral::diff`] must leave out, at any depth.
fn is_skipped_diff_dir(name: &OsStr) -> bool {
    DIFF_SKIP_DIRS.contains(&name.to_string_lossy().as_ref())
}

/// True for a relative path that lies inside a directory [`Ephemeral::diff`] ignores. Needed
/// because the copy holds `.git/` files that the post-run snapshot does not, and they must not
/// be reported as removed.
fn is_ignored_path(path: &Path) -> bool {
    path.components()
        .any(|component| matches!(component, Component::Normal(name) if is_skipped_diff_dir(name)))
}

/// A copy of a workspace, owned by one session.
#[derive(Debug)]
pub struct Ephemeral {
    /// Where the session actually works.
    pub workdir: PathBuf,
    /// The tree it was copied from.
    pub source: PathBuf,
    /// Where the diff is written when the session ends.
    pub diff_path: PathBuf,
    files: BTreeMap<PathBuf, u64>,
    bytes: u64,
}

/// A change between the source tree and the copy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    /// Path relative to the tree root.
    pub path: PathBuf,
    pub kind: ChangeKind,
}

///|
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChangeKind {
    Added,
    Removed,
    Modified,
}

impl ChangeKind {
    pub fn letter(self) -> char {
        match self {
            ChangeKind::Added => 'A',
            ChangeKind::Removed => 'D',
            ChangeKind::Modified => 'M',
        }
    }
}

/// The result of comparing the copy with the tree it came from.
#[derive(Debug, Default)]
pub struct Diff {
    pub changes: Vec<Change>,
    /// A unified diff for the text files that changed, empty when nothing did.
    pub patch: String,
}

impl Diff {
    pub fn is_empty(&self) -> bool {
        self.changes.is_empty()
    }

    pub fn counts(&self) -> (usize, usize, usize) {
        let mut added = 0;
        let mut removed = 0;
        let mut modified = 0;
        for c in &self.changes {
            match c.kind {
                ChangeKind::Added => added += 1,
                ChangeKind::Removed => removed += 1,
                ChangeKind::Modified => modified += 1,
            }
        }
        (added, removed, modified)
    }

    /// One human line per change, sorted by path, for the summary printed when a run ends.
    pub fn summary(&self) -> String {
        let mut out = String::new();
        for c in &self.changes {
            out.push_str(&format!("  {} {}\n", c.kind.letter(), c.path.display()));
        }
        out
    }
}

/// Copy `source` into a session-owned directory under the state home and return it.
///
/// The copy lives under `$LIMES_HOME/ephemeral/<session>/work`, next to the session record —
/// not inside the workspace being copied, so a session cannot delete its own diff.
pub fn prepare(session_id: &str, source: &Path) -> Result<Ephemeral> {
    let source = source
        .canonicalize()
        .with_context(|| format!("workspace: {} does not exist", source.display()))?;
    if !source.is_dir() {
        anyhow::bail!("workspace: {} is not a directory", source.display());
    }
    let base = sessions::home().join("ephemeral").join(session_id);
    let workdir = base.join("work");
    let diff_path = base.join("workspace.diff");
    if base.exists() {
        // A resumed session keeps its copy: the diff it produced so far is the record.
        let snapshot = snapshot(&workdir)?;
        let bytes = snapshot.values().sum();
        return Ok(Ephemeral {
            workdir,
            source,
            diff_path,
            files: snapshot,
            bytes,
        });
    }
    fs::create_dir_all(&workdir)
        .with_context(|| format!("workspace: cannot create {}", workdir.display()))?;

    let mut files = BTreeMap::new();
    let mut bytes = 0u64;
    copy_tree(&source, Path::new(""), &workdir, &mut files, &mut bytes)?;

    Ok(Ephemeral {
        workdir,
        source,
        diff_path,
        files,
        bytes,
    })
}

/// Copy `from` into `to`, recording every regular file it copied by relative path and size.
fn copy_tree(
    from: &Path,
    rel: &Path,
    to: &Path,
    files: &mut BTreeMap<PathBuf, u64>,
    bytes: &mut u64,
) -> Result<()> {
    let entries = fs::read_dir(from).with_context(|| format!("read {}", from.display()))?;
    for entry in entries {
        let entry = entry?;
        let name = entry.file_name();
        let src = entry.path();
        let dst = to.join(&name);
        let ty = entry.file_type()?;

        if ty.is_symlink() {
            // Reproduce the link, do not follow it: a link out of the tree would otherwise
            // copy the target's contents into the sandbox's copy.
            let target = fs::read_link(&src)?;
            let _ = fs::remove_file(&dst);
            std::os::unix::fs::symlink(&target, &dst)
                .with_context(|| format!("workspace: link {}", dst.display()))?;
            continue;
        }
        if ty.is_dir() {
            if is_skipped_copy_dir(&name) || SKIP_DIRS.contains(&name.to_string_lossy().as_ref()) {
                continue;
            }
            fs::create_dir_all(&dst)?;
            copy_tree(&src, &rel.join(&name), &dst, files, bytes)?;
            continue;
        }
        if ty.is_file() {
            // Only regular files are copied; a socket or fifo in a source tree is not
            // something a session needs and copying it would hang.
            fs::copy(&src, &dst).with_context(|| format!("workspace: copy {}", src.display()))?;
            let len = entry.metadata()?.len();
            files.insert(rel.join(&name), len);
            *bytes += len;
        }
    }
    Ok(())
}

/// Size and path of every regular file in a tree, keyed by relative path.
fn snapshot(root: &Path) -> Result<BTreeMap<PathBuf, u64>> {
    let mut out = BTreeMap::new();
    if !root.exists() {
        return Ok(out);
    }
    walk(root, Path::new(""), &mut out)?;
    Ok(out)
}

///|
fn walk(root: &Path, rel: &Path, out: &mut BTreeMap<PathBuf, u64>) -> Result<()> {
    for entry in fs::read_dir(root.join(rel))? {
        let entry = entry?;
        let name = entry.file_name();
        let child_rel = rel.join(&name);
        let ty = entry.file_type()?;
        if ty.is_symlink() {
            continue;
        }
        if ty.is_dir() {
            if is_skipped_diff_dir(&name) {
                continue;
            }
            walk(root, &child_rel, out)?;
        } else if ty.is_file() {
            out.insert(child_rel, entry.metadata()?.len());
        }
    }
    Ok(())
}

impl Ephemeral {
    /// How many files were copied and how many bytes they hold.
    pub fn size(&self) -> (usize, u64) {
        (self.files.len(), self.bytes)
    }

    /// Compare the copy with the source tree it came from.
    ///
    /// File identity is (size, content): a same-size edit is caught by comparing bytes, so a
    /// session that changes one digit does not slip through. Version-control metadata
    /// (`.jj`, `.git`) is left out of the comparison on both sides — see [`DIFF_SKIP_DIRS`].
    pub fn diff(&self) -> Result<Diff> {
        let after = snapshot(&self.workdir)?;
        let mut changes = Vec::new();
        let mut patch = String::new();

        for (path, size) in &after {
            let src = self.source.join(path);
            match fs::metadata(&src) {
                Ok(meta) if meta.is_file() => {
                    if meta.len() != *size || !same_bytes(&src, &self.workdir.join(path))? {
                        changes.push(Change {
                            path: path.clone(),
                            kind: ChangeKind::Modified,
                        });
                        push_patch(&mut patch, &src, &self.workdir.join(path), path)?;
                    }
                }
                _ => {
                    changes.push(Change {
                        path: path.clone(),
                        kind: ChangeKind::Added,
                    });
                    push_patch(&mut patch, &PathBuf::new(), &self.workdir.join(path), path)?;
                }
            }
        }
        for path in self.files.keys() {
            if is_ignored_path(path) {
                continue;
            }
            if !after.contains_key(path) {
                changes.push(Change {
                    path: path.clone(),
                    kind: ChangeKind::Removed,
                });
                push_delete_patch(&mut patch, &self.source.join(path), path)?;
            }
        }
        changes.sort_by(|a, b| a.path.cmp(&b.path));
        Ok(Diff { changes, patch })
    }

    /// Write the unified diff next to the session record, so a person can read it later even
    /// after the copy is gone.
    pub fn write_diff(&self, diff: &Diff) -> Result<()> {
        if let Some(parent) = self.diff_path.parent() {
            fs::create_dir_all(parent)?;
        }
        sessions::write_atomic(&self.diff_path, diff.patch.as_bytes())
    }

    /// Copy the changes back into the original tree.
    ///
    /// Only a person can ask for this (`limes run --apply`); the model has no path to it.
    /// Deletions are applied too, because a "disposable workspace" whose deletions are
    /// silently ignored would report a diff it did not apply.
    pub fn apply(&self, diff: &Diff) -> Result<()> {
        for change in &diff.changes {
            let src = self.workdir.join(&change.path);
            let dst = self.source.join(&change.path);
            match change.kind {
                ChangeKind::Added | ChangeKind::Modified => {
                    if let Some(parent) = dst.parent() {
                        fs::create_dir_all(parent)?;
                    }
                    fs::copy(&src, &dst)
                        .with_context(|| format!("workspace: apply {}", dst.display()))?;
                }
                ChangeKind::Removed => {
                    if dst.is_dir() {
                        fs::remove_dir_all(&dst)?;
                    } else if dst.exists() {
                        fs::remove_file(&dst)?;
                    }
                }
            }
        }
        Ok(())
    }

    /// Remove the copy. The diff survives (it is written before this).
    pub fn discard(&self) -> Result<()> {
        let base = self.workdir.parent().unwrap_or(&self.workdir);
        if base.exists() {
            fs::remove_dir_all(base)?;
        }
        Ok(())
    }
}

///|
fn same_bytes(a: &Path, b: &Path) -> Result<bool> {
    let a = fs::read(a)?;
    let b = fs::read(b)?;
    Ok(a == b)
}

/// The git mode string for a file (`100755` when any execute bit is set, else `100644`),
/// used by `new file mode` / `deleted file mode` lines so `git apply` accepts the patch.
fn git_file_mode(path: &Path) -> &'static str {
    match fs::metadata(path) {
        Ok(meta) if meta.permissions().mode() & 0o111 != 0 => "100755",
        _ => "100644",
    }
}

/// Start one file's patch with the standard git-style header so both a person and the
/// console's changed-file parser can identify the path from the first line.
fn push_diff_header(out: &mut String, rel: &Path) {
    out.push_str(&format!("diff --git a/{0} b/{0}\n", rel.display()));
}

/// Append a unified diff for an added or modified file to `out`.
///
/// Text is compared line by line with `similar`; a binary or non-UTF-8 file is reported as
/// "Binary files differ" rather than a megabyte of replacement. The `---`/`+++` header is
/// written once per file, followed by every hunk.
fn push_patch(out: &mut String, from: &Path, to: &Path, rel: &Path) -> Result<()> {
    let added = from.as_os_str().is_empty();
    let old_bytes = if added { Vec::new() } else { fs::read(from)? };
    let new_bytes = fs::read(to)?;
    push_diff_header(out, rel);
    if added {
        out.push_str(&format!("new file mode {}\n", git_file_mode(to)));
        out.push_str("--- /dev/null\n");
    } else {
        out.push_str(&format!("--- a/{}\n", rel.display()));
    }
    out.push_str(&format!("+++ b/{}\n", rel.display()));
    let old_text = String::from_utf8(old_bytes.clone());
    let new_text = String::from_utf8(new_bytes.clone());
    if old_bytes.contains(&0) || new_bytes.contains(&0) || old_text.is_err() || new_text.is_err() {
        out.push_str("Binary files differ\n");
        return Ok(());
    }
    let old = old_text.unwrap_or_default();
    let new = new_text.unwrap_or_default();
    let diff = similar::TextDiff::from_lines(&old, &new);
    for hunk in diff.unified_diff().context_radius(3).iter_hunks() {
        out.push_str(&format!("{}", hunk));
    }
    Ok(())
}

/// Append a unified diff for a removed file (`+++ /dev/null`), so a deletion is reviewable in
/// `workspace.diff` and in the console's patch export instead of being a summary count only.
fn push_delete_patch(out: &mut String, from: &Path, rel: &Path) -> Result<()> {
    let old_bytes = fs::read(from)?;
    push_diff_header(out, rel);
    out.push_str(&format!("deleted file mode {}\n", git_file_mode(from)));
    out.push_str(&format!("--- a/{}\n+++ /dev/null\n", rel.display()));
    let old_text = String::from_utf8(old_bytes.clone());
    if old_bytes.contains(&0) || old_text.is_err() {
        out.push_str("Binary files differ\n");
        return Ok(());
    }
    let old = old_text.unwrap_or_default();
    let empty = String::new();
    let diff = similar::TextDiff::from_lines(&old, &empty);
    for hunk in diff.unified_diff().context_radius(3).iter_hunks() {
        out.push_str(&format!("{}", hunk));
    }
    Ok(())
}

/// Reject paths that would escape the tree when joined: the copy never writes outside itself.
pub fn is_contained(rel: &Path) -> bool {
    rel.components()
        .all(|c| matches!(c, Component::Normal(_) | Component::CurDir))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("limes-ws-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        p
    }

    #[test]
    fn copies_a_tree_and_detects_an_edit() {
        let root = tmp("edit");
        let src = root.join("src");
        fs::create_dir_all(src.join("sub")).unwrap();
        fs::write(src.join("a.txt"), "one\n").unwrap();
        fs::write(src.join("sub/b.txt"), "two\n").unwrap();

        let ws = prepare("s1", &src).unwrap();
        assert_eq!(ws.size().0, 2);
        assert_eq!(ws.workdir.join("a.txt").is_file(), true);

        // Untouched: no changes.
        assert!(ws.diff().unwrap().is_empty());

        // A same-size edit must be caught (size alone would miss it).
        fs::write(ws.workdir.join("a.txt"), "ONE\n").unwrap();
        let d = ws.diff().unwrap();
        assert_eq!(d.changes.len(), 1);
        assert_eq!(d.changes[0].kind, ChangeKind::Modified);
        assert!(d.patch.contains("-one") && d.patch.contains("+ONE"));

        let _ = ws.discard();
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn detects_added_and_removed_files() {
        let root = tmp("addrm");
        let src = root.join("src");
        fs::create_dir_all(&src).unwrap();
        fs::write(src.join("gone.txt"), "x").unwrap();

        let ws = prepare("s2", &src).unwrap();
        fs::remove_file(ws.workdir.join("gone.txt")).unwrap();
        fs::write(ws.workdir.join("new.txt"), "y").unwrap();

        let d = ws.diff().unwrap();
        assert_eq!(d.counts(), (1, 1, 0));
        // The deletion is a real patch hunk, not just a summary count.
        assert!(d.patch.contains("diff --git a/gone.txt b/gone.txt"));
        assert!(d.patch.contains("--- a/gone.txt\n+++ /dev/null\n"));
        assert!(d.patch.contains("-x"));
        assert!(d.patch.contains("diff --git a/new.txt b/new.txt"));
        assert!(d
            .patch
            .contains("new file mode 100644\n--- /dev/null\n+++ b/new.txt\n"));
        assert!(d.patch.contains("+y"));
        assert!(d
            .patch
            .contains("deleted file mode 100644\n--- a/gone.txt\n+++ /dev/null\n"));

        // apply() makes the source match the copy: deletion included.
        ws.apply(&d).unwrap();
        assert!(!src.join("gone.txt").exists());
        assert_eq!(fs::read_to_string(src.join("new.txt")).unwrap(), "y");

        let _ = ws.discard();
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn multi_hunk_edit_has_one_file_header_and_deleted_binary_is_reported() {
        let root = tmp("multihunk");
        let src = root.join("src");
        fs::create_dir_all(&src).unwrap();
        let mut lines: Vec<String> = (1..=30).map(|n| format!("line {n}")).collect();
        fs::write(src.join("many.txt"), lines.join("\n") + "\n").unwrap();
        fs::write(src.join("blob.bin"), [0u8, 1, 2, 3]).unwrap();

        let ws = prepare(&format!("s7-{}", std::process::id()), &src).unwrap();
        lines[0] = "changed first".to_string();
        lines[29] = "changed last".to_string();
        fs::write(ws.workdir.join("many.txt"), lines.join("\n") + "\n").unwrap();
        fs::remove_file(ws.workdir.join("blob.bin")).unwrap();

        let d = ws.diff().unwrap();
        assert_eq!(
            d.patch.matches("diff --git a/many.txt b/many.txt").count(),
            1,
            "one git header per file"
        );
        assert_eq!(
            d.patch.matches("--- a/many.txt").count(),
            1,
            "one --- header per file, not one per hunk"
        );
        assert_eq!(
            d.patch.matches("@@ -").count(),
            2,
            "two hunks for two distant edits"
        );
        assert!(d.patch.contains("diff --git a/blob.bin b/blob.bin"));
        assert!(d
            .patch
            .contains("deleted file mode 100644\n--- a/blob.bin\n+++ /dev/null\n"));
        assert!(d.patch.contains("Binary files differ"));

        let _ = ws.discard();
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn symlinks_are_reproduced_not_followed() {
        let root = tmp("link");
        let src = root.join("src");
        fs::create_dir_all(&src).unwrap();
        std::os::unix::fs::symlink("/etc/hostname", src.join("link")).unwrap();

        let ws = prepare("s3", &src).unwrap();
        let meta = fs::symlink_metadata(ws.workdir.join("link")).unwrap();
        assert!(meta.file_type().is_symlink(), "a link stays a link");
        assert_eq!(
            fs::read_link(ws.workdir.join("link")).unwrap(),
            Path::new("/etc/hostname")
        );

        let _ = ws.discard();
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn build_directories_are_skipped() {
        let root = tmp("skip");
        let src = root.join("src");
        fs::create_dir_all(src.join("target")).unwrap();
        fs::create_dir_all(src.join("keep")).unwrap();
        fs::write(src.join("target/huge.bin"), vec![0u8; 1024]).unwrap();
        fs::write(src.join("keep/a.txt"), "a").unwrap();

        let ws = prepare("s4", &src).unwrap();
        assert!(ws.workdir.join("keep/a.txt").exists());
        assert!(!ws.workdir.join("target").exists(), "target/ is not copied");

        let _ = ws.discard();
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn jj_metadata_is_skipped_but_git_is_kept() {
        let root = tmp("vcs");
        let src = root.join("src");
        fs::create_dir_all(src.join(".jj/repo/store")).unwrap();
        fs::create_dir_all(src.join(".git/objects/ab")).unwrap();
        fs::create_dir_all(src.join("sub/.jj")).unwrap();
        fs::write(src.join("a.txt"), "one\n").unwrap();
        fs::write(src.join(".jj/repo/store/0001"), "object").unwrap();
        fs::write(src.join(".git/objects/ab/cdef"), "object").unwrap();
        fs::write(src.join("sub/.jj/locked"), "x").unwrap();

        // Copy-in skips jj's machine-local metadata at every depth, but keeps `.git`: the
        // task may be to inspect git history.
        let ws = prepare("s6", &src).unwrap();
        assert_eq!(ws.size().0, 2, "a.txt and the .git object are copied");
        assert!(!ws.workdir.join(".jj").exists(), ".jj/ is not copied");
        assert!(
            !ws.workdir.join("sub/.jj").exists(),
            "a nested .jj/ is not copied"
        );
        assert!(
            ws.workdir.join(".git/objects/ab/cdef").is_file(),
            ".git/ is copied"
        );

        // A session that runs jj (or git) in the copy writes metadata of its own; the diff
        // must report the real edit and nothing else.
        fs::create_dir_all(ws.workdir.join(".jj/repo")).unwrap();
        fs::write(ws.workdir.join(".jj/repo/op_store"), "new").unwrap();
        fs::write(ws.workdir.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
        fs::write(ws.workdir.join("a.txt"), "ONE\n").unwrap();

        let d = ws.diff().unwrap();
        assert_eq!(
            d.changes.len(),
            1,
            "only the real edit is diffed: {:?}",
            d.changes
        );
        assert_eq!(d.changes[0].path, PathBuf::from("a.txt"));
        assert_eq!(d.changes[0].kind, ChangeKind::Modified);
        assert!(d.patch.contains("-one") && d.patch.contains("+ONE"));
        assert!(
            !d.patch.contains(".jj") && !d.patch.contains(".git"),
            "{}",
            d.patch
        );

        let _ = ws.discard();
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn a_missing_source_is_an_error_naming_it() {
        let root = tmp("missing");
        let err = prepare("s5", &root.join("nope")).unwrap_err().to_string();
        assert!(err.contains("does not exist"), "{err}");
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn containment_rejects_parent_segments() {
        assert!(is_contained(Path::new("a/b.txt")));
        assert!(!is_contained(Path::new("../etc/passwd")));
        assert!(!is_contained(Path::new("/etc/passwd")));
    }
}
