//! Windows holds non-delete-sharing handles on each ancestor while operating
//! on a path. Reparse points and aliases are checked before anything is read
//! or moved, and a scan must finish before it can authorize cloud deletions.
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use std::{
    cmp::Ordering,
    collections::BTreeMap,
    ffi::{OsStr, OsString},
    fs::{self, File, OpenOptions},
    io::{self, Read, Seek, Write},
    mem::{offset_of, size_of, zeroed},
    os::windows::{
        ffi::{OsStrExt, OsStringExt},
        fs::{MetadataExt, OpenOptionsExt},
        io::AsRawHandle,
    },
    path::{Component, Path, PathBuf, Prefix},
    sync::Arc,
};
use tempfile::NamedTempFile;
use uuid::Uuid;
use windows_sys::Win32::{
    Foundation::{ERROR_DIR_NOT_EMPTY, ERROR_NOT_SAME_DEVICE, GENERIC_READ},
    Globalization::CompareStringOrdinal,
    Storage::FileSystem::{
        DELETE, FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_REPARSE_POINT, FILE_DISPOSITION_INFO,
        FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_ID_INFO, FILE_RENAME_INFO,
        FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, FileDispositionInfo, FileIdInfo,
        FileRenameInfo, GetDriveTypeW, GetFileInformationByHandleEx, GetFinalPathNameByHandleW,
        GetVolumeInformationW, SetFileInformationByHandle,
    },
};

const MARKER: &str = ".altus-pairing";
const STAGING: &str = ".altus-transfer-";
const ROOT_HELP: &str = "Sync paused. Reconnect the original sync folder and check that it is readable, then choose Sync now.";

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Stamp {
    volume: u64,
    id: [u8; 16],
    created: u64,
    modified: u64,
    pub size: u64,
    pub dir: bool,
}

impl Stamp {
    pub fn read_file(file: &File) -> Result<Self> {
        let metadata = file.metadata()?;
        let mut identity: FILE_ID_INFO = unsafe { zeroed() };
        checked(unsafe {
            GetFileInformationByHandleEx(
                file.as_raw_handle(),
                FileIdInfo,
                (&mut identity as *mut FILE_ID_INFO).cast(),
                size_of::<FILE_ID_INFO>() as u32,
            )
        })?;
        Ok(Self {
            volume: identity.VolumeSerialNumber,
            id: identity.FileId.Identifier,
            created: metadata.creation_time(),
            modified: metadata.last_write_time(),
            size: metadata.file_size(),
            dir: metadata.is_dir(),
        })
    }

    pub fn same_id(&self, other: &Self) -> bool {
        self.volume == other.volume
            && self.id == other.id
            && self.created == other.created
            && self.dir == other.dir
    }
}

pub type Scan = BTreeMap<String, Stamp>;

fn checked(success: i32) -> io::Result<()> {
    if success == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn wide(value: &OsStr) -> Vec<u16> {
    value.encode_wide().chain(Some(0)).collect()
}

fn compare(a: &[u16], b: &[u16]) -> Ordering {
    let order =
        unsafe { CompareStringOrdinal(a.as_ptr(), a.len() as i32, b.as_ptr(), b.len() as i32, 1) };
    match order {
        1 => Ordering::Less,
        2 => Ordering::Equal,
        3 => Ordering::Greater,
        _ => a.cmp(b),
    }
}

pub struct CasePaths<'a>(Vec<(Vec<u16>, &'a str)>);

impl<'a> CasePaths<'a> {
    pub fn new(paths: impl Iterator<Item = &'a str>) -> Result<Self> {
        let mut entries: Vec<_> = paths
            .map(|path| (path.encode_utf16().collect::<Vec<_>>(), path))
            .collect();
        entries.sort_unstable_by(|a, b| compare(&a.0, &b.0));
        for pair in entries.windows(2) {
            let [(a, name), (b, other)] = pair else {
                unreachable!()
            };
            ensure!(
                !compare(a, b).is_eq(),
                "Sync paused. Rename {name:?} or {other:?}; their names collide on Windows."
            );
        }
        Ok(Self(entries))
    }

    pub fn find(&self, path: &str) -> Option<&'a str> {
        let key: Vec<_> = path.encode_utf16().collect();
        let index = self
            .0
            .binary_search_by(|(path, _)| compare(path, &key))
            .ok()?;
        Some(self.0[index].1)
    }
}

fn valid_component(part: &str) -> bool {
    let base = part
        .split('.')
        .next()
        .unwrap_or_default()
        .trim_end()
        .to_ascii_uppercase();
    let device = matches!(
        base.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || base
        .strip_prefix("COM")
        .or_else(|| base.strip_prefix("LPT"))
        .is_some_and(|s| {
            matches!(
                s,
                "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
            )
        });
    !device
        && !part.is_empty()
        && !part.ends_with(['.', ' '])
        && part.encode_utf16().count() <= 255
        && !part
            .chars()
            .any(|c| c.is_control() || "<>:\"/\\|?*".contains(c))
}

pub fn validate(path: &str) -> Result<()> {
    for part in path.split('/') {
        ensure!(
            valid_component(part)
                && !part.contains("..")
                && part.trim() == part
                && !part.eq_ignore_ascii_case(MARKER)
                && !part.to_ascii_lowercase().starts_with(STAGING),
            "Sync paused. Windows cannot use the name {path:?}."
        );
    }
    Ok(())
}

// Filled by Finder for custom folder icons. The server can legitimately hold
// this exact filename even when the local filesystem cannot represent it.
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

fn open(path: &Path, access: u32, share: u32) -> Result<File> {
    let file = OpenOptions::new()
        .access_mode(access)
        .share_mode(share)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
        .open(path)?;
    ensure!(
        file.metadata()?.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0,
        "Sync paused. Remove the link, junction, or cloud placeholder at {}.",
        path.display()
    );
    Ok(file)
}

fn final_path(file: &File) -> Result<PathBuf> {
    let size =
        unsafe { GetFinalPathNameByHandleW(file.as_raw_handle(), std::ptr::null_mut(), 0, 0) };
    ensure!(size != 0, "{}", io::Error::last_os_error());
    let mut buffer = vec![0; size as usize];
    let length =
        unsafe { GetFinalPathNameByHandleW(file.as_raw_handle(), buffer.as_mut_ptr(), size, 0) };
    ensure!(
        length != 0 && length < size,
        "The Windows path changed while opening it."
    );
    Ok(OsString::from_wide(&buffer[..length as usize]).into())
}

fn exact_name(file: &File, requested: &Path) -> Result<bool> {
    let actual = final_path(file)?;
    if actual.file_name() == requested.file_name() {
        return Ok(true);
    }
    let actual: Vec<_> = actual
        .file_name()
        .context("Missing filename.")?
        .encode_wide()
        .collect();
    let requested: Vec<_> = requested
        .file_name()
        .context("Missing filename.")?
        .encode_wide()
        .collect();
    ensure!(
        compare(&actual, &requested).is_eq(),
        "A Windows short-name alias blocks sync."
    );
    Ok(false)
}

struct Directory {
    path: PathBuf,
    file: File,
    _parent: Option<Arc<Directory>>,
}

impl Directory {
    fn open(path: &Path, parent: Option<Arc<Self>>, exact: bool) -> Result<Arc<Self>> {
        let file = open(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE)?;
        ensure!(
            file.metadata()?.is_dir(),
            "Expected a directory at {}.",
            path.display()
        );
        if exact && !exact_name(&file, path)? {
            return Err(io::Error::from(io::ErrorKind::NotFound).into());
        }
        Ok(Arc::new(Self {
            path: final_path(&file)?,
            file,
            _parent: parent,
        }))
    }

    fn child(self: &Arc<Self>, name: &OsStr) -> Result<Arc<Self>> {
        Self::open(&self.path.join(name), Some(self.clone()), true)
    }
}

fn absolute_dir(path: &Path) -> Result<Arc<Directory>> {
    let mut parts = path.components();
    let first = parts.next().context("Choose a local drive folder.")?;
    ensure!(
        matches!(first, Component::Prefix(p) if matches!(p.kind(), Prefix::Disk(_) | Prefix::VerbatimDisk(_)))
            && parts.next() == Some(Component::RootDir),
        "Choose a folder on a local Windows drive."
    );
    let mut root = PathBuf::from(first.as_os_str());
    root.push(r"\");
    let mut folder = Directory::open(&root, None, false)?;
    for component in parts {
        let Component::Normal(name) = component else {
            bail!("Choose a direct folder path.");
        };
        let text = name.to_str().context("Invalid Windows folder name.")?;
        ensure!(
            valid_component(text) && !text.eq_ignore_ascii_case("$RECYCLE.BIN"),
            "Choose a folder outside the Recycle Bin."
        );
        folder = Directory::open(&folder.path.join(name), Some(folder.clone()), false)?;
    }
    Ok(folder)
}

fn windows_volume(dir: &Directory) -> Result<()> {
    let prefix = dir.path.components().next().context("Missing drive.")?;
    let mut drive = PathBuf::from(prefix.as_os_str());
    drive.push(r"\");
    let drive_name = wide(drive.as_os_str());
    // GetDriveTypeW returns 2 for removable media and 3 for fixed drives.
    ensure!(
        matches!(unsafe { GetDriveTypeW(drive_name.as_ptr()) }, 2 | 3),
        "Choose a local Windows drive."
    );
    let mut filesystem = [0u16; 32];
    checked(unsafe {
        GetVolumeInformationW(
            drive_name.as_ptr(),
            std::ptr::null_mut(),
            0,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            filesystem.as_mut_ptr(),
            filesystem.len() as u32,
        )
    })?;
    let name = String::from_utf16_lossy(&filesystem)
        .trim_end_matches('\0')
        .to_string();
    ensure!(
        matches!(name.as_str(), "NTFS" | "ReFS"),
        "Choose a local folder on an NTFS or ReFS drive."
    );
    Ok(())
}

fn within(path: &Path, folder: &Path) -> bool {
    let mut parts = path.components();
    folder.components().all(|parent| {
        parts.next().is_some_and(|child| {
            compare(
                &parent.as_os_str().encode_wide().collect::<Vec<_>>(),
                &child.as_os_str().encode_wide().collect::<Vec<_>>(),
            )
            .is_eq()
        })
    })
}

fn empty_dir(path: &Path, state: &Path) -> Result<Arc<Directory>> {
    let folder = absolute_dir(path)?;
    windows_volume(&folder)?;
    let app = absolute_dir(state)?;
    ensure!(
        folder._parent.is_some()
            && !within(&app.path, &folder.path)
            && !within(&folder.path, &app.path),
        "Choose a dedicated folder outside Altus application data."
    );
    ensure!(
        fs::read_dir(&folder.path)?.next().is_none(),
        "Choose an empty folder for the initial download."
    );
    Ok(folder)
}

#[derive(Clone, Serialize, Deserialize, Debug)]
pub struct Root {
    pub path: PathBuf,
    identity: Stamp,
    marker: String,
}

impl Root {
    pub fn empty(path: &Path, state: &Path) -> Result<()> {
        empty_dir(path, state).map(drop)
    }

    pub fn pair(path: &Path, state: &Path) -> Result<Self> {
        let folder = empty_dir(path, state)?;
        let root = Self {
            path: path.into(),
            identity: Stamp::read_file(&folder.file)?,
            marker: Uuid::new_v4().to_string(),
        };
        let location = folder.path.join(MARKER);
        let mut marker = OpenOptions::new()
            .create_new(true)
            .write(true)
            .attributes(FILE_ATTRIBUTE_HIDDEN)
            .open(&location)?;
        let write = marker
            .write_all(root.marker.as_bytes())
            .and_then(|()| marker.sync_all());
        drop(marker);
        if let Err(error) = write {
            let _ = fs::remove_file(location);
            return Err(error.into());
        }
        let scan = root.scan();
        if !scan.as_ref().is_ok_and(BTreeMap::is_empty) {
            root.unmark()?;
            scan?;
            bail!("The folder changed during pairing. Choose an empty folder.");
        }
        Ok(root)
    }

    fn open(&self) -> Result<Arc<Directory>> {
        (|| {
            let folder = absolute_dir(&self.path)?;
            ensure!(
                self.identity.same_id(&Stamp::read_file(&folder.file)?),
                "The sync folder identity changed."
            );
            let mut marker = String::new();
            open(&folder.path.join(MARKER), GENERIC_READ, FILE_SHARE_READ)?
                .take(128)
                .read_to_string(&mut marker)?;
            ensure!(marker == self.marker, "The folder pairing marker changed.");
            Ok(folder)
        })()
        .context(ROOT_HELP)
    }

    pub fn unmark(&self) -> Result<()> {
        let folder = self.open()?;
        let marker = open(
            &folder.path.join(MARKER),
            GENERIC_READ | DELETE,
            FILE_SHARE_READ,
        )?;
        let mut marker_text = String::new();
        (&marker).take(128).read_to_string(&mut marker_text)?;
        ensure!(
            marker_text == self.marker,
            "The folder pairing marker changed."
        );
        Ok(delete(&marker)?)
    }

    pub fn check(&self) -> Result<()> {
        self.open().map(drop)
    }

    pub fn scan(&self) -> Result<Scan> {
        let folder = self.open()?;
        let mut disk = Scan::new();
        walk(&folder, "", &mut disk)?;
        self.check()?;
        Ok(disk)
    }

    pub fn entry(&self, path: &str) -> Result<Entry> {
        validate(path)?;
        let mut folder = self.open()?;
        let mut parts = path.split('/').peekable();
        while let Some(part) = parts.next() {
            if parts.peek().is_none() {
                return Ok(Entry::new(folder, OsStr::new(part)));
            }
            folder = folder.child(OsStr::new(part))?;
        }
        bail!("Missing filename.")
    }

    pub fn stamp(&self, path: &str) -> Result<Option<Stamp>> {
        optional(self.entry(path).and_then(|entry| entry.stamp())).map(Option::flatten)
    }
}

fn optional<T>(result: Result<T>) -> Result<Option<T>> {
    match result {
        Ok(value) => Ok(Some(value)),
        Err(error)
            if error
                .downcast_ref::<io::Error>()
                .is_some_and(|e| e.kind() == io::ErrorKind::NotFound) =>
        {
            Ok(None)
        }
        Err(error) => Err(error),
    }
}

fn walk(folder: &Arc<Directory>, prefix: &str, scan: &mut Scan) -> Result<()> {
    let before = Stamp::read_file(&folder.file)?;
    let entries = fs::read_dir(&folder.path)?
        .map(|entry| entry.map(|e| e.file_name()))
        .collect::<io::Result<Vec<_>>>()?;
    let mut names = Vec::new();
    for name in &entries {
        let name = name.to_str().context("A filename is not valid Unicode.")?;
        if (prefix.is_empty() && name == MARKER) || name.starts_with(STAGING) {
            continue;
        }
        let path = if prefix.is_empty() {
            name.to_string()
        } else {
            format!("{prefix}/{name}")
        };
        let entry = Entry::new(folder.clone(), OsStr::new(name));
        validate(&path)?;
        let stamp = entry
            .stamp()?
            .with_context(|| format!("The path {path:?} changed during the scan."))?;
        if stamp.dir {
            let child = folder.child(OsStr::new(name))?;
            ensure!(
                stamp.same_id(&Stamp::read_file(&child.file)?),
                "A directory changed during the scan."
            );
            walk(&child, &path, scan)?;
        }
        scan.insert(path, stamp);
        names.push(name);
    }
    CasePaths::new(names.into_iter())?;
    // A directory's last-write time can lag on Windows. Check the names a
    // second time so a partially enumerated folder can't imply deletions.
    let mut after = fs::read_dir(&folder.path)?
        .map(|entry| entry.map(|e| e.file_name()))
        .collect::<io::Result<Vec<_>>>()?;
    let mut entries = entries;
    entries.sort_unstable();
    after.sort_unstable();
    ensure!(
        before == Stamp::read_file(&folder.file)? && entries == after,
        "A directory changed during the scan. Retrying."
    );
    Ok(())
}

pub struct Entry {
    path: PathBuf,
    dir: Arc<Directory>,
}

impl Entry {
    fn new(dir: Arc<Directory>, name: &OsStr) -> Self {
        Self {
            path: dir.path.join(name),
            dir,
        }
    }

    fn open(&self, access: u32, share: u32) -> Result<File> {
        let file = open(&self.path, access, share)?;
        if !exact_name(&file, &self.path)? {
            return Err(io::Error::from(io::ErrorKind::NotFound).into());
        }
        Ok(file)
    }

    fn capture(&self) -> Result<File> {
        self.open(GENERIC_READ | DELETE, FILE_SHARE_READ)
    }

    pub fn stamp(&self) -> Result<Option<Stamp>> {
        optional(
            self.open(
                GENERIC_READ,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            )
            .and_then(|file| Stamp::read_file(&file)),
        )
    }

    pub fn create_directory(&self) -> Result<()> {
        Ok(fs::create_dir(&self.path)?)
    }

    pub fn remove_empty_directory(&self, expected: &Stamp) -> Result<bool> {
        if fs::read_dir(&self.path)?.next().transpose()?.is_some() {
            return Ok(false);
        }
        let source = self.capture()?;
        ensure!(
            expected.same_id(&Stamp::read_file(&source)?),
            "The folder changed before removal."
        );
        match delete(&source) {
            Ok(()) => Ok(true),
            Err(error) if error.raw_os_error() == Some(ERROR_DIR_NOT_EMPTY as i32) => Ok(false),
            Err(error) => Err(error.into()),
        }
    }

    pub fn rename_to(&self, target: &Self, expected: &Stamp) -> Result<()> {
        let source = self.capture()?;
        ensure!(
            expected.same_id(&Stamp::read_file(&source)?),
            "The path changed before it could be renamed."
        );
        Ok(rename(&source, &target.path)?)
    }

    pub fn ready(&self) -> Result<NamedTempFile> {
        Ok(tempfile::Builder::new()
            .prefix(STAGING)
            .tempfile_in(&self.dir.path)?)
    }

    pub fn snapshot(&self, expected: &Stamp) -> Result<File> {
        let mut source = self.open(GENERIC_READ, FILE_SHARE_READ)?;
        let mut temp = tempfile::tempfile()?;
        ensure!(
            Stamp::read_file(&source)? == *expected,
            "The file changed before it could be uploaded."
        );
        io::copy(&mut source, &mut temp)?;
        temp.rewind()?;
        Ok(temp)
    }

    pub fn identical(&self, file: &mut File) -> Result<bool> {
        let mut source = self.open(GENERIC_READ, FILE_SHARE_READ)?;
        if source.metadata()?.len() != file.metadata()?.len() {
            return Ok(false);
        }
        file.rewind()?;
        let mut a = [0; 65536];
        let mut b = [0; 65536];
        loop {
            let n = source.read(&mut a)?;
            if n == 0 {
                return Ok(true);
            }
            file.read_exact(&mut b[..n])?;
            if a[..n] != b[..n] {
                return Ok(false);
            }
        }
    }

    pub fn persist(&self, temp: NamedTempFile) -> Result<()> {
        temp.persist_noclobber(&self.path)?;
        Ok(())
    }

    pub fn installed_stamp(&self, mut downloaded: Stamp) -> Result<Stamp> {
        let installed = self
            .stamp()?
            .context("The downloaded file moved before sync finished.")?;
        // NTFS may reuse the destination's creation time when a name is
        // recreated. Check the actual file ID, size and last-write time.
        downloaded.created = installed.created;
        ensure!(
            downloaded == installed,
            "The downloaded file changed before sync finished."
        );
        Ok(installed)
    }

    pub fn sync_parent(&self) -> Result<()> {
        // Windows does not support FlushFileBuffers on directory handles.
        // The download is flushed before installation and SQLite stores its
        // baseline only after the rename has completed.
        Ok(())
    }
}

// Rename the opened object with replacement disabled. Supplying a handle with
// DELETE access keeps a concurrent name replacement from changing the source.
fn rename(file: &File, target: &Path) -> io::Result<()> {
    let name = wide(target.as_os_str());
    let offset = offset_of!(FILE_RENAME_INFO, FileName);
    let bytes = (offset + name.len() * size_of::<u16>()).max(size_of::<FILE_RENAME_INFO>());
    let mut data = vec![0usize; bytes.div_ceil(size_of::<usize>())];
    let record = data.as_mut_ptr().cast::<FILE_RENAME_INFO>();
    // The zeroed union disables replacement and the zeroed RootDirectory
    // means FileName is an absolute path.
    unsafe {
        (*record).FileNameLength = ((name.len() - 1) * size_of::<u16>()) as u32;
        let filename = data.as_mut_ptr().cast::<u8>().add(offset).cast::<u16>();
        std::ptr::copy_nonoverlapping(name.as_ptr(), filename, name.len());
        checked(SetFileInformationByHandle(
            file.as_raw_handle(),
            FileRenameInfo,
            record.cast(),
            bytes as u32,
        ))
    }
}

fn delete(file: &File) -> io::Result<()> {
    let data = FILE_DISPOSITION_INFO { DeleteFile: true };
    checked(unsafe {
        SetFileInformationByHandle(
            file.as_raw_handle(),
            FileDispositionInfo,
            (&data as *const FILE_DISPOSITION_INFO).cast(),
            size_of::<FILE_DISPOSITION_INFO>() as u32,
        )
    })
}

pub fn replace(
    temp: NamedTempFile,
    expected: &Stamp,
    entry: &Entry,
    _: &Path,
    _: bool,
) -> Result<()> {
    let source = entry.capture()?;
    ensure!(
        Stamp::read_file(&source)? == *expected,
        "The file changed before it could be replaced."
    );
    // Hold the old bytes until the download is installed. No racing editor's
    // file can be overwritten, and an interrupted update remains pending.
    let backup = entry.dir.path.join(format!("{STAGING}{}", Uuid::new_v4()));
    rename(&source, &backup)?;
    if let Err(error) = entry.persist(temp) {
        let _ = rename(&source, &entry.path);
        return Err(error);
    }
    delete(&source)?;
    Ok(())
}

pub fn preserve(entry: &Entry, recovery: &Path, conflict: bool) -> Result<()> {
    let name = entry.path.file_name().unwrap();
    let name = Path::new(name);
    let stem = name.file_stem().unwrap_or_default().to_string_lossy();
    let extension = name
        .extension()
        .and_then(OsStr::to_str)
        .filter(|s| s.encode_utf16().count() <= 32);
    let label = if conflict { "conflict" } else { "recovered" };
    let id = Uuid::new_v4().simple().to_string();
    let mut suffix = format!(" ({label} {})", &id[..10]);
    if let Some(extension) = extension {
        suffix.push('.');
        suffix.push_str(extension);
    }
    let mut remaining = 255 - suffix.encode_utf16().count();
    let mut filename: String = stem
        .chars()
        .take_while(|c| {
            c.len_utf16() <= remaining && {
                remaining -= c.len_utf16();
                true
            }
        })
        .collect();
    filename.push_str(&suffix);
    let folder = if conflict {
        entry.dir.clone()
    } else {
        absolute_dir(recovery)?
    };
    let target = folder.path.join(filename);
    let source = entry.capture()?;
    match rename(&source, &target) {
        Ok(()) => Ok(()),
        Err(error) if error.raw_os_error() == Some(ERROR_NOT_SAME_DEVICE as i32) => {
            copy_to_recovery(&source, &entry.path, &target)
        }
        Err(error) => Err(error.into()),
    }
}

// An open source handle prevents new writers and name replacements. When
// recovering across drives, remove each item only after its copy is durable.
fn copy_to_recovery(mut source: &File, from: &Path, to: &Path) -> Result<()> {
    if source.metadata()?.is_dir() {
        fs::create_dir(to)?;
        let destination = Directory::open(to, None, true)?;
        for child in fs::read_dir(from)? {
            let child = child?;
            let original = open(&child.path(), GENERIC_READ | DELETE, FILE_SHARE_READ)?;
            copy_to_recovery(
                &original,
                &child.path(),
                &destination.path.join(child.file_name()),
            )?;
        }
    } else {
        let mut copy = NamedTempFile::new_in(to.parent().context("Missing recovery folder.")?)?;
        io::copy(&mut source, &mut copy)?;
        copy.as_file().sync_all()?;
        copy.persist_noclobber(to)?;
    }
    Ok(delete(source)?)
}

pub fn private_dir(path: &Path) -> Result<()> {
    fs::create_dir_all(path)?;
    absolute_dir(path)?;
    Ok(())
}
