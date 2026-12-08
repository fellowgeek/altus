//! One worker owns sync state and applies UI commands in order. The control
//! generation stops a pass before it can start another write on old settings.
use crate::platform::{self, Vault};
use altus_sync::{
    cloud::{Cloud, Http, Login},
    disk::Root,
    engine::{Control, Engine},
    state::{Mode, Pair, Settings, State},
    watch as filesystem,
};
use anyhow::{Context, Result, ensure};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
    thread,
    time::Duration,
};
use tokio::{
    sync::{mpsc, watch},
    time::Instant,
};

#[derive(Clone, Default)]
pub struct View {
    pub pair: Option<Pair>,
    pub settings: Settings,
    pub status: String,
    pub ready: bool,
    pub needs_login: bool,
    pub challenge: bool,
    pub busy_auth: bool,
    pub autostart: bool,
}

pub enum Command {
    SignIn {
        address: String,
        user: String,
        password: String,
        root: PathBuf,
        mode: Mode,
    },
    Verify(String),
    Back,
    Mode(Mode),
    Pause,
    Sync,
    Autostart(bool),
    Disconnect,
    Quit,
}

#[derive(Clone)]
pub struct Sender {
    out: mpsc::UnboundedSender<(u64, Command)>,
    control: Control,
}

impl Sender {
    pub fn send(&self, command: Command) {
        let _ = self.out.send((self.control.interrupt(), command));
    }
}

pub fn launch(directory: PathBuf) -> (Sender, watch::Receiver<View>, thread::JoinHandle<()>) {
    let (out, commands) = mpsc::unbounded_channel();
    let (updates, view) = watch::channel(View {
        status: "Opening Altus Sync…".into(),
        ..Default::default()
    });
    let control = Control::default();
    let worker_control = control.clone();
    let worker = thread::spawn(move || {
        let result = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(anyhow::Error::from)
            .and_then(|runtime| {
                runtime.block_on(run(&directory, commands, worker_control, &updates))
            });
        if let Err(error) = result {
            updates.send_modify(|view| {
                view.ready = false;
                view.status = format!("Could not open Altus Sync. {error:#}");
            });
        }
    });
    (Sender { out, control }, view, worker)
}

struct SignIn {
    cloud: Cloud,
    root: PathBuf,
    mode: Mode,
}

struct Worker<'a> {
    state: State,
    control: Control,
    updates: &'a watch::Sender<View>,
    engine: Option<Engine>,
    sign_in: Option<SignIn>,
    needs_login: bool,
    watcher: Option<notify::RecommendedWatcher>,
    wake: mpsc::Sender<()>,
}

impl Worker<'_> {
    fn status(&self, status: impl Into<String>) {
        self.updates.send_modify(|view| view.status = status.into());
    }

    fn publish(&self) -> Result<()> {
        let pair = self.state.pair()?;
        let settings = self.state.settings()?;
        self.updates.send_modify(|v| {
            v.pair = pair;
            v.settings = settings;
            v.needs_login = self.needs_login;
            v.challenge = self.sign_in.is_some();
            v.busy_auth = false;
            v.autostart = platform::starts_at_sign_in();
            v.ready = true;
        });
        Ok(())
    }

    fn start_engine(&mut self, cloud: Cloud, pair: Pair) -> Result<()> {
        let updates = self.updates.clone();
        self.engine = Some(Engine::new(
            cloud,
            State::open(&self.state.directory)?,
            pair,
            self.control.clone(),
            move |message| {
                updates.send_modify(|view| view.status = message);
            },
        )?);
        self.needs_login = false;
        self.watcher = None;
        Ok(())
    }

    async fn finish_login(&mut self, sign_in: SignIn, login: Login) -> Result<()> {
        match login {
            Login::Code => {
                self.sign_in = Some(sign_in);
                self.status("Enter the current six-digit code from your authenticator.");
            }
            Login::Authorized(owner, token) => {
                let settings = Settings {
                    mode: sign_in.mode,
                    ..self.state.settings()?
                };
                let pair = self
                    .state
                    .connect(&sign_in.cloud, &sign_in.root, owner, &token, &settings)
                    .await?;
                self.start_engine(sign_in.cloud, pair)?;
                self.status("Connected. Checking the library…");
            }
        }
        Ok(())
    }

    async fn command(&mut self, command: Command) -> Result<()> {
        let mut settings = self.state.settings()?;
        match command {
            Command::SignIn {
                address,
                user,
                password,
                root,
                mode,
            } => {
                self.sign_in = None;
                let mut cloud = Cloud::new(&address, Arc::new(Vault))?;
                if let Some(pair) = self.state.pair()? {
                    ensure!(
                        cloud.address() == pair.address,
                        "Use the server paired with this folder."
                    );
                } else {
                    Root::empty(&root, &self.state.directory)?;
                }
                let login = cloud.login(&user, &password).await?;
                self.finish_login(SignIn { cloud, root, mode }, login)
                    .await?;
            }
            Command::Verify(code) => {
                let mut sign_in = self
                    .sign_in
                    .take()
                    .context("Sign in again to request an authenticator code.")?;
                match sign_in.cloud.verify(&code).await {
                    Ok(login) => self.finish_login(sign_in, login).await?,
                    Err(error) => {
                        self.sign_in = Some(sign_in);
                        return Err(error);
                    }
                }
            }
            Command::Back => {
                self.sign_in = None;
                self.status("Sign in with your Altus account.");
            }
            Command::Mode(mode) => {
                settings.mode = mode;
                self.state.configure(&settings)?;
            }
            Command::Pause => {
                settings.paused = !settings.paused;
                self.state.configure(&settings)?;
            }
            Command::Autostart(enabled) => platform::set_start_at_sign_in(enabled)?,
            Command::Disconnect => {
                if let Some(pair) = self.state.pair()? {
                    let cloud = Cloud::new(&pair.address, Arc::new(Vault))?;
                    self.state.disconnect(&cloud, &pair)?;
                }
                self.engine = None;
                self.watcher = None;
                self.sign_in = None;
                self.needs_login = false;
                self.status("Disconnected. Your local files are available in File Explorer.");
            }
            Command::Sync | Command::Quit => (),
        }
        Ok(())
    }

    async fn reconcile(&mut self, ticket: u64) -> Result<()> {
        let settings = self.state.settings()?;
        if self.needs_login || self.sign_in.is_some() {
            return Ok(());
        }
        if settings.paused {
            self.status("Paused. Choose Resume to continue.");
            return Ok(());
        }
        let Some(engine) = &mut self.engine else {
            return Ok(());
        };
        engine.pair.root.check()?;
        if self.watcher.is_none() {
            self.watcher = filesystem::install(&engine.pair.root.path, self.wake.clone()).ok();
        }
        engine.sync(&settings, ticket).await?;
        self.status("Up to date");
        Ok(())
    }
}

async fn run(
    directory: &Path,
    mut commands: mpsc::UnboundedReceiver<(u64, Command)>,
    control: Control,
    updates: &watch::Sender<View>,
) -> Result<()> {
    let (wake, mut events) = mpsc::channel(1);
    let mut worker = Worker {
        state: State::open(directory)?,
        updates,
        control,
        wake,
        engine: None,
        sign_in: None,
        needs_login: false,
        watcher: None,
    };
    if let Some(pair) = worker.state.pair()? {
        let cloud = Cloud::new(&pair.address, Arc::new(Vault))?;
        worker.start_engine(cloud, pair)?;
        worker.status("Checking the library…");
    } else {
        worker.status("Choose an empty folder for this library.");
    }
    worker.publish()?;

    let poll = Duration::from_secs(30);
    let mut next = Instant::now();
    let mut generation = 0;
    loop {
        tokio::select! {
            biased;
            command = commands.recv() => {
                let Some((ticket, command)) = command else { break };
                if matches!(command, Command::Quit) { break; }
                if matches!(command, Command::SignIn { .. } | Command::Verify(_)) {
                    updates.send_modify(|view| {
                        view.status = "Signing in…".into();
                        view.busy_auth = true;
                    });
                }
                let result = worker.command(command).await;
                generation = ticket;
                if let Err(error) = &result {
                    worker.status(format!("{error:#}"));
                }
                worker.publish()?;
                next = if result.is_ok() { Instant::now() } else { Instant::now() + poll };
            }
            _ = tokio::time::sleep_until(next) => {
                if let Err(error) = worker.reconcile(generation).await
                    && worker.control.ticket() == generation
                {
                    worker.watcher = None;
                    if error.downcast_ref::<Http>().is_some_and(|http| matches!(http.0, 401 | 403))
                        || matches!(error.downcast_ref::<keyring::Error>(), Some(keyring::Error::NoEntry))
                    {
                        worker.needs_login = true;
                        worker.status("Sign in again to reconnect this folder.");
                        worker.publish()?;
                    } else {
                        worker.status(format!("{error:#}"));
                    }
                }
                next = Instant::now() + poll;
            }
            Some(()) = events.recv() => {
                next = next.min(Instant::now() + Duration::from_millis(450));
            }
        }
    }
    Ok(())
}
