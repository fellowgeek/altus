use anyhow::{Context, Result, ensure};
use std::{
    env, fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

const UNIT: &str = "altus-sync-cli.service";

pub fn available() -> bool {
    Path::new("/run/systemd/system").is_dir()
}

fn systemctl(args: &[&str]) -> Result<()> {
    let status = Command::new("systemctl")
        .arg("--user")
        .args(args)
        .status()
        .context("Could not run systemctl. A systemd user manager is required.")?;
    ensure!(
        status.success(),
        "systemctl --user {} failed ({status}).",
        args.join(" ")
    );
    Ok(())
}

fn unit_path(config: &Path) -> PathBuf {
    config.join("systemd/user").join(UNIT)
}

fn quote(path: &Path) -> Result<String> {
    let value = path
        .to_str()
        .context("Use UTF-8 paths for the Altus service.")?;
    ensure!(
        !value.chars().any(char::is_control),
        "Use paths without control characters for the Altus service."
    );
    let escaped = value
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('%', "%%");
    Ok(format!("\"{escaped}\""))
}

pub fn install(config: &Path, state: &Path) -> Result<()> {
    let destination = unit_path(config);
    let parent = destination.parent().unwrap();
    let executable = quote(&env::current_exe()?)?;
    let state_arg = quote(state)?;
    // The colon disables systemd's environment-variable substitution in paths.
    let unit = format!(
        "[Unit]\nDescription=Altus folder synchronization\n\n\
         [Service]\nType=exec\nExecStart=:{executable} --state-dir {state_arg} run\n\
         UMask=0077\nRestart=on-failure\nRestartSec=5s\n\n\
         [Install]\nWantedBy=default.target\n"
    );
    let manager = Command::new("systemctl")
        .args(["--user", "show", "--property=Version"])
        .stdout(Stdio::null())
        .status()
        .context("Could not run systemctl. A systemd user manager is required.")?;
    ensure!(
        manager.success(),
        "Open a login session as the sync user and retry, or use foreground mode."
    );
    let active = Command::new("systemctl")
        .args(["--user", "is-active", "--quiet", UNIT])
        .status()?;
    if !active.success() {
        // A foreground client must stop before the service takes over its state.
        drop(super::lock_state(state)?);
    }
    // geteuid takes no arguments and has no safety preconditions.
    let uid = unsafe { libc::geteuid() }.to_string();
    let linger = Command::new("loginctl")
        .args(["show-user", &uid, "--property=Linger", "--value"])
        .output()
        .context("Could not run loginctl. A systemd user manager is required.")?;
    if !linger.status.success() || linger.stdout.trim_ascii() != b"yes" {
        let enabled = Command::new("loginctl")
            .args(["enable-linger", &uid])
            .status()?;
        ensure!(
            enabled.success(),
            "Could not enable start at boot. Run sudo loginctl enable-linger \"$USER\" and retry."
        );
    }
    fs::create_dir_all(parent)?;
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    file.write_all(unit.as_bytes())?;
    file.persist(destination)?;
    systemctl(&["daemon-reload"])?;
    systemctl(&["enable", UNIT])?;
    systemctl(&["restart", UNIT])?;
    println!("Installed and started {UNIT} for this Linux user.");
    println!("Follow activity with journalctl --user -u {UNIT} -f.");
    Ok(())
}

pub fn uninstall(config: &Path) -> Result<()> {
    let destination = unit_path(config);
    if destination.exists() {
        systemctl(&["disable", "--now", UNIT])?;
        fs::remove_file(destination)?;
        systemctl(&["daemon-reload"])?;
    }
    println!("Altus service is uninstalled. The sync folder and pairing are still available.");
    Ok(())
}
