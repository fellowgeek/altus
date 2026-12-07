//! The fixture runner owns the loopback TLS certificate, PHP process, SQLite
//! database and temporary directories. This binary accepts no external server URL.
use altus_sync::{
    cloud::{Cloud, Credentials, Http, Item, Login},
    disk::Root,
    engine::{Control, Engine},
    state::{Mode, Pair, Settings, State},
    watch,
};
use anyhow::{Context, Result, ensure};
use reqwest::Method;
use serde_json::json;
use std::{
    collections::HashMap,
    fs,
    os::unix::fs::symlink,
    path::PathBuf,
    process::Command,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

#[derive(Default)]
struct MemoryKeyring {
    tokens: Mutex<HashMap<String, String>>,
    locked: AtomicBool,
}
impl Credentials for MemoryKeyring {
    fn set(&self, key: &str, value: &str) -> Result<()> {
        self.tokens.lock().unwrap().insert(key.into(), value.into());
        Ok(())
    }
    fn get(&self, key: &str) -> Result<String> {
        ensure!(
            !self.locked.load(Ordering::SeqCst),
            "Test keyring is locked"
        );
        self.tokens
            .lock()
            .unwrap()
            .get(key)
            .cloned()
            .context("Test keyring is empty")
    }
    fn remove(&self, key: &str) -> Result<()> {
        self.tokens.lock().unwrap().remove(key);
        Ok(())
    }
}

#[test]
fn setup_requires_https_and_a_server_without_embedded_credentials() {
    for address in [
        "localhost",
        "http://localhost",
        "https://user:pass@example.org",
        "https://example.org/?secret=x",
    ] {
        assert!(Cloud::new(address, Arc::new(MemoryKeyring::default())).is_err());
    }
}

struct Fixture {
    directory: PathBuf,
    local: PathBuf,
    storage: PathBuf,
    engine: Engine,
    keys: Arc<MemoryKeyring>,
}
impl Fixture {
    async fn start() -> Result<Self> {
        let directory = PathBuf::from(std::env::var("ALTUS_FIXTURE")?);
        ensure!(
            directory
                .file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("altus-linux-test-")
                && directory.join("ca.pem").is_file(),
            "Run through fixture.py"
        );
        let address = format!(
            "https://127.0.0.1:{}",
            std::env::var("ALTUS_TEST_PORT")?.parse::<u16>()?
        );
        let keys = Arc::new(MemoryKeyring::default());
        let mut cloud = Cloud::new(&address, keys.clone())?;
        assert!(
            cloud
                .login("user", "incorrect-test-password")
                .await
                .is_err()
        );
        let Login::Authorized(owner, token) = cloud.login("user", "user").await? else {
            anyhow::bail!("Unexpected challenge")
        };
        cloud.save(owner, &token)?;
        // Pairing probes the desktop feed, which initializes a fresh library.
        let epoch = cloud.page(0, None).await?.epoch;
        let local = directory.join("local");
        let storage = directory.join("storage");
        let mut state = State::open(&directory.join("state"))?;
        let pair = Pair {
            root: Root::pair(&local, &state.directory)?,
            owner,
            address: cloud.address().into(),
        };
        state.set_pair(&pair, &epoch, &Settings::default())?;
        let engine = Engine::new(cloud, state, pair, Control::default(), |_| {})?;
        Ok(Self {
            directory,
            local,
            storage,
            engine,
            keys,
        })
    }
    async fn sync(&mut self, mode: Mode) -> Result<()> {
        let settings = Settings {
            mode,
            ..Default::default()
        };
        let ticket = self.engine.control.ticket();
        tokio::time::timeout(Duration::from_secs(90), self.engine.sync(&settings, ticket))
            .await??;
        Ok(())
    }
    async fn index(&self) -> Result<()> {
        self.engine.cloud.json(Method::POST, "sync/", None).await?;
        Ok(())
    }
    async fn head(&self) -> Result<i64> {
        Ok(self.engine.cloud.page(0, None).await?.until)
    }
    async fn inventory(&self) -> Result<(String, i64, Vec<Item>)> {
        let mut page = self.engine.cloud.page(0, None).await?;
        let mut changes = Vec::new();
        loop {
            changes.append(&mut page.items);
            let revision = changes.last().map_or(0, |item| item.revision);
            if revision == page.until {
                return Ok((page.epoch, revision, changes));
            }
            page = self.engine.cloud.page(revision, Some(page.until)).await?;
            ensure!(
                !page.items.is_empty(),
                "Unexpected empty fixture inventory page"
            );
        }
    }
    fn file_id(&self, path: &str) -> Result<i64> {
        Ok(self
            .engine
            .state
            .remote()?
            .values()
            .find(|i| i.path == path)
            .context("Missing cloud item")?
            .id)
    }
    async fn restart(&mut self) -> Result<()> {
        let state = State::open(&self.directory.join("state"))?;
        let pair = state.pair()?.unwrap();
        let mut cloud = Cloud::new(&pair.address, self.keys.clone())?;
        cloud.renew(pair.owner).await?;
        self.engine = Engine::new(cloud, state, pair, Control::default(), |_| {})?;
        Ok(())
    }
    async fn initial_download(&mut self) -> Result<()> {
        for i in 0..515 {
            fs::create_dir(self.storage.join(format!("album-{i}")))?;
        }
        fs::create_dir_all(self.storage.join("walk/empty"))?;
        fs::write(self.storage.join("walk/Icon\r"), "cloud Finder metadata")?;
        fs::write(self.local.join("Icon\r"), "local Finder metadata")?;
        fs::write(self.storage.join("walk/map.txt"), "original map")?;
        self.index().await?;
        let first = self.engine.cloud.page(0, None).await?;
        assert_eq!(first.items.len(), 512);
        let mut admin = Cloud::new(&self.engine.pair.address, self.keys.clone())?;
        ensure!(matches!(
            admin.login("admin", "admin").await?,
            Login::Authorized(..)
        ));
        let admin_page = admin.page(0, None).await?;
        assert_ne!(first.owner, admin_page.owner);
        assert_eq!(first.items, admin_page.items);
        admin
            .json(
                Method::POST,
                "folders/",
                Some(json!({"name":"shared-admin-folder"})),
            )
            .await?;
        let tail = self
            .engine
            .cloud
            .page(first.items.last().unwrap().revision, Some(first.until))
            .await?;
        assert_eq!(tail.items.last().unwrap().revision, first.until);
        let head = self.head().await?;
        // Lose an attachment after its first byte. A restart must retain the
        // inventory cursor without treating the missing map as a local DELETE.
        fs::write(self.directory.join("cut-download"), "")?;
        assert!(self.sync(Mode::TwoWay).await.is_err());
        assert!(!self.local.join("walk/map.txt").exists());
        self.restart().await?;
        self.sync(Mode::TwoWay).await?;
        assert_eq!(self.head().await?, head);
        assert_eq!(self.engine.state.head()?.0, head);
        assert!(
            self.inventory()
                .await?
                .2
                .iter()
                .any(|i| i.path == "walk/Icon\r" && i.active == 1)
        );
        assert!(!self.local.join("walk/Icon\r").exists());
        assert!(!self.storage.join("Icon\r").exists());
        fs::write(self.storage.join("walk/Icon"), "ordinary file")?;
        self.index().await?;
        self.sync(Mode::Receive).await?;
        assert_eq!(fs::read(self.local.join("walk/Icon"))?, b"ordinary file");
        assert_eq!(
            fs::read(self.local.join("Icon\r"))?,
            b"local Finder metadata"
        );
        assert_eq!(fs::read(self.local.join("walk/map.txt"))?, b"original map");
        assert!(self.local.join("walk/empty").is_dir());
        assert!(self.local.join("album-514").is_dir());
        assert!(self.local.join("shared-admin-folder").is_dir());
        Ok(())
    }
    async fn mutations(&mut self) -> Result<()> {
        let old = self
            .engine
            .state
            .remote()?
            .into_values()
            .find(|i| i.path == "walk/map.txt")
            .unwrap();
        let (head, epoch) = self.engine.state.head()?;
        fs::write(self.local.join("draft"), "replacement edit")?;
        fs::rename(self.local.join("draft"), self.local.join("walk/map.txt"))?;
        fs::create_dir(self.local.join("trips"))?;
        self.sync(Mode::TwoWay).await?;
        assert_eq!(
            fs::read(self.storage.join("walk/map.txt"))?,
            b"replacement edit"
        );
        let error = self
            .engine
            .cloud
            .mutate(
                Method::POST,
                "folders/",
                Some(json!({"name":"stale"})),
                head,
                &epoch,
            )
            .await
            .unwrap_err();
        assert_eq!(error.downcast_ref::<Http>().unwrap().0, 412);
        assert!(
            self.engine
                .cloud
                .download(&old, &epoch, tempfile::tempfile()?, |_| Ok(()))
                .await
                .is_err()
        );
        fs::rename(
            self.local.join("walk/map.txt"),
            self.local.join("trips/Map.txt"),
        )?;
        self.sync(Mode::TwoWay).await?;
        assert_eq!(self.file_id("trips/Map.txt")?, old.id);
        fs::write(self.local.join("trips/Map.txt"), "edited during move")?;
        fs::rename(self.local.join("trips"), self.local.join("Trips"))?;
        self.sync(Mode::TwoWay).await?;
        assert_eq!(
            fs::read(self.storage.join("Trips/Map.txt"))?,
            b"edited during move"
        );
        self.engine
            .cloud
            .json(
                Method::PUT,
                &format!("files/{}", old.id),
                Some(json!({"name":"Atlas.txt"})),
            )
            .await?;
        self.sync(Mode::TwoWay).await?;
        assert!(!self.local.join("Trips/Map.txt").exists());
        fs::write(self.local.join("Trips/Atlas.txt"), "concurrent local text")?;
        fs::write(self.storage.join("Trips/Atlas.txt"), "new cloud map")?;
        self.index().await?;
        self.sync(Mode::TwoWay).await?;
        assert_eq!(
            fs::read(self.local.join("Trips/Atlas.txt"))?,
            b"new cloud map"
        );
        let conflict = fs::read_dir(self.storage.join("Trips"))?
            .filter_map(Result::ok)
            .find(|e| e.file_name().to_string_lossy().contains("conflict"))
            .unwrap();
        assert_eq!(fs::read(conflict.path())?, b"concurrent local text");
        self.engine
            .cloud
            .json(Method::DELETE, &format!("files/{}", old.id), None)
            .await?;
        self.sync(Mode::TwoWay).await?;
        assert!(!self.local.join("Trips/Atlas.txt").exists());
        fs::remove_dir_all(self.local.join("Trips"))?;
        self.sync(Mode::TwoWay).await?;
        assert!(!self.storage.join("Trips").exists());
        Ok(())
    }
    async fn receive_and_retry(&mut self) -> Result<()> {
        fs::write(self.local.join("note"), "new local file")?;
        fs::write(self.directory.join("lose-receipt"), "")?;
        assert!(self.sync(Mode::TwoWay).await.is_err());
        assert_eq!(fs::read(self.storage.join("note"))?, b"new local file");
        let committed = self.head().await?;
        self.restart().await?;
        self.sync(Mode::TwoWay).await?;
        assert_eq!(self.head().await?, committed);
        fs::remove_dir_all(self.local.join("walk"))?;
        fs::write(self.local.join("note"), "private local edit")?;
        fs::write(self.local.join("extra"), "unsent addition")?;
        self.sync(Mode::Receive).await?;
        assert_eq!(self.head().await?, committed);
        assert_eq!(fs::read(self.local.join("note"))?, b"new local file");
        assert!(self.local.join("walk/empty").is_dir());
        let recovered = fs::read_dir(self.engine.state.directory.join("Recovered Files"))?
            .filter_map(Result::ok)
            .filter_map(|e| fs::read(e.path()).ok())
            .collect::<Vec<_>>();
        assert!(
            recovered.contains(&b"private local edit".to_vec())
                && recovered.contains(&b"unsent addition".to_vec())
        );
        // Switch mode during a paced download batch, with a local addition waiting.
        for i in 0..8 {
            fs::write(self.storage.join(format!("batch-{i}")), "cloud bytes")?;
        }
        self.index().await?;
        let before = self.head().await?;
        fs::write(self.local.join("queued"), "queued while switching")?;
        let control = self.engine.control.clone();
        let ticket = control.ticket();
        let stop = async {
            tokio::time::sleep(Duration::from_millis(240)).await;
            control.interrupt();
        };
        let settings = Settings::default();
        let (result, ()) = tokio::join!(self.engine.sync(&settings, ticket), stop);
        assert!(result.is_err());
        self.sync(Mode::Receive).await?;
        assert_eq!(self.head().await?, before);
        assert!(!self.storage.join("queued").exists());
        assert_eq!(fs::read(self.local.join("batch-7"))?, b"cloud bytes");
        Ok(())
    }
    async fn switch_during_upload(&mut self) -> Result<()> {
        fs::write(self.local.join("first-queued"), "sent")?;
        fs::write(self.local.join("second-queued"), "still local")?;
        fs::write(self.directory.join("hold-receipt"), "")?;
        let control = self.engine.control.clone();
        let ticket = control.ticket();
        let directory = &self.directory;
        let change_mode = async {
            tokio::time::timeout(Duration::from_secs(8), async {
                while !directory.join("upload-committed").exists() {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
            })
            .await?;
            control.interrupt();
            fs::write(directory.join("release-receipt"), "")?;
            Ok::<_, anyhow::Error>(())
        };
        let settings = Settings::default();
        let (run, changed) = tokio::join!(self.engine.sync(&settings, ticket), change_mode);
        changed?;
        assert!(run.is_err());
        let committed = self.head().await?;
        self.sync(Mode::Receive).await?;
        assert_eq!(self.head().await?, committed);
        assert_eq!(fs::read(self.storage.join("first-queued"))?, b"sent");
        assert!(!self.storage.join("second-queued").exists());
        Ok(())
    }

    async fn unsafe_roots(&mut self) -> Result<()> {
        let before = self.inventory().await?;
        // Keep the exact same directory and marker while substituting just
        // the saved device evidence. The filesystem guard must independently fail.
        let original = self.engine.pair.root.clone();
        let mut replacement = serde_json::to_value(&original)?;
        replacement["filesystem"] = json!("unmounted fixture device");
        self.engine.pair.root = serde_json::from_value(replacement)?;
        assert!(self.sync(Mode::TwoWay).await.is_err());
        assert_eq!(self.inventory().await?, before);
        self.engine.pair.root = original;
        let trash = self.directory.join("Trash/files");
        fs::create_dir_all(&trash)?;
        let moved = trash.join("original-root");
        fs::rename(&self.local, &moved)?;
        assert!(self.sync(Mode::TwoWay).await.is_err());
        assert_eq!(self.inventory().await?, before);
        fs::create_dir(&self.local)?;
        assert!(self.sync(Mode::TwoWay).await.is_err());
        assert_eq!(self.inventory().await?, before);
        fs::remove_dir(&self.local)?;
        fs::rename(&moved, &self.local)?;
        let root = self.engine.pair.root.clone();
        assert!(
            root.scan_checked(|| {
                fs::rename(&self.local, &moved)?;
                fs::create_dir(&self.local)?;
                Ok(())
            })
            .is_err()
        );
        assert!(self.sync(Mode::TwoWay).await.is_err());
        assert_eq!(self.inventory().await?, before);
        fs::remove_dir(&self.local)?;
        fs::rename(&moved, &self.local)?;
        fs::remove_dir(self.local.join("album-0"))?;
        symlink(&self.storage, self.local.join("bad-link"))?;
        assert!(self.sync(Mode::TwoWay).await.is_err());
        assert_eq!(self.inventory().await?, before);
        fs::remove_file(self.local.join("bad-link"))?;
        fs::create_dir(self.local.join("album-0"))?;
        // The unprivileged run verifies actual EACCES for both the root and
        // a child encountered partway through enumeration.
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        if fs::metadata(&self.local)?.uid() != 0 {
            for path in [self.local.clone(), self.local.join("walk")] {
                let original = fs::metadata(&path)?.permissions();
                fs::set_permissions(&path, fs::Permissions::from_mode(0o000))?;
                let result = self.sync(Mode::TwoWay).await;
                fs::set_permissions(path, original)?;
                assert!(result.is_err());
                assert_eq!(self.inventory().await?, before);
            }
        }
        if std::env::var("ALTUS_MOUNT_TEST")?.as_str() == "1" {
            let path = self.directory.join("mountpoint");
            let state = State::open(&self.directory.join("mount-state"))?;
            let pair = Pair {
                root: Root::pair(&path, &state.directory)?,
                ..self.engine.pair.clone()
            };
            let mut cloud = Cloud::new(&pair.address, self.keys.clone())?;
            cloud.renew(pair.owner).await?;
            let mut mounted = Engine::new(cloud, state, pair, Control::default(), |_| {})?;
            mounted.sync(&Settings::default(), 0).await?;
            assert!(path.join("note").is_file());
            fs::create_dir_all(path.join("offline/nested"))?;
            fs::write(path.join("offline/nested/keep"), "external drive edit")?;
            mounted
                .sync(
                    &Settings {
                        mode: Mode::Receive,
                        ..Default::default()
                    },
                    0,
                )
                .await?;
            let recovered = fs::read_dir(mounted.state.directory.join("Recovered Files"))?
                .collect::<std::io::Result<Vec<_>>>()?;
            assert!(recovered.iter().any(|entry| {
                fs::read(entry.path().join("nested/keep")).ok().as_deref()
                    == Some(b"external drive edit")
            }));
            assert_eq!(self.inventory().await?, before);
            assert!(Command::new("umount").arg(&path).status()?.success());
            assert_eq!(fs::read_dir(path)?.count(), 0);
            assert!(mounted.sync(&Settings::default(), 0).await.is_err());
            assert_eq!(self.inventory().await?, before);
        }
        let overflow =
            notify::Event::new(notify::EventKind::Other).set_flag(notify::event::Flag::Rescan);
        let (wake, mut requests) = tokio::sync::mpsc::channel(1);
        watch::dispatch(Ok(overflow), &wake);
        assert!(requests.try_recv().is_ok());
        fs::remove_file(self.local.join("note"))?;
        self.sync(Mode::Receive).await?;
        assert_eq!(fs::read(self.local.join("note"))?, b"new local file");
        assert_eq!(self.inventory().await?, before);
        Ok(())
    }
    async fn authentication(&mut self) -> Result<()> {
        // Force cookie expiry without dropping the account token, then queue an edit.
        self.engine
            .cloud
            .json(Method::POST, "auth/logout", None)
            .await?;
        fs::write(self.local.join("renewed"), "after expiry")?;
        self.keys.locked.store(true, Ordering::SeqCst);
        assert!(self.sync(Mode::TwoWay).await.is_err());
        assert!(self.engine.state.pair()?.is_some());
        assert!(!self.storage.join("renewed").exists());
        self.keys.locked.store(false, Ordering::SeqCst);
        self.sync(Mode::TwoWay).await?;
        assert_eq!(fs::read(self.storage.join("renewed"))?, b"after expiry");
        let setup = self
            .engine
            .cloud
            .json(Method::POST, "user/totp/setup", None)
            .await?;
        let generate_code = r#"
            $GLOBALS['OHCRUD'] = true;
            require $argv[1];
            echo OTPHP\TOTP::createFromSecret($argv[2])->now();
        "#;
        let code = Command::new("php")
            .args(["-r", generate_code])
            .arg(self.directory.join("public/vendor/autoload.php"))
            .arg(setup["secret"].as_str().unwrap())
            .output()?;
        assert!(code.status.success());
        let code = String::from_utf8(code.stdout)?;
        self.engine
            .cloud
            .json(Method::POST, "user/totp/verify", Some(json!({"code":code})))
            .await?;
        let mut fresh = Cloud::new(&self.engine.pair.address, self.keys.clone())?;
        assert!(matches!(fresh.login("user", "user").await?, Login::Code));
        assert!(matches!(fresh.verify(&code).await?, Login::Authorized(..)));
        let owner = self.engine.pair.owner;
        fresh.forget(owner)?;
        assert!(fresh.renew(owner).await.is_err());
        assert!(self.engine.state.pair()?.is_some());
        assert!(self.local.join("renewed").is_file());
        Ok(())
    }
}

#[tokio::test]
#[ignore = "Run python3 tests/fixture.py to start a disposable HTTPS PHP server"]
async fn shared_library() -> Result<()> {
    let mut fixture = Fixture::start().await.context("setup")?;
    fixture
        .initial_download()
        .await
        .context("paginated first sync and interrupted attachment")?;
    fixture
        .mutations()
        .await
        .context("two-way reconciliation")?;
    fixture
        .receive_and_retry()
        .await
        .context("receive-only and lost write receipt")?;
    fixture
        .switch_during_upload()
        .await
        .context("mode change during a committed upload")?;
    fixture.unsafe_roots().await.context("root safety")?;
    fixture
        .authentication()
        .await
        .context("session renewal and TOTP")?;
    Ok(())
}
