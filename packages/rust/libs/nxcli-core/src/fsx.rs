//! Filesystem helpers: private temp directories (mirroring `mktemp -d` plus
//! the shell tools' `trap 'rm -rf ...' EXIT` cleanup) and explicit file modes.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// A directory under `$TMPDIR` (or `/tmp`) created with mode `0700` and
/// removed when the guard drops, like the shell tools' `mktemp -d` plus
/// `trap 'rm -rf "$TMP_DIR"' EXIT`.
pub struct TempDir {
    path: PathBuf,
}

impl TempDir {
    pub fn new(template: &str) -> io::Result<Self> {
        let path = std::env::temp_dir().join(format!("{template}.XXXXXX"));
        let mut buf =
            std::ffi::CString::new(path.into_os_string().into_vec())?.into_bytes_with_nul();
        // SAFETY: writable NUL-terminated buffer ending in six Xs.
        if unsafe { libc::mkdtemp(buf.as_mut_ptr().cast()) }.is_null() {
            return Err(io::Error::last_os_error());
        }
        buf.pop();
        Ok(Self {
            path: std::ffi::OsString::from_vec(buf).into(),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn join(&self, name: impl AsRef<std::path::Path>) -> PathBuf {
        self.path.join(name)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

pub fn set_mode(path: &Path, mode: u32) -> io::Result<()> {
    File::options()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?
        .set_permissions(fs::Permissions::from_mode(mode))
}

pub fn output(path: &Path, mode: u32) -> io::Result<File> {
    let file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(mode)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    file.set_permissions(fs::Permissions::from_mode(mode))?;
    Ok(file)
}

pub fn write_file(path: &Path, contents: &[u8], mode: u32) -> io::Result<()> {
    output(path, mode)?.write_all(contents)
}

pub fn copy_file(from: &Path, to: &Path, mode: u32) -> io::Result<()> {
    io::copy(&mut File::open(from)?, &mut output(to, mode)?)?;
    Ok(())
}

/// Sorted names of the subdirectories of `dir`, mirroring the shell glob
/// `dir/*` restricted to `[ -d ]` entries.
pub fn subdirectory_names(dir: &Path) -> io::Result<Vec<String>> {
    let mut names = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            names.push(entry.file_name().to_string_lossy().into_owned());
        }
    }
    names.sort();
    Ok(names)
}

/// `true` when `dir` is a directory.
pub fn is_directory(dir: &Path) -> bool {
    dir.is_dir()
}
