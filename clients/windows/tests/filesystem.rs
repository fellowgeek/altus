use altus_sync::disk::{self, CasePaths, Root, Stamp};
use anyhow::Result;
use std::{fs, io::Write, process::Command};
use tempfile::TempDir;

fn paired() -> Result<(TempDir, Root)> {
    let fixture = TempDir::new()?;
    let library = fixture.path().join("Library");
    let state = fixture.path().join("State");
    fs::create_dir(&library)?;
    fs::create_dir(&state)?;
    let root = Root::pair(&library, &state)?;
    Ok((fixture, root))
}

#[test]
fn windows_names_and_case_collisions() {
    for name in [
        "NUL.txt",
        "aux.png",
        "COM¹.log",
        "folder/Lpt2",
        "snapshot:stream",
        "folder.",
        "draft ",
        "bad<name",
        "../outside",
        ".ALTUS-PAIRING",
        ".ALTUS-TRANSFER-101",
    ] {
        assert!(disk::validate(name).is_err(), "accepted {name:?}");
    }
    assert!(disk::validate("Reports/東京 résumé.txt").is_ok());
    assert!(CasePaths::new(["Reports/Résumé.txt", "reports/RÉSUMÉ.txt"].into_iter()).is_err());
    let paths = CasePaths::new(["One/Résumé.txt", "Two/report.txt"].into_iter()).unwrap();
    assert_eq!(paths.find("ONE/RÉSUMÉ.txt"), Some("One/Résumé.txt"));
}

#[test]
fn case_rename_keeps_identity_and_contents() -> Result<()> {
    let (_fixture, root) = paired()?;
    fs::write(root.path.join("Notes.txt"), b"notes")?;
    let original = root.scan()?.remove("Notes.txt").unwrap();
    assert!(root.stamp("notes.txt")?.is_none());

    let from = root.entry("Notes.txt")?;
    let to = root.entry("notes.txt")?;
    from.rename_to(&to, &original)?;
    assert!(root.stamp("Notes.txt")?.is_none());
    assert!(root.stamp("notes.txt")?.unwrap().same_id(&original));
    assert_eq!(fs::read(root.path.join("notes.txt"))?, b"notes");
    Ok(())
}

#[test]
fn replacement_refuses_a_racing_edit() -> Result<()> {
    let (fixture, root) = paired()?;
    let file = root.path.join("notes.txt");
    fs::write(&file, b"before")?;
    let entry = root.entry("notes.txt")?;
    let expected = entry.stamp()?.unwrap();
    let mut temp = entry.ready()?;
    temp.write_all(b"cloud")?;
    fs::write(&file, b"local edit")?;
    assert!(disk::replace(temp, &expected, &entry, fixture.path(), false).is_err());
    assert_eq!(fs::read(&file)?, b"local edit");

    let expected = entry.stamp()?.unwrap();
    let mut temp = entry.ready()?;
    temp.write_all(b"cloud")?;
    temp.as_file().sync_all()?;
    let downloaded = Stamp::read_file(temp.as_file())?;
    disk::replace(temp, &expected, &entry, fixture.path(), false)?;
    assert_eq!(fs::read(&file)?, b"cloud");
    assert_eq!(entry.stamp()?.unwrap(), entry.installed_stamp(downloaded)?);
    assert_eq!(root.scan()?.len(), 1);
    assert_eq!(fs::read_dir(&root.path)?.count(), 2);
    Ok(())
}

#[test]
fn scan_rejects_a_junction_and_a_replaced_root() -> Result<()> {
    let (fixture, root) = paired()?;
    let outside = fixture.path().join("Outside");
    let junction = root.path.join("Junction");
    fs::create_dir(&outside)?;
    fs::write(outside.join("original"), b"outside")?;
    let created = Command::new("cmd")
        .args(["/C", "mklink", "/J"])
        .arg(&junction)
        .arg(&outside)
        .output()?;
    assert!(
        created.status.success(),
        "{}",
        String::from_utf8_lossy(&created.stderr)
    );
    assert!(root.scan().is_err());
    assert!(root.entry("Junction/original").is_err());
    fs::remove_dir(junction)?;

    let renamed = fixture.path().join("Original");
    fs::rename(&root.path, &renamed)?;
    fs::create_dir(&root.path)?;
    fs::copy(
        renamed.join(".altus-pairing"),
        root.path.join(".altus-pairing"),
    )?;
    assert!(root.check().is_err());
    assert_eq!(fs::read(outside.join("original"))?, b"outside");
    Ok(())
}

#[test]
fn receive_only_recovery_keeps_local_content_outside_the_folder() -> Result<()> {
    let (fixture, root) = paired()?;
    fs::create_dir(root.path.join("Drafts"))?;
    fs::write(root.path.join("Drafts/notes.txt"), b"local")?;
    let recovery = fixture.path().join("Recovered Files");
    fs::create_dir(&recovery)?;
    disk::preserve(&root.entry("Drafts")?, &recovery, false)?;
    assert!(root.scan()?.is_empty());
    let saved = fs::read_dir(recovery)?.next().unwrap()?.path();
    assert_eq!(fs::read(saved.join("notes.txt"))?, b"local");
    root.unmark()?;
    assert!(fs::read_dir(root.path)?.next().is_none());
    Ok(())
}
