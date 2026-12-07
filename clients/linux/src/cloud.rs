//! Altus HTTP protocol. Cookies and CSRF values live only in this client.
//! Only a completed interactive login can supply the saved account token.
use anyhow::{Context, Result, bail, ensure};
use futures_util::{StreamExt, TryStreamExt};
use reqwest::{Client, Method, RequestBuilder, Response, Url, header, multipart};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{fs::File, sync::Arc, time::Duration};
use tokio::io::AsyncWriteExt;
use tokio_util::io::ReaderStream;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Item {
    pub revision: i64,
    pub kind: String,
    pub id: i64,
    pub path: String,
    pub size: u64,
    pub active: i64,
}
impl Item {
    pub fn key(&self) -> String {
        format!("{}-{}", self.kind, self.id)
    }
    pub fn folder(&self) -> bool {
        self.kind == "folder"
    }
    pub fn route(&self) -> String {
        format!(
            "{}/{}",
            if self.folder() { "folders" } else { "files" },
            self.id
        )
    }
}

#[derive(Deserialize)]
pub struct Page {
    pub epoch: String,
    pub owner: i64,
    pub until: i64,
    pub items: Vec<Item>,
}

#[derive(Debug, thiserror::Error)]
#[error("{1} (HTTP {0})")]
pub struct Http(pub u16, &'static str);

pub trait Credentials: Send + Sync {
    fn get(&self, account: &str) -> Result<String>;
    fn set(&self, account: &str, token: &str) -> Result<()>;
    fn remove(&self, account: &str) -> Result<()>;
}
#[cfg(feature = "desktop")]
pub struct SecretService;
#[cfg(feature = "desktop")]
fn entry(account: &str) -> Result<keyring::Entry> {
    keyring::Entry::new("Altus Linux sync", account)
        .context("Start and unlock your desktop keyring, then retry.")
}
#[cfg(feature = "desktop")]
const UNLOCK: &str =
    "Unlock your desktop keyring and retry. If the saved token is missing, sign in again.";
#[cfg(feature = "desktop")]
impl Credentials for SecretService {
    fn get(&self, account: &str) -> Result<String> {
        entry(account)?
            .get_password()
            .map_err(|_| anyhow::anyhow!(UNLOCK))
    }
    fn set(&self, account: &str, token: &str) -> Result<()> {
        entry(account)?
            .set_password(token)
            .map_err(|_| anyhow::anyhow!(UNLOCK))
    }
    fn remove(&self, account: &str) -> Result<()> {
        match entry(account)?.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(_) => bail!(UNLOCK),
        }
    }
}
pub enum Login {
    Code,
    Authorized(i64, String),
}

pub struct Cloud {
    server: Url,
    client: Client,
    csrf: String,
    credentials: Arc<dyn Credentials>,
}
impl Cloud {
    pub fn new(address: &str, credentials: Arc<dyn Credentials>) -> Result<Self> {
        let mut server = Url::parse(address.trim())
            .context("Enter the full HTTPS address of your Altus server.")?;
        ensure!(
            server.scheme() == "https"
                && server.host().is_some()
                && server.username().is_empty()
                && server.password().is_none()
                && server.query().is_none()
                && server.fragment().is_none(),
            "Enter an HTTPS server address without credentials, a query, or a fragment."
        );
        if !server.path().ends_with('/') {
            server.path_segments_mut().unwrap().push("");
        }
        let client = Client::builder()
            .cookie_store(true)
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(12))
            .read_timeout(Duration::from_secs(60))
            .build()?;
        Ok(Self {
            server,
            client,
            csrf: String::new(),
            credentials,
        })
    }
    pub fn address(&self) -> &str {
        self.server.as_str()
    }
    fn account(&self, owner: i64) -> String {
        format!("{}#{}", self.server, owner)
    }
    pub fn save(&self, owner: i64, token: &str) -> Result<()> {
        self.credentials.set(&self.account(owner), token)
    }
    pub fn forget(&self, owner: i64) -> Result<()> {
        self.credentials.remove(&self.account(owner))
    }
    fn request(&self, method: Method, path: &str) -> Result<RequestBuilder> {
        Ok(self
            .client
            .request(method, self.server.join(&format!("api/v1/{path}"))?)
            .header(header::ACCEPT, "application/json")
            .header("X-CSRF-Token", &self.csrf))
    }
    async fn reply(response: Response) -> Result<(Value, Option<i64>)> {
        let code = response.status().as_u16();
        if code != 200 {
            let message = match code {
                401 => "Sign in again to authorize this account",
                403 => "Session or permission denied",
                412 => "Cloud revision changed. Refreshing the inventory",
                429 => "Too many attempts. Wait and retry",
                413 => "The server upload limit is too small for this file",
                _ => "Altus rejected the request. Check the address, server settings and filename",
            };
            return Err(Http(code, message).into());
        }
        let cursor = response
            .headers()
            .get("X-Altus-Cursor")
            .and_then(|v| v.to_str().ok()?.parse().ok());
        let mut envelope: Value = response
            .json()
            .await
            .context("Check the HTTPS address. Expected an Altus API response.")?;
        ensure!(
            envelope["success"] != false && envelope["data"].is_object(),
            "The Altus server could not complete this request."
        );
        Ok((envelope["data"].take(), cursor))
    }
    pub async fn json(&self, method: Method, path: &str, body: Option<Value>) -> Result<Value> {
        let mut request = self.request(method, path)?;
        if let Some(value) = body {
            request = request.json(&value);
        }
        Ok(Self::reply(request.send().await?).await?.0)
    }
    fn session(&mut self, data: &Value) -> Result<()> {
        self.csrf = data["csrf_token"]
            .as_str()
            .filter(|v| !v.is_empty())
            .context("Check the server address. Altus did not return a session.")?
            .into();
        Ok(())
    }
    pub async fn login(&mut self, user: &str, password: &str) -> Result<Login> {
        let data = self
            .json(Method::GET, "auth/csrfToken", None)
            .await
            .context(
                "Could not reach Altus. Check the HTTPS address, certificate and connection.",
            )?;
        self.session(&data)?;
        self.interactive(
            "auth/login",
            json!({"username":user,"password":password,"request_api_token":true}),
        )
        .await
    }
    pub async fn verify(&mut self, code: &str) -> Result<Login> {
        self.interactive("auth/verify", json!({"code":code,"request_api_token":true}))
            .await
    }
    async fn interactive(&mut self, path: &str, body: Value) -> Result<Login> {
        let data = match self.json(Method::POST, path, Some(body)).await {
            Err(e) if e.downcast_ref::<Http>().is_some_and(|v| v.0 == 401) => {
                if path == "auth/verify" {
                    bail!("Enter a current authenticator code and try again.")
                }
                bail!("Check the username and password and try again.")
            }
            other => other?,
        };
        self.session(&data)?;
        if data["totp_required"] == true {
            return Ok(Login::Code);
        }
        let owner = data["user"]["id"]
            .as_i64()
            .context("Missing signed-in account.")?;
        let token = data["api_token"]
            .as_str()
            .filter(|t| t.len() == 80)
            .context("Check that this account has an enabled ohCRUD API token.")?;
        Ok(Login::Authorized(owner, token.into()))
    }
    pub async fn renew(&mut self, owner: i64) -> Result<()> {
        let token = self.credentials.get(&self.account(owner))?;
        // A new cookie jar prevents an expired session from accompanying token login.
        let fresh = Self::new(self.address(), self.credentials.clone())?;
        let request = fresh
            .client
            .post(fresh.server.join("api/v1/auth/login")?)
            .header("Token", token);
        let (data, _) = Self::reply(request.send().await?).await?;
        ensure!(
            data["user"]["id"] == owner,
            "Sign in with the account paired to this folder."
        );
        *self = fresh;
        self.session(&data)
    }
    pub async fn page(&self, after: i64, until: Option<i64>) -> Result<Page> {
        let mut path = format!("desktop/?after={after}");
        if let Some(end) = until {
            path.push_str(&format!("&until={end}"));
        }
        Ok(serde_json::from_value(
            self.json(Method::GET, &path, None).await?,
        )?)
    }
    fn conditional(
        &self,
        method: Method,
        path: &str,
        cursor: i64,
        epoch: &str,
    ) -> Result<RequestBuilder> {
        Ok(self
            .request(method, path)?
            .header("X-Altus-Cursor", cursor)
            .header("X-Altus-Epoch", epoch))
    }
    pub async fn mutate(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        cursor: i64,
        epoch: &str,
    ) -> Result<(Value, i64)> {
        let mut req = self.conditional(method, path, cursor, epoch)?;
        if let Some(value) = body {
            req = req.json(&value);
        }
        let (data, rev) = Self::reply(req.send().await?).await?;
        Ok((
            data,
            rev.context("Missing write receipt. Refreshing the inventory.")?,
        ))
    }
    pub async fn upload(
        &self,
        source: File,
        item: Upload<'_>,
        cursor: i64,
        epoch: &str,
        mut progress: impl FnMut(u64) + Send + 'static,
    ) -> Result<(i64, i64)> {
        let size = source.metadata()?.len();
        let mut sent = 0;
        let chunks =
            ReaderStream::new(tokio::fs::File::from_std(source)).inspect_ok(move |chunk| {
                sent += chunk.len() as u64;
                progress(sent);
            });
        let body = reqwest::Body::wrap_stream(chunks);
        let part = multipart::Part::stream_with_length(body, size)
            .file_name(item.name.to_owned())
            .mime_str("application/octet-stream")?;
        let form = multipart::Form::new()
            .percent_encode_noop()
            .text("folder_id", item.parent.to_string())
            .text(
                "conflict",
                if item.overwrite {
                    "overwrite"
                } else {
                    "cancel"
                },
            )
            .part("file", part);
        let (data, rev) = Self::reply(
            self.conditional(Method::POST, "files/upload", cursor, epoch)?
                .multipart(form)
                .send()
                .await?,
        )
        .await?;
        Ok((
            data["file"]["id"]
                .as_i64()
                .context("Missing file receipt.")?,
            rev.context("Missing revision receipt.")?,
        ))
    }
    pub async fn download(
        &self,
        item: &Item,
        epoch: &str,
        file: File,
        mut progress: impl FnMut(u64) -> Result<()>,
    ) -> Result<()> {
        let res = self
            .request(Method::GET, &format!("files/{}/download", item.id))?
            .header("X-Altus-Revision", item.revision)
            .header("X-Altus-Epoch", epoch)
            .send()
            .await?;
        if res.status() != 200 {
            return Err(Http(
                res.status().as_u16(),
                "Download interrupted or revision changed",
            )
            .into());
        }
        ensure!(
            res.headers()
                .get(header::CONTENT_DISPOSITION)
                .and_then(|v| v.to_str().ok())
                .is_some_and(|s| s.starts_with("attachment")),
            "Expected an Altus file attachment."
        );
        let mut stream = res.bytes_stream();
        let mut target = tokio::fs::File::from_std(file);
        let mut written = 0;
        while let Some(chunk) = stream.next().await {
            let chunk = chunk?;
            written += chunk.len() as u64;
            ensure!(written <= item.size, "Download size changed.");
            target.write_all(&chunk).await?;
            progress(written)?;
        }
        ensure!(
            written == item.size,
            "Incomplete download. It will be retried."
        );
        target.flush().await?;
        target.sync_all().await?;
        Ok(())
    }
}
pub struct Upload<'a> {
    pub name: &'a str,
    pub parent: i64,
    pub overwrite: bool,
}
