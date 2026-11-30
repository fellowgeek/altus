//! Each feed page and its cursor commit in one SQLite transaction. Remote
//! inventory and installed baselines are independent so hydration can resume.
use crate::{
    cloud::{Cloud, Item},
    disk::{self, Root, Stamp},
};
use anyhow::{Result, ensure};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

#[derive(Clone, Copy, Default, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum Mode {
    #[default]
    TwoWay,
    Receive,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Pair {
    pub owner: i64,
    pub address: String,
    pub root: Root,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Settings {
    pub mode: Mode,
    pub downloads: usize,
    pub paused: bool,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            mode: Mode::TwoWay,
            downloads: 2,
            paused: false,
        }
    }
}
#[derive(Clone, Serialize, Deserialize)]
pub struct Base {
    pub item: Item,
    pub stamp: Stamp,
}
pub struct State {
    db: Connection,
    pub directory: PathBuf,
}
fn put(conn: &Connection, bucket: &str, key: &str, value: &impl Serialize) -> Result<()> {
    conn.execute(
        "INSERT OR REPLACE INTO records(bucket,key,value) VALUES (?,?,?)",
        params![bucket, key, serde_json::to_string(value)?],
    )?;
    Ok(())
}
impl State {
    pub fn open(directory: &Path) -> Result<Self> {
        disk::private_dir(directory)?;
        let db = Connection::open(directory.join("sync.sqlite3"))?;
        db.execute_batch(
            "PRAGMA synchronous=FULL;
             CREATE TABLE IF NOT EXISTS records (
                 bucket TEXT NOT NULL,
                 key TEXT NOT NULL,
                 value TEXT NOT NULL,
                 PRIMARY KEY(bucket, key)
             ) WITHOUT ROWID;",
        )?;
        Ok(Self {
            db,
            directory: directory.into(),
        })
    }
    fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>> {
        let data: Option<String> = self
            .db
            .query_row(
                "SELECT value FROM records WHERE bucket='config' AND key=?",
                [key],
                |r| r.get(0),
            )
            .optional()?;
        Ok(data.map(|s| serde_json::from_str(&s)).transpose()?)
    }
    pub fn pair(&self) -> Result<Option<Pair>> {
        self.get("pair")
    }
    pub fn set_pair(&mut self, pair: &Pair, epoch: &str) -> Result<()> {
        ensure!(!epoch.is_empty(), "Missing library identity.");
        let transaction = self.db.transaction()?;
        put(&transaction, "config", "pair", pair)?;
        put(&transaction, "config", "head", &(0, epoch))?;
        transaction.commit()?;
        Ok(())
    }
    pub fn settings(&self) -> Result<Settings> {
        Ok(self.get("settings")?.unwrap_or_default())
    }
    pub fn configure(&self, s: &Settings) -> Result<()> {
        ensure!(
            (1..=8).contains(&s.downloads),
            "Choose one through eight downloads."
        );
        put(&self.db, "config", "settings", s)
    }
    pub fn disconnect(&self) -> Result<()> {
        self.db.execute("DELETE FROM records", [])?;
        Ok(())
    }
    fn records<T: DeserializeOwned>(&self, bucket: &str) -> Result<BTreeMap<String, T>> {
        let mut stmt = self
            .db
            .prepare("SELECT key,value FROM records WHERE bucket=?")?;
        let mut rows = stmt.query([bucket])?;
        let mut values = BTreeMap::new();
        while let Some(r) = rows.next()? {
            values.insert(r.get(0)?, serde_json::from_str(&r.get::<_, String>(1)?)?);
        }
        Ok(values)
    }
    pub fn bases(&self) -> Result<BTreeMap<String, Base>> {
        self.records("base")
    }
    pub fn remote(&self) -> Result<BTreeMap<String, Item>> {
        self.records("remote")
    }
    pub fn remember(&self, item: &Item, stamp: Stamp) -> Result<()> {
        put(
            &self.db,
            "base",
            &item.key(),
            &Base {
                item: item.clone(),
                stamp,
            },
        )
    }
    pub fn forget(&self, key: &str) -> Result<()> {
        self.db
            .execute("DELETE FROM records WHERE bucket='base' AND key=?", [key])?;
        Ok(())
    }
    pub fn head(&self) -> Result<(i64, String)> {
        Ok(self.get("head")?.unwrap_or_default())
    }
    pub async fn refresh(&mut self, cloud: &Cloud, owner: i64, stop: Option<i64>) -> Result<()> {
        let (mut cursor, mut epoch) = self.head()?;
        let mut end = stop;
        loop {
            let page = cloud.page(cursor, end).await?;
            ensure!(
                page.owner == owner
                    && !page.epoch.is_empty()
                    && (epoch.is_empty() || epoch == page.epoch)
                    && page.until >= cursor
                    && end.is_none_or(|e| e == page.until),
                "The paired account or library identity changed. Sync is paused."
            );
            epoch = page.epoch;
            end = Some(page.until);
            let tx = self.db.transaction()?;
            ensure!(
                cursor == page.until || !page.items.is_empty(),
                "Incomplete change feed."
            );
            for item in page.items {
                ensure!(
                    item.id > 0
                        && item.revision > cursor
                        && item.revision <= page.until
                        && matches!(item.kind.as_str(), "file" | "folder")
                        && matches!(item.active, 0 | 1),
                    "Invalid inventory page."
                );
                cursor = item.revision;
                if item.active == 1 {
                    if disk::included(&item.path, !item.folder())? {
                        put(&tx, "remote", &item.key(), &item)?;
                        continue;
                    }
                    log::info!("Skipping Finder icon {}", item.path);
                }
                tx.execute(
                    "DELETE FROM records WHERE bucket='remote' AND key=?",
                    [item.key()],
                )?;
            }
            put(&tx, "config", "head", &(cursor, &epoch))?;
            tx.commit()?;
            if cursor == page.until {
                return Ok(());
            }
        }
    }
}
