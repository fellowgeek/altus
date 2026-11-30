use gtk::glib;
use log::{LevelFilter, Log, Metadata, Record};
use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::Mutex,
};

const MAX_BYTES: u64 = 5 * 1024 * 1024;

struct ActivityLog {
    path: Mutex<PathBuf>,
}

impl Log for ActivityLog {
    fn enabled(&self, metadata: &Metadata) -> bool {
        metadata.target().split("::").next() == Some("altus_sync")
    }

    fn log(&self, record: &Record) {
        if !self.enabled(record.metadata()) {
            return;
        }
        let timestamp = glib::DateTime::now_utc()
            .and_then(|date| date.format_iso8601())
            .unwrap_or_default();
        let message = record.args().to_string();
        let line = format!("{timestamp} {} {}", record.level(), message.escape_debug());
        let path = self.path.lock().unwrap_or_else(|e| e.into_inner());
        if let Err(error) = append(&path, &line, MAX_BYTES) {
            eprintln!("Could not write Altus activity log ({error}). {line}");
        }
    }

    fn flush(&self) {}
}

fn append(path: &Path, line: &str, limit: u64) -> io::Result<()> {
    let open = || {
        OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path)
    };
    let mut file = open()?;
    if file.metadata()?.len() >= limit {
        fs::rename(path, path.with_extension("log.1"))?;
        file = open()?;
    }
    writeln!(file, "{line}")
}

pub fn init(directory: &Path) {
    let logger = ActivityLog {
        path: Mutex::new(directory.join("sync.log")),
    };
    if log::set_boxed_logger(Box::new(logger)).is_ok() {
        log::set_max_level(LevelFilter::Info);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn keeps_one_private_previous_log_after_rotation() -> io::Result<()> {
        let tmp = tempfile::tempdir()?;
        let path = tmp.path().join("sync.log");
        for line in ["first", "second", "third"] {
            append(&path, line, 4)?;
        }
        assert_eq!(fs::read_to_string(&path)?, "third\n");
        assert_eq!(
            fs::read_to_string(path.with_extension("log.1"))?,
            "second\n"
        );
        assert_eq!(fs::metadata(path)?.permissions().mode() & 0o777, 0o600);
        Ok(())
    }
}
