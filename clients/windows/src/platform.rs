use altus_sync::cloud::Credentials;
use anyhow::{Context, Result};
use std::{
    ffi::{OsStr, OsString},
    fs::{File, OpenOptions},
    io,
    os::windows::{
        ffi::{OsStrExt, OsStringExt},
        fs::OpenOptionsExt,
    },
    path::{Path, PathBuf},
    ptr::{null, null_mut},
};
use windows_sys::Win32::{
    Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS},
    System::Registry::{
        HKEY, HKEY_CURRENT_USER, KEY_SET_VALUE, REG_OPTION_NON_VOLATILE, REG_SZ, RRF_RT_REG_SZ,
        RegCloseKey, RegCreateKeyExW, RegDeleteValueW, RegGetValueW, RegSetValueExW,
    },
};

const RUN_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const RUN_VALUE: &str = "AltusSync";

pub fn wide(value: impl AsRef<OsStr>) -> Vec<u16> {
    value.as_ref().encode_wide().chain(Some(0)).collect()
}

pub fn state_directory() -> Result<PathBuf> {
    let local =
        std::env::var_os("LOCALAPPDATA").context("Windows Local AppData is unavailable.")?;
    Ok(PathBuf::from(local).join("Altus Sync"))
}

pub fn lock(directory: &Path) -> Result<File> {
    altus_sync::disk::private_dir(directory)?;
    OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .share_mode(0)
        .open(directory.join("instance.lock"))
        .context("Altus Sync is already running or its settings are unavailable.")
}

pub struct Vault;

impl Vault {
    fn entry(account: &str) -> Result<keyring::Entry> {
        keyring::Entry::new("Altus Windows sync", account)
            .context("Windows Credential Manager could not open the Altus credential.")
    }
}

impl Credentials for Vault {
    fn get(&self, account: &str) -> Result<String> {
        Self::entry(account)?
            .get_password()
            .context("Windows Credential Manager could not read the Altus credential.")
    }

    fn set(&self, account: &str, token: &str) -> Result<()> {
        Self::entry(account)?
            .set_password(token)
            .context("Windows Credential Manager could not save the Altus credential.")
    }

    fn remove(&self, account: &str) -> Result<()> {
        match Self::entry(account)?.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(error) => Err(error)
                .context("Windows Credential Manager could not remove the Altus credential."),
        }
    }
}

fn startup_command() -> Result<OsString> {
    let mut command = OsString::from("\"");
    command.push(std::env::current_exe()?.as_os_str());
    command.push("\" --background");
    Ok(command)
}

pub fn starts_at_sign_in() -> bool {
    let Ok(command) = startup_command() else {
        return false;
    };
    let key = wide(RUN_KEY);
    let value = wide(RUN_VALUE);
    let mut length = 0;
    let result = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            key.as_ptr(),
            value.as_ptr(),
            RRF_RT_REG_SZ,
            null_mut(),
            null_mut(),
            &mut length,
        )
    };
    if result != ERROR_SUCCESS || !(2..=65536).contains(&length) {
        return false;
    }
    let mut buffer = vec![0u16; (length as usize).div_ceil(2)];
    let result = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            key.as_ptr(),
            value.as_ptr(),
            RRF_RT_REG_SZ,
            null_mut(),
            buffer.as_mut_ptr().cast(),
            &mut length,
        )
    };
    result == ERROR_SUCCESS
        && OsString::from_wide(
            &buffer[..buffer.iter().position(|&c| c == 0).unwrap_or(buffer.len())],
        ) == command
}

pub fn set_start_at_sign_in(enabled: bool) -> Result<()> {
    let command = wide(startup_command()?);
    let value = wide(RUN_VALUE);
    let mut key: HKEY = null_mut();
    status(unsafe {
        RegCreateKeyExW(
            HKEY_CURRENT_USER,
            wide(RUN_KEY).as_ptr(),
            0,
            null(),
            REG_OPTION_NON_VOLATILE,
            KEY_SET_VALUE,
            null(),
            &mut key,
            null_mut(),
        )
    })?;
    let result = unsafe {
        let result = if enabled {
            RegSetValueExW(
                key,
                value.as_ptr(),
                0,
                REG_SZ,
                command.as_ptr().cast(),
                (command.len() * 2) as u32,
            )
        } else {
            match RegDeleteValueW(key, value.as_ptr()) {
                ERROR_FILE_NOT_FOUND => ERROR_SUCCESS,
                result => result,
            }
        };
        RegCloseKey(key);
        result
    };
    status(result).context("Windows could not update the sign-in preference.")
}

fn status(code: u32) -> io::Result<()> {
    if code == ERROR_SUCCESS {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(code as i32))
    }
}
