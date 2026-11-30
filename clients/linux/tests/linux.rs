//! Filesystem and keyring tests use temporary folders and process-local state.
use altus_sync::{
    cloud::{Cloud, Credentials, SecretService},
    disk::Root,
    state::{Settings, State},
    watch,
};
use anyhow::Result;
use notify::{Event, EventKind, event::Flag};
use std::{fs, sync::Arc, time::Duration};

#[test]
fn pairing_requires_an_empty_separate_directory() -> Result<()> {
    let temp = tempfile::tempdir()?;
    let state = State::open(&temp.path().join("state"))?;
    let local = temp.path().join("local");
    fs::create_dir(&local)?;
    fs::write(local.join(".hidden"), "keep")?;
    assert!(Root::pair(&local, &state.directory).is_err());
    assert!(Root::pair(&state.directory, &state.directory).is_err());
    assert_eq!(fs::read(local.join(".hidden"))?, b"keep");
    Ok(())
}

#[test]
fn only_the_regular_finder_icon_is_excluded() -> Result<()> {
    use altus_sync::disk::included;
    assert!(!included("Philippines/Icon\r", true)?);
    assert!(included("Philippines/Icon", true)?);
    assert!(included("Philippines/Icon\r", false).is_err());
    assert!(included("../Icon\r", true).is_err());
    assert!(included("/Icon\r", true).is_err());
    assert!(included("Philippines/photo\r", true).is_err());
    Ok(())
}
#[test]
fn settings_limit_downloads_and_survive_restart() -> Result<()> {
    let temp = tempfile::tempdir()?;
    let state = State::open(temp.path())?;
    assert_eq!(state.settings()?.downloads, 2);
    for count in [0, 1, 8, 9] {
        let settings = Settings {
            downloads: count,
            ..Default::default()
        };
        assert_eq!(state.configure(&settings).is_ok(), (1..=8).contains(&count));
    }
    drop(state);
    assert_eq!(State::open(temp.path())?.settings()?.downloads, 8);
    Ok(())
}
#[test]
fn setup_requires_https_and_a_server_without_embedded_credentials() {
    for address in [
        "localhost",
        "http://localhost",
        "https://user:pass@example.org",
        "https://example.org/?secret=x",
    ] {
        assert!(Cloud::new(address, Arc::new(SecretService)).is_err());
    }
}
#[tokio::test]
async fn editor_replace_and_overflow_each_schedule_a_scan() -> Result<()> {
    let temp = tempfile::tempdir()?;
    let (wake, mut requests) = tokio::sync::mpsc::channel(1);
    let _watcher = watch::install(temp.path(), wake.clone())?;
    let target = temp.path().join("note");
    fs::write(temp.path().join("editor-buffer"), "replacement")?;
    fs::rename(temp.path().join("editor-buffer"), target)?;
    tokio::time::timeout(Duration::from_secs(3), requests.recv())
        .await?
        .unwrap();
    let (wake, mut requests) = tokio::sync::mpsc::channel(1);
    watch::dispatch(
        Ok(Event::new(EventKind::Other).set_flag(Flag::Rescan)),
        &wake,
    );
    assert!(requests.try_recv().is_ok());
    watch::dispatch(Err(notify::Error::generic("lost watch")), &wake);
    assert!(requests.try_recv().is_ok());
    Ok(())
}
#[test]
#[ignore = "Run tests/desktop-smoke.sh for a private D-Bus and desktop keyring"]
fn secret_service_round_trip() -> Result<()> {
    assert_eq!(std::env::var("ALTUS_PRIVATE_KEYRING").as_deref(), Ok("1"));
    let account = uuid::Uuid::new_v4().to_string();
    SecretService.set(&account, "disposable-test-value")?;
    assert_eq!(SecretService.get(&account)?, "disposable-test-value");
    SecretService.remove(&account)?;
    assert!(SecretService.get(&account).is_err());
    Ok(())
}
