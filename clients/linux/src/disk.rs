//! Linux directory handles anchor each traversal. The pairing marker, directory
//! inode and kernel mount information distinguish a mounted library from an
//! accessible empty directory left behind when its drive disappears.
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    ffi::CString,
    fs::{self, File, Metadata, OpenOptions},
    io::{self, Read, Seek, Write},
    os::{
        fd::AsRawFd,
        unix::{
            ffi::OsStrExt,
            fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
        },
    },
    path::{Component, Path, PathBuf},
    time::SystemTime,
};
use tempfile::NamedTempFile;
use uuid::Uuid;

const ROOT_HELP: &str = "Sync paused. Restore the original folder from Trash or remount its drive at the paired path, check read permissions, then choose Sync Now.";
const MARKER: &str = ".altus-pairing";
const STAGING: &str = ".altus-transfer-";

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Stamp {
    pub dev: u64,
    pub ino: u64,
    born: Option<SystemTime>,
    pub size: u64,
    time: (i64, i64),
    pub dir: bool,
}
impl Stamp {
    pub fn read_file(file: &File) -> Result<Self> {
        Ok(Self::new(&file.metadata()?))
    }
    fn new(m: &Metadata) -> Self {
        Self {
            dev: m.dev(),
            ino: m.ino(),
            born: m.created().ok(),
            size: m.len(),
            time: (m.mtime(), m.mtime_nsec()),
            dir: m.is_dir(),
        }
    }
    pub fn same_id(&self, other: &Self) -> bool {
        self.dev == other.dev
            && self.ino == other.ino
            && self.born == other.born
            && self.dir == other.dir
    }
}
pub type Scan = BTreeMap<String, Stamp>;
fn directory(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)
}
// Appending one validated component to a live directory descriptor avoids
// resolving the parent again through a path that may now be a symlink.
fn descriptor_path(handle: &File) -> PathBuf {
    PathBuf::from(format!("/proc/self/fd/{}", handle.as_raw_fd()))
}
fn regular(path: &Path) -> Result<File> {
    let handle = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    ensure!(
        handle.metadata()?.is_file(),
        "Only ordinary files can be transferred."
    );
    Ok(handle)
}
fn absolute_dir(path: &Path) -> Result<File> {
    ensure!(path.is_absolute(), "Choose an absolute folder path.");
    let mut handle = directory(Path::new("/"))?;
    for part in path.components() {
        match part {
            Component::RootDir => (),
            Component::Normal(name) => handle = directory(&descriptor_path(&handle).join(name))?,
            _ => bail!("Choose a direct folder path."),
        }
    }
    Ok(handle)
}
fn mount_id(handle: &File) -> Result<String> {
    let info = fs::read_to_string(format!("/proc/self/fdinfo/{}", handle.as_raw_fd()))?;
    Ok(info
        .lines()
        .find_map(|l| l.strip_prefix("mnt_id:"))
        .context("Linux mount identity unavailable.")?
        .trim()
        .into())
}
// Mount IDs are ephemeral across reboots. Persist the mount root, device
// numbers, filesystem type and source alongside the directory identity.
fn filesystem(handle: &File) -> Result<String> {
    let id = mount_id(handle)?;
    for line in fs::read_to_string("/proc/self/mountinfo")?.lines() {
        let Some((mountpoint, fs)) = line.split_once(" - ") else {
            continue;
        };
        let fields: Vec<_> = mountpoint.split_whitespace().collect();
        if fields.first() == Some(&id.as_str()) && fields.len() >= 4 {
            let mut parts = fs.split_whitespace();
            return Ok(format!(
                "{} {} {} {}",
                fields[2],
                fields[3],
                parts.next().unwrap_or(""),
                parts.next().unwrap_or("")
            ));
        }
    }
    bail!("The paired filesystem is no longer mounted.")
}
pub fn validate(path: &str) -> Result<()> {
    for part in path.split('/') {
        ensure!(
            !part.is_empty()
                && part != "."
                && !part.contains("..")
                && !part.contains('\\')
                && part.trim() == part
                && !part.chars().any(char::is_control)
                && part != MARKER
                && !part.starts_with(STAGING),
            "Unsupported sync name: {path:?}"
        );
    }
    Ok(())
}

// Finder stores custom folder artwork in a regular file named "Icon" followed
// by a carriage return. A plain "Icon" is an ordinary user file.
pub fn included(path: &str, regular_file: bool) -> Result<bool> {
    if regular_file && path.rsplit('/').next() == Some("Icon\r") {
        if let Some((parent, _)) = path.rsplit_once('/') {
            validate(parent)?;
        }
        return Ok(false);
    }
    validate(path)?;
    Ok(true)
}
fn trash(path: &Path) -> bool {
    path.components().any(|c| {
        c.as_os_str() == "Trash"
            || c.as_os_str() == ".Trash"
            || c.as_os_str().as_bytes().starts_with(b".Trash-")
    })
}
#[derive(Clone, Serialize, Deserialize, Debug)]
pub struct Root {
    pub path: PathBuf,
    identity: Stamp,
    filesystem: String,
    marker: String,
}
impl Root {
    pub fn empty(path: &Path, state: &Path) -> Result<()> {
        let f =
            absolute_dir(path).context("Choose an accessible folder without symbolic links.")?;
        let local = fs::canonicalize(path)?;
        let state = fs::canonicalize(state)?;
        ensure!(
            !trash(&local) && !state.starts_with(&local) && !local.starts_with(&state),
            "Choose a sync folder outside Trash and Altus application data."
        );
        ensure!(
            fs::read_dir(descriptor_path(&f))?.next().is_none(),
            "Choose an empty folder for the initial download."
        );
        Ok(())
    }
    pub fn pair(path: &Path, state: &Path) -> Result<Self> {
        Self::empty(path, state)?;
        let f = absolute_dir(path)?;
        let root = Self {
            path: path.into(),
            identity: Stamp::new(&f.metadata()?),
            filesystem: filesystem(&f)?,
            marker: Uuid::new_v4().to_string(),
        };
        let mut marker = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(descriptor_path(&f).join(MARKER))?;
        marker.write_all(root.marker.as_bytes())?;
        marker.sync_all()?;
        f.sync_all()?;
        root.open()?;
        // The server can distinguish two names that differ only by case.
        // Decline a case-folding root before either name becomes a baseline.
        if fs::symlink_metadata(descriptor_path(&f).join(MARKER.to_uppercase())).is_ok() {
            root.unmark()?;
            bail!("Choose a case-sensitive filesystem for this sync folder.");
        }
        let visible = root.scan();
        if !visible.as_ref().is_ok_and(|entries| entries.is_empty()) {
            root.unmark()?;
            visible?;
            bail!("The folder changed during pairing. Choose an empty folder.");
        }
        Ok(root)
    }
    fn open(&self) -> Result<File> {
        (|| {
            let f = absolute_dir(&self.path)?;
            ensure!(
                !trash(&self.path)
                    && self.identity.same_id(&Stamp::new(&f.metadata()?))
                    && filesystem(&f)? == self.filesystem,
                "Directory or filesystem identity changed."
            );
            let mut text = String::new();
            regular(&descriptor_path(&f).join(MARKER))?
                .take(128)
                .read_to_string(&mut text)?;
            ensure!(text == self.marker, "The folder pairing marker changed.");
            Ok(f)
        })()
        .context(ROOT_HELP)
    }
    pub fn unmark(&self) -> Result<()> {
        fs::remove_file(descriptor_path(&self.open()?).join(MARKER))?;
        Ok(())
    }
    pub fn check(&self) -> Result<()> {
        self.open().map(drop)
    }
    pub fn scan(&self) -> Result<Scan> {
        self.scan_checked(|| Ok(()))
    }
    pub fn scan_checked(&self, after: impl FnOnce() -> Result<()>) -> Result<Scan> {
        let f = self.open()?;
        let mut disk = Scan::new();
        walk(&f, "", &mount_id(&f)?, &mut disk)
            .context("Sync paused. Check folder permissions and remove unsupported links or nested mounts, then choose Sync Now.")?;
        after()?;
        self.check()?;
        Ok(disk)
    }
    pub fn entry(&self, path: &str) -> Result<Entry> {
        validate(path)?;
        let mut dir = self.open()?;
        let expected_mount = mount_id(&dir)?;
        let mut parts = path.split('/').peekable();
        while let Some(name) = parts.next() {
            if parts.peek().is_none() {
                return Ok(Entry {
                    path: descriptor_path(&dir).join(name),
                    dir,
                });
            }
            dir = directory(&descriptor_path(&dir).join(name))?;
            ensure!(
                mount_id(&dir)? == expected_mount,
                "Nested mounts require a separate sync folder."
            );
        }
        bail!("Missing filename.")
    }
    pub fn stamp(&self, path: &str) -> Result<Option<Stamp>> {
        match self.entry(path).and_then(|p| p.stamp()) {
            Err(e) if missing(&e) => Ok(None),
            result => result,
        }
    }
}
fn missing(e: &anyhow::Error) -> bool {
    e.downcast_ref::<io::Error>()
        .is_some_and(|v| v.kind() == io::ErrorKind::NotFound)
}
fn walk(dir: &File, prefix: &str, expected_mount: &str, disk: &mut Scan) -> Result<()> {
    let start = Stamp::new(&dir.metadata()?);
    for entry in fs::read_dir(descriptor_path(dir))? {
        let entry = entry?;
        let name = entry
            .file_name()
            .into_string()
            .map_err(|_| anyhow::anyhow!("A filename is not valid UTF-8."))?;
        if (prefix.is_empty() && name == MARKER) || name.starts_with(STAGING) {
            continue;
        }
        let path = if prefix.is_empty() {
            name
        } else {
            format!("{prefix}/{name}")
        };
        let meta = fs::symlink_metadata(entry.path())?;
        if !included(&path, meta.is_file())? {
            continue;
        }
        ensure!(
            meta.is_file() || meta.is_dir(),
            "Unsupported link or special file at {path}"
        );
        let stamp = Stamp::new(&meta);
        if meta.is_dir() {
            let child = directory(&entry.path())?;
            ensure!(
                mount_id(&child)? == expected_mount
                    && stamp.same_id(&Stamp::new(&child.metadata()?)),
                "Directory or mount changed at {path}"
            );
            walk(&child, &path, expected_mount, disk)?;
        } else {
            let file = regular(&entry.path())?;
            ensure!(
                stamp == Stamp::new(&file.metadata()?) && mount_id(&file)? == expected_mount,
                "File or mount changed at {path}"
            );
        }
        disk.insert(path, stamp);
    }
    ensure!(
        Stamp::new(&dir.metadata()?) == start,
        "A directory changed during the scan. Retrying."
    );
    Ok(())
}
pub struct Entry {
    pub path: PathBuf,
    dir: File,
}
impl Entry {
    pub fn create_directory(&self) -> Result<()> {
        Ok(fs::create_dir(&self.path)?)
    }

    pub fn remove_empty_directory(&self, _expected: &Stamp) -> Result<bool> {
        if fs::read_dir(&self.path)?.next().is_some() {
            return Ok(false);
        }
        fs::remove_dir(&self.path)?;
        Ok(true)
    }

    pub fn rename_to(&self, target: &Self, _expected: &Stamp) -> Result<()> {
        Ok(rename_new(&self.path, &target.path)?)
    }

    pub fn persist(&self, temp: NamedTempFile) -> Result<()> {
        temp.persist_noclobber(&self.path)?;
        Ok(())
    }

    pub fn stamp(&self) -> Result<Option<Stamp>> {
        match fs::symlink_metadata(&self.path) {
            Ok(m) => {
                ensure!(
                    m.is_file() || m.is_dir(),
                    "A symbolic link or special file blocks sync."
                );
                Ok(Some(Stamp::new(&m)))
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.into()),
        }
    }
    pub fn ready(&self) -> Result<NamedTempFile> {
        Ok(tempfile::Builder::new()
            .prefix(STAGING)
            .tempfile_in(descriptor_path(&self.dir))?)
    }
    pub fn snapshot(&self, expected: &Stamp) -> Result<File> {
        let mut src = regular(&self.path)?;
        let mut tmp = tempfile::tempfile()?;
        ensure!(
            Stamp::new(&src.metadata()?) == *expected,
            "File changed. Retrying."
        );
        io::copy(&mut src, &mut tmp)?;
        ensure!(
            Stamp::new(&src.metadata()?) == *expected && self.stamp()?.as_ref() == Some(expected),
            "File changed while preparing upload."
        );
        tmp.rewind()?;
        Ok(tmp)
    }
    pub fn identical(&self, file: &mut File) -> Result<bool> {
        let mut src = regular(&self.path)?;
        if src.metadata()?.len() != file.metadata()?.len() {
            return Ok(false);
        }
        file.rewind()?;
        let mut a = [0; 65536];
        let mut b = [0; 65536];
        loop {
            let n = src.read(&mut a)?;
            if n == 0 {
                return Ok(true);
            }
            file.read_exact(&mut b[..n])?;
            if a[..n] != b[..n] {
                return Ok(false);
            }
        }
    }
}
fn rename_with(from: &Path, to: &Path, flags: u32) -> io::Result<()> {
    let a = CString::new(from.as_os_str().as_bytes())?;
    let b = CString::new(to.as_os_str().as_bytes())?;
    // Both arguments are live, nul-terminated path buffers. Never replace a racing destination.
    if unsafe {
        libc::renameat2(
            libc::AT_FDCWD,
            a.as_ptr(),
            libc::AT_FDCWD,
            b.as_ptr(),
            flags,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}
pub fn rename_new(from: &Path, to: &Path) -> io::Result<()> {
    rename_with(from, to, libc::RENAME_NOREPLACE)
}
fn exchange(from: &Path, to: &Path) -> io::Result<()> {
    rename_with(from, to, libc::RENAME_EXCHANGE)
}
impl Entry {
    // A cloud content update keeps the existing local read/write/execute bits.
    // New files inherit the private staging mode and the desktop user's ownership.
    fn preserve_permissions(&self, prepared: &File) -> Result<()> {
        let mode = regular(&self.path)?.metadata()?.permissions().mode() & 0o777;
        prepared.set_permissions(fs::Permissions::from_mode(mode))?;
        Ok(())
    }

    pub fn sync_parent(&self) -> Result<()> {
        self.dir.sync_all()?;
        Ok(())
    }
}
pub fn replace(
    temp: NamedTempFile,
    expected: &Stamp,
    entry: &Entry,
    recovery: &Path,
    conflict: bool,
) -> Result<()> {
    // Exchange atomically so a racing editor's version can still be recovered.
    entry.preserve_permissions(temp.as_file())?;
    exchange(temp.path(), &entry.path)?;
    save_displaced(temp, expected, entry, recovery, conflict)
}

fn save_displaced(
    temp: NamedTempFile,
    expected: &Stamp,
    original: &Entry,
    recovery: &Path,
    conflict: bool,
) -> Result<()> {
    // Take ownership before inspecting the displaced inode. A recovery error
    // must leave the original bytes on disk, even when the transfer object drops.
    let (_, path) = temp.keep()?;
    let displaced = Entry {
        path,
        dir: original.dir.try_clone()?,
    };
    if displaced.stamp()?.as_ref() == Some(expected) {
        fs::remove_file(&displaced.path)?;
    } else {
        preserve_as(
            &displaced,
            original.path.file_name().unwrap(),
            recovery,
            conflict,
        )?;
    }
    Ok(())
}
pub fn preserve(entry: &Entry, recovery: &Path, conflict: bool) -> Result<()> {
    preserve_as(entry, entry.path.file_name().unwrap(), recovery, conflict)
}
fn preserve_as(
    entry: &Entry,
    filename: &std::ffi::OsStr,
    recovery: &Path,
    conflict: bool,
) -> Result<()> {
    let name = filename.to_string_lossy();
    let tag = &Uuid::new_v4().simple().to_string()[..10];
    let stem = Path::new(name.as_ref())
        .file_stem()
        .unwrap_or_default()
        .to_string_lossy();
    let ext = Path::new(name.as_ref())
        .extension()
        .map(|x| format!(".{}", x.to_string_lossy()))
        .unwrap_or_default();
    let folder = if conflict {
        entry.path.parent().unwrap()
    } else {
        recovery
    };
    let label = if conflict { "conflict" } else { "recovered" };
    // Leave space for the recovery label even for a 255-byte source name.
    let extension = if ext.len() <= 32 { ext.as_str() } else { "" };
    let suffix = format!(" ({label} {tag}){extension}");
    let stem_end = stem.floor_char_boundary(stem.len().min(255 - suffix.len()));
    let dest = folder.join(format!("{}{suffix}", &stem[..stem_end]));
    match rename_new(&entry.path, &dest) {
        Ok(()) => Ok(()),
        Err(error) if error.raw_os_error() == Some(libc::EXDEV) => {
            recover_across_filesystems(entry, &dest)
        }
        Err(e) => Err(e.into()),
    }
}
// rename cannot cross devices. Install each recovery file durably before
// removing its source. A partial failure leaves all remaining entries in place.
fn recover_across_filesystems(entry: &Entry, destination: &Path) -> Result<()> {
    let stamp = entry.stamp()?.context("Recovery source disappeared.")?;
    if stamp.dir {
        let source = directory(&entry.path)?;
        ensure!(
            Stamp::read_file(&source)?.same_id(&stamp),
            "Recovery folder changed."
        );
        fs::create_dir(destination)?;
        for child in fs::read_dir(descriptor_path(&source))? {
            let child = child?;
            let child_entry = Entry {
                path: child.path(),
                dir: source.try_clone()?,
            };
            recover_across_filesystems(&child_entry, &destination.join(child.file_name()))?;
        }
        File::open(destination)?.sync_all()?;
        ensure!(
            entry.stamp()?.is_some_and(|s| s.same_id(&stamp)),
            "Recovery folder moved."
        );
        fs::remove_dir(&entry.path)?;
    } else {
        let folder = destination
            .parent()
            .context("Missing recovery directory.")?;
        let mut prepared = NamedTempFile::new_in(folder)?;
        let mut source = regular(&entry.path)?;
        ensure!(
            Stamp::read_file(&source)? == stamp,
            "Recovery file changed."
        );
        io::copy(&mut source, &mut prepared)?;
        prepared.as_file().sync_all()?;
        ensure!(
            Stamp::read_file(&source)? == stamp,
            "Local file changed during recovery."
        );
        prepared.persist_noclobber(destination)?;
        File::open(folder)?.sync_all()?;

        // Capture the name atomically before unlinking. If an editor installed
        // a newer inode during the copy, put it back for the next reconciliation.
        let captured_path =
            descriptor_path(&entry.dir).join(format!("Recovered {}", Uuid::new_v4()));
        rename_new(&entry.path, &captured_path)?;
        if Stamp::new(&fs::symlink_metadata(&captured_path)?) == stamp {
            fs::remove_file(captured_path)?;
        } else {
            rename_new(&captured_path, &entry.path)?;
            bail!("A new local edit arrived during recovery. Retrying.");
        }
    }
    Ok(())
}
pub fn private_dir(path: &Path) -> Result<()> {
    fs::create_dir_all(path)?;
    ensure!(
        fs::symlink_metadata(path)?.is_dir(),
        "Altus application data must be a directory without a symbolic link."
    );
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    Ok(())
}
