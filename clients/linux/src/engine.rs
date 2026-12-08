//! Reconciliation is deliberately single-writer. Every pass starts with a
//! bounded inventory snapshot and a complete scan. Concurrent tasks may fetch
//! bytes, but only the reconciler installs them or advances a baseline.
use crate::{
    cloud::{Cloud, Http, Item, Upload},
    disk::{self, Entry, Scan, Stamp},
    state::{Base, Mode, Pair, Settings, State},
};
use anyhow::{Context, Result, ensure};
use futures_util::{StreamExt, stream};
use reqwest::Method;
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tempfile::NamedTempFile;

#[derive(Clone, Default)]
pub struct Control(Arc<AtomicU64>);
impl Control {
    pub fn interrupt(&self) -> u64 {
        self.0.fetch_add(1, Ordering::SeqCst) + 1
    }
    pub fn ticket(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }
    fn check(&self, ticket: u64) -> Result<()> {
        ensure!(self.ticket() == ticket, "Applying updated settings.");
        Ok(())
    }
}
type Bases = BTreeMap<String, Base>;
type Inventory = BTreeMap<String, Item>;
pub struct Engine {
    pub cloud: Cloud,
    pub state: State,
    pub pair: Pair,
    pub control: Control,
    report: Arc<dyn Fn(String) + Send + Sync>,
    recovery: PathBuf,
}
fn parent(path: &str) -> &str {
    path.rsplit_once('/').map(|v| v.0).unwrap_or("")
}
fn name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}
fn below(path: &str, dir: &str) -> bool {
    path.strip_prefix(dir)
        .is_some_and(|tail| tail.starts_with('/'))
}
impl Engine {
    pub fn new(
        cloud: Cloud,
        state: State,
        pair: Pair,
        control: Control,
        report: impl Fn(String) + Send + Sync + 'static,
    ) -> Result<Self> {
        let recovery = state.directory.join("Recovered Files");
        disk::private_dir(&recovery)?;
        ensure!(
            !fs::canonicalize(&recovery)?.starts_with(&pair.root.path),
            "Recovery must be outside the sync folder."
        );
        Ok(Self {
            cloud,
            state,
            pair,
            control,
            report: Arc::new(report),
            recovery,
        })
    }
    pub async fn sync(&mut self, settings: &Settings, ticket: u64) -> Result<()> {
        if settings.paused {
            return Ok(());
        }
        let mut renewed = false;
        loop {
            self.control.check(ticket)?;
            match self.pass(settings, ticket).await {
                Ok(true) => continue,
                Ok(false) => return Ok(()),
                Err(error) => match error.downcast_ref::<Http>().map(|e| e.0) {
                    Some(412) => {
                        log::info!("Cloud revision changed. Refreshing inventory.");
                        continue;
                    }
                    Some(401 | 403) if !renewed => {
                        log::info!("Renewing cloud session.");
                        self.cloud.renew(self.pair.owner).await?;
                        renewed = true;
                    }
                    _ => return Err(error),
                },
            }
        }
    }
    fn preserve(&self, entry: &Entry, mode: Mode) -> Result<()> {
        disk::preserve(entry, &self.recovery, mode == Mode::TwoWay)
    }
    fn writable(&self, ticket: u64) -> Result<()> {
        self.control.check(ticket)?;
        self.pair.root.check()
    }
    // A baseline is evidence that this specific revision once existed locally.
    // Seeing an ID in the feed alone can never authorize a remote deletion.
    pub async fn pass(&mut self, settings: &Settings, ticket: u64) -> Result<bool> {
        if settings.paused {
            return Ok(false);
        }
        self.writable(ticket)?;
        self.state
            .refresh(&self.cloud, self.pair.owner, None)
            .await?;
        let remote = self.state.remote()?;
        let bases = self.state.bases()?;
        let disk = self.pair.root.scan()?;
        self.writable(ticket)?;
        let mut paths = BTreeMap::new();
        for item in remote.values() {
            ensure!(
                paths.insert(item.path.as_str(), item).is_none(),
                "Two cloud items use the same path: {}",
                item.path
            );
        }
        for path in paths.keys() {
            let dir = parent(path);
            ensure!(
                dir.is_empty() || paths.get(dir).is_some_and(|v| v.folder()),
                "Incomplete cloud folder hierarchy at {path}."
            );
        }
        #[cfg(windows)]
        if self.reconcile_case(&paths, &bases, &disk, settings.mode, ticket)? {
            return Ok(true);
        }
        if self.tombstones(&remote, &bases, &disk, settings.mode)? {
            return Ok(true);
        }
        // If a deleted local subtree contains a newer cloud revision, restore
        // the entire subtree, including siblings whose revision is unchanged.
        let mut restore = BTreeSet::new();
        for item in remote.values() {
            if bases.get(&item.key()).is_none_or(|base| base.item != *item)
                || disk
                    .get(&item.path)
                    .is_some_and(|stamp| stamp.dir != item.folder())
            {
                let mut ancestor = parent(&item.path);
                while !ancestor.is_empty() {
                    if !disk.contains_key(ancestor) {
                        restore.insert(ancestor);
                    }
                    ancestor = parent(ancestor);
                }
                if item.folder() {
                    restore.insert(&item.path);
                }
            }
        }
        let mut downloads = Vec::new();
        let mut folders_changed = false;
        for (&path, &item) in &paths {
            self.control.check(ticket)?;
            let base = bases.get(&item.key());
            let current = disk.get(path);
            if let Some(previous) = base.filter(|b| b.item.path != path)
                && let Some(old) = disk
                    .get(&previous.item.path)
                    .filter(|s| s.same_id(&previous.stamp))
            {
                let from = self.pair.root.entry(&previous.item.path)?;
                let to = self.pair.root.entry(path)?;
                if from.stamp()?.as_ref() == Some(old) {
                    if to.stamp()?.is_some() {
                        self.preserve(&to, settings.mode)?;
                    }
                    from.rename_to(&to, old)?;
                    return Ok(true);
                }
            }
            let changed = base.is_none_or(|b| b.item != *item);
            let restore_here = std::iter::successors(Some(path), |current| {
                let ancestor = parent(current);
                (!ancestor.is_empty()).then_some(ancestor)
            })
            .any(|ancestor| restore.contains(ancestor));
            if item.folder() {
                if let Some(stamp) = current.filter(|s| s.dir) {
                    if changed || base.is_none_or(|b| !b.stamp.same_id(stamp)) {
                        self.state.remember(item, stamp.clone())?;
                    }
                } else if changed || restore_here || settings.mode == Mode::Receive {
                    let entry = self.pair.root.entry(path)?;
                    if entry.stamp()?.is_some() {
                        self.preserve(&entry, settings.mode)?;
                    }
                    entry.create_directory()?;
                    self.state.remember(
                        item,
                        entry.stamp()?.context("Folder creation interrupted.")?,
                    )?;
                    folders_changed = true;
                }
            } else if changed
                || current.is_some_and(|s| s.dir)
                || (settings.mode == Mode::Receive && current != base.map(|b| &b.stamp))
                || (restore_here && current.is_none())
            {
                downloads.push(item);
            }
        }
        if !downloads.is_empty() {
            self.hydrate(downloads, &bases, settings, ticket).await?;
            return Ok(true);
        }
        if folders_changed {
            return Ok(true);
        }
        if settings.mode == Mode::Receive {
            // Preserve a new directory as one tree. Children of an already
            // recovered directory have disappeared from their scanned paths.
            for path in disk
                .keys()
                .filter(|path| !paths.contains_key(path.as_str()))
            {
                self.writable(ticket)?;
                if self.pair.root.stamp(path)?.is_some() {
                    self.preserve(&self.pair.root.entry(path)?, Mode::Receive)?;
                }
            }
            return Ok(false);
        }
        self.push(&paths, &bases, &disk, ticket).await
    }

    #[cfg(windows)]
    fn reconcile_case(
        &self,
        paths: &BTreeMap<&str, &Item>,
        bases: &Bases,
        scan: &Scan,
        mode: Mode,
        ticket: u64,
    ) -> Result<bool> {
        disk::CasePaths::new(paths.keys().copied())?;
        let local = disk::CasePaths::new(scan.keys().map(String::as_str))?;
        for (&path, &item) in paths {
            if scan.contains_key(path) {
                continue;
            }
            let Some(alias) = local.find(path) else {
                continue;
            };
            // Parent paths sort ahead of descendants. Let a subsequent scan
            // handle children after a parent rename, including local moves.
            if parent(alias) != parent(path) {
                continue;
            }
            let stamp = &scan[alias];
            if mode == Mode::TwoWay
                && bases
                    .get(&item.key())
                    .is_some_and(|base| base.item == *item && base.stamp.same_id(stamp))
            {
                continue;
            }
            self.writable(ticket)?;
            let source = self.pair.root.entry(alias)?;
            source.rename_to(&self.pair.root.entry(path)?, stamp)?;
            return Ok(true);
        }
        Ok(false)
    }

    fn tombstones(
        &self,
        remote: &Inventory,
        bases: &Bases,
        disk: &Scan,
        mode: Mode,
    ) -> Result<bool> {
        let mut gone: Vec<_> = bases
            .iter()
            .filter(|(key, _)| !remote.contains_key(*key))
            .collect();
        gone.sort_by(|a, b| b.1.item.path.cmp(&a.1.item.path));
        for (key, base) in &gone {
            if let Some(local) = disk.get(&base.item.path) {
                let entry = self.pair.root.entry(&base.item.path)?;
                if let Some(actual) = entry.stamp()? {
                    ensure!(
                        &actual == local || actual.dir && actual.same_id(local),
                        "Folder changed while applying cloud deletion."
                    );
                    if !actual.dir || !entry.remove_empty_directory(&actual)? {
                        if actual == base.stamp && !actual.dir {
                            disk::preserve(&entry, &self.recovery, false)?;
                        } else {
                            self.preserve(&entry, mode)?;
                        }
                    }
                }
            }
            self.state.forget(key)?;
        }
        Ok(!gone.is_empty())
    }
    // Streaming can produce thousands of chunks per second. Publish progress
    // at a rate suitable for a GTK label and a D-Bus tray menu.
    fn transfer_progress(
        &self,
        action: &str,
        path: &str,
        size: u64,
    ) -> impl FnMut(u64) + Send + 'static {
        let report = self.report.clone();
        let label = format!("{action} {path}");
        let mut last_update = std::time::Instant::now();
        move |bytes| {
            if last_update.elapsed() >= Duration::from_millis(250) || bytes == size {
                let percent = bytes.saturating_mul(100).checked_div(size).unwrap_or(100);
                report(format!("{label} · {percent}%"));
                last_update = std::time::Instant::now();
            }
        }
    }

    async fn hydrate(
        &self,
        files: Vec<&Item>,
        bases: &Bases,
        settings: &Settings,
        ticket: u64,
    ) -> Result<()> {
        let total = files.len();
        let (.., epoch) = self.state.head()?;
        let mut interval = tokio::time::interval(Duration::from_millis(100));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let pace = tokio::sync::Mutex::new(interval);
        let jobs = stream::iter(files)
            .map(|item| {
                let pace = &pace;
                let epoch = &epoch;
                async move {
                    pace.lock().await.tick().await;
                    self.control.check(ticket)?;
                    let entry = self.pair.root.entry(&item.path)?;
                    let temp = entry.ready()?;
                    log::info!("Downloading {} ({} bytes)", item.path, item.size);
                    let mut progress = self.transfer_progress("Downloading", &item.path, item.size);
                    self.cloud
                        .download(item, epoch, temp.reopen()?, |bytes| {
                            self.control.check(ticket)?;
                            progress(bytes);
                            Ok(())
                        })
                        .await
                        .with_context(|| format!("Downloading {}", item.path))?;
                    // The temporary filename refers to the parent's live descriptor.
                    Ok::<_, anyhow::Error>((item, entry, temp))
                }
            })
            .buffer_unordered(settings.downloads.clamp(1, 8));
        futures_util::pin_mut!(jobs);
        (self.report)(format!("Downloading 0 of {total} files"));
        log::info!("Downloading {total} pending files");
        let mut completed = 0;
        let mut first_failure = None;
        while let Some(result) = jobs.next().await {
            self.writable(ticket)?;
            let (item, _parent, temp) = match result {
                Ok(transfer) => transfer,
                Err(error)
                    if error
                        .downcast_ref::<Http>()
                        .is_some_and(|http| matches!(http.0, 401 | 403 | 412)) =>
                {
                    return Err(error);
                }
                Err(error) => {
                    // Finish unrelated downloads even if one server file is
                    // unreadable. Its missing baseline keeps it pending.
                    log::warn!("{error:#}");
                    first_failure.get_or_insert(error);
                    continue;
                }
            };
            self.install(item, temp, bases.get(&item.key()), settings.mode)?;
            completed += 1;
            log::info!("Downloaded {completed} of {total} · {}", item.path);
            (self.report)(format!("Downloaded {completed} of {total} · {}", item.path));
        }
        if let Some(error) = first_failure {
            return Err(error);
        }
        Ok(())
    }
    fn install(
        &self,
        item: &Item,
        mut temp: NamedTempFile,
        base: Option<&Base>,
        mode: Mode,
    ) -> Result<()> {
        // Record the inode we actually downloaded. An editor can replace the
        // destination immediately after installation and that edit must upload.
        let downloaded = Stamp::read_file(temp.as_file())?;
        let entry = self.pair.root.entry(&item.path)?;
        if let Some(current) = entry.stamp()? {
            if !current.dir
                && entry.identical(temp.as_file_mut())?
                && entry.stamp()?.as_ref() == Some(&current)
            {
                return self.state.remember(item, current);
            }
            if base.is_some_and(|b| b.item.path == item.path && b.stamp == current) && !current.dir
            {
                disk::replace(temp, &current, &entry, &self.recovery, mode == Mode::TwoWay)?;
            } else {
                self.preserve(&entry, mode)?;
                entry.persist(temp)?;
            }
        } else {
            entry.persist(temp)?;
        }
        entry.sync_parent()?;
        #[cfg(windows)]
        let downloaded = entry.installed_stamp(downloaded)?;
        self.state.remember(item, downloaded)
    }

    async fn push(
        &mut self,
        paths: &BTreeMap<&str, &Item>,
        bases: &Bases,
        disk: &Scan,
        ticket: u64,
    ) -> Result<bool> {
        let (cursor, epoch) = self.state.head()?;
        let parent_id = |path: &str| {
            let dir = parent(path);
            if dir.is_empty() {
                Some(0)
            } else {
                paths.get(dir).map(|v| v.id)
            }
        };
        // Create destination parents first. A known inode at a new path is a
        // move candidate, including when its contents have also been edited.
        for (path, stamp) in disk
            .iter()
            .filter(|(p, s)| s.dir && !paths.contains_key(p.as_str()))
        {
            if bases.values().any(|b| b.stamp.same_id(stamp)) {
                continue;
            }
            if let Some(id) = parent_id(path) {
                self.writable(ticket)?;
                if self.pair.root.stamp(path)?.as_ref() != Some(stamp) {
                    return Ok(true);
                }
                self.cloud
                    .mutate(
                        Method::POST,
                        "folders/",
                        Some(json!({"name":name(path),"parent_id":id})),
                        cursor,
                        &epoch,
                    )
                    .await?;
                log::info!("Created cloud folder {path}");
                return Ok(true);
            }
        }
        for (&old, &item) in paths {
            let Some(base) = bases.get(&item.key()) else {
                continue;
            };
            if disk.contains_key(old) {
                continue;
            }
            let mut matches = disk.iter().filter(|(_, s)| s.same_id(&base.stamp));
            let Some((path, stamp)) = matches.next() else {
                continue;
            };
            if matches.next().is_some() || paths.contains_key(path.as_str()) {
                continue;
            }
            if let Some(id) = parent_id(path) {
                self.writable(ticket)?;
                if self.pair.root.stamp(path)?.as_ref() != Some(stamp) {
                    return Ok(true);
                }
                let parent_field = if item.folder() {
                    "parent_id"
                } else {
                    "folder_id"
                };
                let (_, receipt) = self
                    .cloud
                    .mutate(
                        Method::PUT,
                        &item.route(),
                        Some(json!({"name":name(path),parent_field:id})),
                        cursor,
                        &epoch,
                    )
                    .await?;
                log::info!("Moved cloud item from {old} to {path}");
                // Only adopt path revisions covered by our receipt. Preserve the
                // old stamps so edits made before or during the move still upload.
                self.state
                    .refresh(&self.cloud, self.pair.owner, Some(receipt))
                    .await?;
                for moved in self.state.remote()?.values() {
                    if let Some(prior) = bases.get(&moved.key()) {
                        let old_path = &prior.item.path;
                        if (old_path == old || below(old_path, old))
                            && moved.path == format!("{path}{}", &old_path[old.len()..])
                            && paths
                                .get(old_path.as_str())
                                .is_some_and(|r| **r == prior.item)
                        {
                            self.state.remember(moved, prior.stamp.clone())?;
                        }
                    }
                }
                return Ok(true);
            }
        }
        for (path, stamp) in disk.iter().filter(|(_, s)| !s.dir) {
            let item = paths.get(path.as_str());
            if item.is_some_and(|i| bases.get(&i.key()).is_some_and(|b| b.stamp == *stamp)) {
                continue;
            }
            if let Some(id) = parent_id(path) {
                self.writable(ticket)?;
                (self.report)(format!("Uploading {path}"));
                log::info!("Uploading {path} ({} bytes)", stamp.size);
                let source = self.pair.root.entry(path)?.snapshot(stamp)?;
                self.writable(ticket)?;
                let (id, revision) = self
                    .cloud
                    .upload(
                        source,
                        Upload {
                            name: name(path),
                            parent: id,
                            overwrite: item.is_some(),
                        },
                        cursor,
                        &epoch,
                        self.transfer_progress("Uploading", path, stamp.size),
                    )
                    .await?;
                let updated = Item {
                    id,
                    revision,
                    path: path.clone(),
                    active: 1,
                    size: stamp.size,
                    kind: "file".into(),
                };
                self.state.remember(&updated, stamp.clone())?;
                log::info!("Uploaded {path}");
                return Ok(true);
            }
        }
        for (&path, &item) in paths.iter().rev() {
            let Some(base) = bases.get(&item.key()) else {
                continue;
            };
            if base.item != *item
                || disk.contains_key(path)
                || disk.values().any(|s| s.same_id(&base.stamp))
            {
                continue;
            }
            if item.folder() && paths.keys().any(|p| below(p, path)) {
                continue;
            }
            // A vanishing ancestor can look exactly like a mount falling away.
            // Re-open the original root after checking absence, just before DELETE.
            if self.pair.root.stamp(path)?.is_some() {
                return Ok(true);
            }
            self.writable(ticket)?;
            self.cloud
                .mutate(Method::DELETE, &item.route(), None, cursor, &epoch)
                .await?;
            log::info!("Deleted cloud item {path}");
            self.state.forget(&item.key())?;
            return Ok(true);
        }
        Ok(false)
    }
}
