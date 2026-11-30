//! Watcher events are hints to scan. In particular, a rename notification alone
//! never authorizes a deletion. A full queue already contains a pending scan.
use notify::{
    Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher,
    event::{AccessKind, AccessMode},
};
use std::path::Path;
use tokio::sync::mpsc;

fn needs_scan(event: notify::Result<Event>) -> bool {
    match event {
        Err(_) => true,
        Ok(event) if event.need_rescan() => true,
        Ok(event) => {
            !matches!(event.kind, EventKind::Access(_))
                || matches!(
                    event.kind,
                    EventKind::Access(AccessKind::Close(AccessMode::Write))
                )
        }
    }
}
pub fn dispatch(event: notify::Result<Event>, wake: &mpsc::Sender<()>) {
    if needs_scan(event) {
        let _ = wake.try_send(());
    }
}

pub fn install(root: &Path, wake: mpsc::Sender<()>) -> notify::Result<RecommendedWatcher> {
    let mut watcher = RecommendedWatcher::new(
        move |event| dispatch(event, &wake),
        notify::Config::default().with_follow_symlinks(false),
    )?;
    watcher.watch(root, RecursiveMode::Recursive)?;
    Ok(watcher)
}
