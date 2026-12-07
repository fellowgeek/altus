use altus_sync::cloud::Credentials;
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

pub struct TokenFile(PathBuf);

#[derive(Deserialize, Serialize)]
struct Credential {
    account: String,
    token: String,
}

impl TokenFile {
    pub fn new(directory: &Path) -> Self {
        Self(directory.join("credential.json"))
    }

    fn read(&self) -> Result<Option<Credential>> {
        let file = match OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&self.0)
        {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error).context("Could not open the saved Altus token."),
        };
        let metadata = file.metadata()?;
        ensure!(
            metadata.is_file() && metadata.permissions().mode() & 0o777 == 0o600,
            "The Altus credential must be a regular file with permissions 0600."
        );
        let mut bytes = Vec::new();
        file.take(8192).read_to_end(&mut bytes)?;
        Ok(Some(serde_json::from_slice(&bytes).map_err(|_| {
            anyhow::anyhow!("Could not read the saved Altus token. Run setup again.")
        })?))
    }
}

impl Credentials for TokenFile {
    fn get(&self, account: &str) -> Result<String> {
        self.read()?
            .filter(|saved| saved.account == account)
            .map(|saved| saved.token)
            .context("The paired account has no saved token. Run setup again.")
    }

    fn set(&self, account: &str, token: &str) -> Result<()> {
        let mut file = tempfile::NamedTempFile::new_in(self.0.parent().unwrap())?;
        serde_json::to_writer(
            &mut file,
            &Credential {
                account: account.into(),
                token: token.into(),
            },
        )?;
        file.flush()?;
        file.as_file().sync_all()?;
        file.persist(&self.0)?;
        Ok(())
    }

    fn remove(&self, account: &str) -> Result<()> {
        if let Some(saved) = self.read()? {
            ensure!(
                saved.account == account,
                "The saved token belongs to a different account."
            );
            fs::remove_file(&self.0)?;
        }
        Ok(())
    }
}
