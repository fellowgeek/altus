mod credentials;
mod systemd;

use altus_sync::{
    cloud::{Cloud, Login},
    disk::{self, Root},
    engine::{Control, Engine},
    state::{Mode, Pair, Settings, State},
    watch,
};
use anyhow::{Context, Result, bail, ensure};
use credentials::TokenFile;
use directories::BaseDirs;
use std::{
    env,
    fs::{File, OpenOptions, TryLockError},
    io::{self, IsTerminal, Write},
    os::unix::fs::OpenOptionsExt,
    path::{self, Path},
    process::ExitCode,
    sync::Arc,
    time::Duration,
};
use tokio::{
    signal::unix::{SignalKind, signal},
    sync::{mpsc, oneshot},
    time::sleep,
};

const HELP: &str = "\
Usage: altus-sync-cli [--state-dir PATH] [COMMAND]

  setup                       Pair a folder or sign in again in a terminal
  run                         Sync continuously in the foreground
  sync                        Complete one reconciliation and exit
  status                      Show the paired server, folder, and sync mode
  mode two-way|receive-only    Set the mode while sync is stopped
  install-service             Start a systemd user service and enable it at boot
  uninstall-service           Stop and remove the systemd user service
  disconnect                  Remove the pairing and saved token
  --help                      Show this help
  --version                   Show the version

With no command, Altus opens setup in a terminal on first use and runs sync
after a pairing exists. The default state directory is
${XDG_STATE_HOME:-$HOME/.local/state}/altus-sync-cli.";

fn main() -> ExitCode {
    match execute() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("Altus Sync: {error:#}");
            ExitCode::FAILURE
        }
    }
}

fn execute() -> Result<()> {
    let mut args = env::args_os().skip(1).peekable();
    let directory = if args.next_if(|arg| arg == "--state-dir").is_some() {
        Some(path::absolute(
            args.next().context("--state-dir requires a path.")?,
        )?)
    } else {
        None
    };
    let command = args.next();
    let command = command
        .as_deref()
        .map(|arg| arg.to_str().context("Expected a command. See --help."))
        .transpose()?;
    let requested_mode = if command == Some("mode") {
        let value = args.next().context("Choose two-way or receive-only.")?;
        Some(parse_mode(value.to_str().unwrap_or_default())?)
    } else {
        None
    };
    ensure!(args.next().is_none(), "Unexpected arguments. See --help.");
    match command {
        Some("--help" | "-h") => {
            println!("{HELP}");
            return Ok(());
        }
        Some("--version" | "-V") => {
            println!("altus-sync-cli {}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
        None
        | Some(
            "setup" | "run" | "sync" | "status" | "mode" | "install-service" | "uninstall-service"
            | "disconnect",
        ) => (),
        Some(_) => bail!("Unknown command. See --help."),
    }

    let dirs = BaseDirs::new().context("A Linux home directory is required.")?;
    let directory = directory.unwrap_or_else(|| {
        dirs.state_dir()
            .unwrap_or(dirs.data_local_dir())
            .join("altus-sync-cli")
    });
    if command == Some("uninstall-service") {
        return systemd::uninstall(dirs.config_dir());
    }
    let mut state = State::open(&directory)?;
    match command {
        Some("status") => return status(&state),
        Some("install-service") => {
            paired(&state)?;
            return systemd::install(dirs.config_dir(), &directory);
        }
        _ => (),
    }

    let lock = lock_state(&directory)?;
    let pair = state.pair()?;
    let credentials = Arc::new(TokenFile::new(&directory));
    let command = match command {
        None if pair.is_none() && io::stdin().is_terminal() => "setup",
        None => "run",
        Some(command) => command,
    };
    match command {
        "setup" => {
            let first_time = pair.is_none();
            let install = runtime()?.block_on(setup(&mut state, pair, credentials))?;
            drop(state);
            drop(lock);
            if install {
                return systemd::install(dirs.config_dir(), &directory);
            }
            if first_time {
                println!("Run altus-sync-cli run to start syncing.");
            }
        }
        "mode" => {
            paired(&state)?;
            let mut settings = state.settings()?;
            settings.mode = requested_mode.unwrap();
            state.configure(&settings)?;
            println!("Sync mode is {}.", mode_name(settings.mode));
        }
        "disconnect" => {
            if let Some(pair) = pair {
                let cloud = Cloud::new(&pair.address, credentials)?;
                state.disconnect(&cloud, &pair)?;
            }
            println!("Disconnected. Your files are still available.");
        }
        _ => {
            let pair = pair.context("Run altus-sync-cli setup in a terminal first.")?;
            let cloud = Cloud::new(&pair.address, credentials)?;
            let control = Control::default();
            let one_pass = command == "sync";
            let settings = state.settings()?;
            let engine = Engine::new(cloud, state, pair, control, |_| {})?;
            runtime()?.block_on(run(engine, settings, one_pass))?;
        }
    }
    Ok(())
}

fn runtime() -> io::Result<tokio::runtime::Runtime> {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
}

fn lock_state(directory: &Path) -> Result<File> {
    disk::private_dir(directory)?;
    let lock = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(directory.join("sync.lock"))?;
    ensure!(
        lock.metadata()?.is_file(),
        "The Altus lock must be a regular file."
    );
    match lock.try_lock() {
        Ok(()) => Ok(lock),
        Err(TryLockError::WouldBlock) => bail!(
            "Other Altus work is active for this state directory. Stop the service or foreground client first."
        ),
        Err(TryLockError::Error(error)) => Err(error).context("Could not lock Altus state."),
    }
}

fn paired(state: &State) -> Result<Pair> {
    state
        .pair()?
        .context("Run altus-sync-cli setup in a terminal first.")
}

fn status(state: &State) -> Result<()> {
    if let Some(pair) = state.pair()? {
        println!("Server  {}", pair.address);
        println!("Folder  {:?}", pair.root.path);
        println!("Mode    {}", mode_name(state.settings()?.mode));
    } else {
        println!("No folder paired. Run altus-sync-cli setup in a terminal.");
    }
    Ok(())
}

fn mode_name(mode: Mode) -> &'static str {
    match mode {
        Mode::TwoWay => "two-way",
        Mode::Receive => "receive-only",
    }
}

fn parse_mode(value: &str) -> Result<Mode> {
    match value.trim() {
        "two-way" => Ok(Mode::TwoWay),
        "receive-only" => Ok(Mode::Receive),
        _ => bail!("Choose two-way or receive-only."),
    }
}

fn prompt(label: &str) -> Result<String> {
    print!("{label}");
    io::stdout().flush()?;
    let mut line = String::new();
    ensure!(io::stdin().read_line(&mut line)? > 0, "Setup cancelled.");
    Ok(line.trim_end_matches(['\r', '\n']).into())
}

async fn setup(state: &mut State, pair: Option<Pair>, credentials: Arc<TokenFile>) -> Result<bool> {
    ensure!(
        io::stdin().is_terminal(),
        "Setup requires an interactive terminal."
    );
    let mut settings = state.settings()?;
    let first_time = pair.is_none();
    let (address, root) = match pair {
        Some(pair) => {
            println!("Sign in again to {} with the paired account.", pair.address);
            (pair.address, pair.root.path)
        }
        None => {
            let address = prompt("Altus HTTPS server address: ")?;
            let folder = prompt("Path to an existing empty sync folder: ")?;
            let root = path::absolute(folder)?;
            Root::empty(&root, &state.directory)?;
            let mode = prompt("Sync mode (two-way or receive-only) [receive-only]: ")?;
            settings.mode = if mode.trim().is_empty() {
                Mode::Receive
            } else {
                parse_mode(&mode)?
            };
            (address, root)
        }
    };
    let mut cloud = Cloud::new(&address, credentials)?;
    let user = prompt("Username: ")?;
    let password = rpassword::prompt_password("Password: ")?;
    let login = cloud.login(user.trim(), &password).await?;
    drop(password);
    let login = match login {
        Login::Code => {
            let code = rpassword::prompt_password("Authenticator code: ")?;
            cloud.verify(code.trim()).await?
        }
        authorized => authorized,
    };
    let Login::Authorized(owner, token) = login else {
        bail!("Sign-in did not complete. Run setup again.");
    };
    state
        .connect(&cloud, &root, owner, &token, &settings)
        .await?;
    println!(
        "Connected to {} in {} mode.",
        cloud.address(),
        mode_name(settings.mode)
    );
    if first_time && systemd::available() {
        let answer = prompt("Install and start a systemd user service at boot? [y/N]: ")?;
        return Ok(matches!(
            answer.trim().to_ascii_lowercase().as_str(),
            "y" | "yes"
        ));
    }
    Ok(false)
}

struct StderrLog;
impl log::Log for StderrLog {
    fn enabled(&self, metadata: &log::Metadata<'_>) -> bool {
        matches!(
            metadata.target().split("::").next(),
            Some("altus_sync" | "altus_sync_cli")
        )
    }

    fn log(&self, record: &log::Record<'_>) {
        if self.enabled(record.metadata()) {
            eprintln!(
                "{} {}",
                record.level(),
                record.args().to_string().escape_debug()
            );
        }
    }

    fn flush(&self) {}
}

async fn run(mut engine: Engine, settings: Settings, one_pass: bool) -> Result<()> {
    log::set_logger(&StderrLog).expect("CLI logger is initialized once");
    log::set_max_level(log::LevelFilter::Info);
    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let (stop, mut stopped) = oneshot::channel();
    let control = engine.control.clone();
    let ticket = control.ticket();
    tokio::spawn(async move {
        tokio::select! {
            _ = terminate.recv() => (),
            _ = interrupt.recv() => (),
        }
        control.interrupt();
        let _ = stop.send(());
    });
    let (wake, mut events) = mpsc::channel(1);
    let mut watcher = None;
    let mut last_error = None;
    let mut up_to_date = false;
    log::info!(
        "Syncing {:?} with {}",
        engine.pair.root.path,
        engine.pair.address
    );
    loop {
        if engine.control.ticket() != ticket {
            break;
        }
        if !one_pass && watcher.is_none() && engine.pair.root.check().is_ok() {
            match watch::install(&engine.pair.root.path, wake.clone()) {
                Ok(installed) => watcher = Some(installed),
                Err(error) => log::warn!("File watcher unavailable. Polling for changes. {error}"),
            }
        }
        let result = engine.sync(&settings, ticket).await;
        if engine.control.ticket() != ticket {
            break;
        }
        if one_pass {
            result?;
            println!("Up to date.");
            return Ok(());
        }
        match result {
            Ok(()) => {
                if !up_to_date {
                    log::info!("Up to date.");
                    up_to_date = true;
                }
                last_error = None;
            }
            Err(error) => {
                let message = format!("{error:#}");
                if last_error.as_ref() != Some(&message) {
                    log::error!("{message} Retrying in 30 seconds.");
                    last_error = Some(message);
                }
                up_to_date = false;
                watcher = None;
                let _ = events.try_recv();
            }
        }
        tokio::select! {
            _ = &mut stopped => break,
            _ = sleep(Duration::from_secs(30)) => (),
            Some(()) = events.recv(), if watcher.is_some() => {
                tokio::select! {
                    _ = &mut stopped => break,
                    _ = sleep(Duration::from_millis(450)) => (),
                }
            }
        }
    }
    log::info!("Stopped Altus Sync.");
    Ok(())
}
