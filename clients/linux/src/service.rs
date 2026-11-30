//! GTK sends commands to one worker. The generation fence stops queued writes
//! immediately, while the worker finishes observing any request already sent.
//! Mode changes are acknowledged only after that request has settled.
use altus_sync::{
    cloud::{Cloud, Login, SecretService},
    disk::Root,
    engine::{Control, Engine},
    state::{Mode, Pair, Settings, State},
    watch,
};
use anyhow::{Context, Result, ensure};
use directories::BaseDirs;
use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio::{
    sync::{mpsc, watch as channel},
    time::Instant,
};

#[derive(Clone, Debug, Default)]
pub struct View {
    pub pair: Option<Pair>,
    pub settings: Settings,
    pub message: String,
    pub challenge: bool,
    pub autostart: bool,
    pub busy_auth: bool,
    pub sign_ins: u64,
}
pub enum Command {
    Login {
        address: String,
        root: PathBuf,
        user: String,
        password: String,
    },
    Code(String),
    CancelLogin,
    Mode(Mode),
    Downloads(usize),
    Pause,
    Sync,
    Autostart(bool),
    Disconnect,
    Quit,
}
#[derive(Clone)]
pub struct Sender {
    tx: mpsc::UnboundedSender<(u64, Command)>,
    control: Control,
}
impl Sender {
    pub fn send(&self, cmd: Command) {
        let generation = self.control.interrupt();
        let _ = self.tx.send((generation, cmd));
    }
}
pub fn launch(runtime: &tokio::runtime::Runtime) -> (Sender, channel::Receiver<View>) {
    let (tx, rx) = mpsc::unbounded_channel();
    let (updates, view) = channel::channel(View {
        message: "Opening Altus…".into(),
        ..Default::default()
    });
    let control = Control::default();
    let worker_control = control.clone();
    // SQLite and Secret Service stay on a single worker thread. Network and
    // tray IO continue on Tokio while GTK services the desktop session.
    let handle = runtime.handle().clone();
    runtime.spawn_blocking(move || {
        handle.block_on(async move {
            if let Err(e) = run(rx, worker_control, &updates).await {
                log::error!("Could not open Altus settings. {e:#}");
                updates
                    .send_modify(|v| v.message = format!("Could not open Altus settings. {e:#}"));
            }
        })
    });
    (Sender { tx, control }, view)
}
struct Worker<'a> {
    database: State,
    engine: Option<Engine>,
    pending: Option<(Cloud, PathBuf)>,
    control: Control,
    updates: &'a channel::Sender<View>,
    autostart: PathBuf,
    watcher: Option<notify::RecommendedWatcher>,
    wake: mpsc::Sender<()>,
}
impl Worker<'_> {
    fn message(&self, message: impl Into<String>) {
        let message = message.into();
        if self.updates.borrow().message != message {
            log::info!("{message}");
        }
        self.updates.send_modify(|v| v.message = message);
    }
    fn error(&self, error: &anyhow::Error) {
        let message = format!("{error:#}");
        log::error!("{message}");
        self.updates.send_modify(|v| v.message = message);
    }
    fn publish(&self) -> Result<()> {
        let pair = self.database.pair()?;
        let settings = self.database.settings()?;
        self.updates.send_modify(|v| {
            v.pair = pair;
            v.settings = settings;
            v.autostart = self.autostart.is_file();
            v.challenge = self.pending.is_some();
        });
        Ok(())
    }
    fn engine(&mut self, pair: Pair, cloud: Cloud) -> Result<()> {
        let status = self.updates.clone();
        let state = State::open(&self.database.directory)?;
        self.watcher = None;
        self.engine = Some(Engine::new(
            cloud,
            state,
            pair,
            self.control.clone(),
            move |message| {
                status.send_modify(|v| v.message = message);
            },
        )?);
        Ok(())
    }
    async fn finish_login(&mut self, cloud: Cloud, root: PathBuf, result: Login) -> Result<()> {
        match result {
            Login::Code => {
                self.pending = Some((cloud, root));
                self.message("Enter the current code from your authenticator.");
            }
            Login::Authorized(owner, token) => {
                let existing = self.database.pair()?;
                let page = cloud.page(0, None).await?;
                ensure!(
                    page.owner == owner && !page.epoch.is_empty(),
                    "This account cannot read the shared desktop inventory."
                );
                let pair = if let Some(pair) = existing {
                    ensure!(
                        pair.owner == owner && pair.address == cloud.address(),
                        "Use the account and server paired with this folder."
                    );
                    ensure!(
                        self.database.head()?.1 == page.epoch,
                        "This server now hosts a different library. Disconnect before pairing it."
                    );
                    cloud.save(owner, &token)?;
                    pair
                } else {
                    let root = Root::pair(&root, &self.database.directory)?;
                    let pair = Pair {
                        address: cloud.address().into(),
                        owner,
                        root,
                    };
                    if let Err(error) = cloud.save(owner, &token) {
                        let _ = pair.root.unmark();
                        return Err(error);
                    }
                    if let Err(error) = self.database.set_pair(&pair, &page.epoch) {
                        let _ = cloud.forget(owner);
                        let _ = pair.root.unmark();
                        return Err(error);
                    }
                    pair
                };
                self.engine(pair, cloud)?;
                self.updates.send_modify(|view| view.sign_ins += 1);
                self.message("Connected. Checking the library…");
            }
        }
        Ok(())
    }
    async fn command(&mut self, cmd: Command) -> Result<()> {
        let mut settings = self.database.settings()?;
        match cmd {
            Command::Login {
                address,
                root,
                user,
                password,
            } => {
                self.pending = None;
                if let Some(pair) = self.database.pair()? {
                    ensure!(
                        Cloud::new(&address, Arc::new(SecretService))?.address() == pair.address,
                        "Use the paired server to renew this connection."
                    );
                } else {
                    Root::empty(&root, &self.database.directory)?;
                }
                let mut cloud = Cloud::new(&address, Arc::new(SecretService))?;
                let login = cloud.login(&user, &password).await?;
                self.finish_login(cloud, root, login).await?;
            }
            Command::Code(code) => {
                let (mut cloud, root) = self
                    .pending
                    .take()
                    .context("Sign in again to start an authenticator challenge.")?;
                match cloud.verify(code.trim()).await {
                    Ok(login) => self.finish_login(cloud, root, login).await?,
                    Err(e) => {
                        self.pending = Some((cloud, root));
                        return Err(e);
                    }
                }
            }
            Command::CancelLogin => {
                self.pending = None;
                self.message("Sign in to connect.");
            }
            Command::Mode(mode) => {
                settings.mode = mode;
                self.database.configure(&settings)?;
                log::info!("Sync mode set to {mode:?}");
            }
            Command::Downloads(count) => {
                settings.downloads = count;
                self.database.configure(&settings)?;
            }
            Command::Pause => {
                settings.paused = !settings.paused;
                self.database.configure(&settings)?;
            }
            Command::Autostart(enabled) => {
                if enabled {
                    install_autostart(&self.autostart)?;
                } else if self.autostart.exists() {
                    fs::remove_file(&self.autostart)?;
                }
            }
            Command::Disconnect => {
                if let Some(pair) = self.database.pair()? {
                    // If removal fails (for example a locked keyring), keep the
                    // pairing so the user can unlock it and retry disconnect.
                    let cloud = Cloud::new(&pair.address, Arc::new(SecretService))?;
                    cloud.forget(pair.owner)?;
                    self.database.disconnect()?;
                    let _ = pair.root.unmark();
                }
                self.pending = None;
                self.engine = None;
                self.watcher = None;
                self.message("Disconnected. Your files are still available.");
            }
            Command::Sync | Command::Quit => (),
        }
        Ok(())
    }
    async fn reconcile(&mut self, ticket: u64) -> Result<()> {
        let settings = self.database.settings()?;
        if settings.paused {
            self.message("Paused. Choose Resume to continue.");
            return Ok(());
        }
        if self.pending.is_some() {
            return Ok(());
        }
        let Some(engine) = self.engine.as_mut() else {
            return Ok(());
        };
        engine.pair.root.check()?;
        // Reattach after a mount returns. Periodic reconciliation also covers
        // sleeping machines, reconnects and systems that exhaust inotify watches.
        if self.watcher.is_none() {
            match watch::install(&engine.pair.root.path, self.wake.clone()) {
                Ok(watcher) => self.watcher = Some(watcher),
                Err(error) => log::warn!("File watcher unavailable. Polling for changes. {error}"),
            }
        }
        engine.sync(&settings, ticket).await?;
        self.message(if self.watcher.is_some() {
            "Up to date"
        } else {
            "Up to date · polling every 30 seconds (file watcher unavailable)"
        });
        Ok(())
    }
}
async fn run(
    mut commands: mpsc::UnboundedReceiver<(u64, Command)>,
    control: Control,
    updates: &channel::Sender<View>,
) -> Result<()> {
    let dirs = BaseDirs::new().context("A Linux home directory is required.")?;
    let directory = dirs
        .state_dir()
        .unwrap_or(dirs.data_local_dir())
        .join("altus-sync");
    crate::logging::init(&directory);
    let database = State::open(&directory)?;
    log::info!("Started Altus Sync {}", env!("CARGO_PKG_VERSION"));
    let (wake, mut events) = mpsc::channel(1);
    let mut worker = Worker {
        database,
        engine: None,
        pending: None,
        control: control.clone(),
        updates,
        autostart: dirs.config_dir().join("autostart/org.altus.Sync.desktop"),
        watcher: None,
        wake,
    };
    worker.publish()?;
    if let Some(pair) = worker.database.pair()? {
        let mut cloud = Cloud::new(&pair.address, Arc::new(SecretService))?;
        if let Err(error) = cloud.renew(pair.owner).await {
            worker.error(&error);
        }
        worker.engine(pair, cloud)?;
    } else {
        worker.message("Connect an empty folder to your shared library.");
    }
    worker.publish()?;
    let poll_interval = Duration::from_secs(30);
    let mut next = Instant::now();
    // A pass may use only settings the worker has already applied. A command
    // queued between waking and starting that pass invalidates its ticket.
    let mut applied_generation = 0;
    loop {
        tokio::select! {
            biased;
            command = commands.recv() => {
                let Some((generation, command)) = command else { break };
                if matches!(command, Command::Quit) { break; }
                if matches!(command, Command::Login { .. } | Command::Code(_)) {
                    updates.send_modify(|view| {
                        view.busy_auth = true;
                        view.message = "Signing in…".into();
                    });
                }
                let result = worker.command(command).await;
                applied_generation = generation;
                worker.publish()?;
                updates.send_modify(|view| view.busy_auth = false);
                next = match result {
                    Ok(()) => Instant::now(),
                    Err(error) => {
                        worker.error(&error);
                        Instant::now() + poll_interval
                    }
                };
            }
            _ = tokio::time::sleep_until(next) => {
                if let Err(error) = worker.reconcile(applied_generation).await {
                    worker.watcher = None;
                    worker.error(&error);
                }
                next = Instant::now() + poll_interval;
            }
            Some(()) = events.recv() => {
                // Bound the debounce delay even during a continuous burst.
                next = next.min(Instant::now() + Duration::from_millis(450));
            }
        }
    }
    Ok(())
}
pub fn desktop_exec(executable: &Path) -> Result<String> {
    let value = executable
        .to_str()
        .context("Install Altus at a UTF-8 path.")?;
    ensure!(
        !value.chars().any(char::is_control),
        "Use an installation path without control characters."
    );
    let mut quoted = String::from("\"");
    for c in value.chars() {
        match c {
            '"' | '$' | '\\' | '\x60' => {
                quoted.push('\\');
                quoted.push(c)
            }
            '%' => quoted.push_str("%%"),
            _ => quoted.push(c),
        }
    }
    quoted.push('"');
    Ok(quoted.replace('\\', "\\\\"))
}
fn install_autostart(destination: &Path) -> Result<()> {
    let parent = destination.parent().unwrap();
    fs::create_dir_all(parent)?;
    let exec = desktop_exec(&std::env::current_exe()?)?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    use std::io::Write;
    write!(
        temp,
        "[Desktop Entry]\nType=Application\nName=Altus Sync\nIcon=org.altus.Sync\nExec={exec} --background\nTerminal=false\n"
    )?;
    temp.persist(destination)?;
    Ok(())
}
