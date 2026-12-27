//! Borrowing a gadget that belongs to someone else.
//!
//! Some kernels refuse a second gadget: Android's 4.14 and 4.19 name every
//! gadget's device `android0`. The system's own gadget then has to be used,
//! and given back as it was.

use std::{
    fs,
    io::{Error, ErrorKind, Result, Write},
    os::unix::fs::symlink,
    path::{Component, Path, PathBuf},
};

use crate::{
    function::util::{call_remove_handler, init_remove_handlers},
    lang::Language,
};

/// Gadget attributes that are changed while borrowed.
const ATTRS: &[&str] = &[
    "bDeviceClass",
    "bDeviceSubClass",
    "bDeviceProtocol",
    "idVendor",
    "idProduct",
    "bMaxPacketSize0",
    "bcdDevice",
    "bcdUSB",
    "max_speed",
    "os_desc/use",
    "webusb/use",
];
const STRING_ATTRS: &[&str] = &["manufacturer", "product", "serialnumber"];
const CONFIG_ATTRS: &[&str] = &["bmAttributes", "MaxPower"];

/// What to put back, in the order it was saved. Paths are relative to the
/// gadget's directory.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Record {
    /// An attribute and its value.
    Attr(PathBuf, String),
    /// A configuration. Its functions are the links that follow.
    Config(PathBuf),
    /// A symbolic link and its absolute target.
    Link(PathBuf, PathBuf),
    /// A directory to remove, if the borrower got to create it.
    Created(PathBuf),
    /// The controller the gadget was bound to.
    Udc(String),
}

/// A borrowed gadget's original state, also kept in a file: a process that is
/// killed can't give the gadget back, so the next one does, with [`restore`].
#[derive(Debug)]
pub(crate) struct Borrowed {
    dir: PathBuf,
    backup: PathBuf,
    records: Vec<Record>,
}

impl Borrowed {
    /// Saves the gadget at `dir` to the file `backup`, then unbinds it and
    /// unlinks its functions. `created` are the directories the borrower may
    /// create. An existing `backup` is overwritten: [`restore`] it first.
    pub fn new(dir: &Path, backup: &Path, created: Vec<PathBuf>) -> Result<Self> {
        let mut records = save(dir)?;
        records.extend(created.into_iter().filter(|path| !dir.join(path).exists()).map(Record::Created));
        let borrowed = Self { dir: dir.to_path_buf(), backup: backup.to_path_buf(), records };
        borrowed.write_backup()?;

        if let Err(err) = borrowed.clear() {
            let _ = borrowed.give_back();
            return Err(err);
        }
        Ok(borrowed)
    }

    /// Unbinds the gadget and unlinks the functions of its configurations,
    /// those the borrower created included.
    fn clear(&self) -> Result<()> {
        unbind(&self.dir)?;
        for record in &self.records {
            match record {
                Record::Config(path) => {
                    for (link, _) in links(&self.dir.join(path))? {
                        fs::remove_file(link)?;
                    }
                }
                Record::Created(path) if path.parent() == Some(Path::new("configs")) => {
                    let config = self.dir.join(path);
                    if config.exists() {
                        for (link, _) in links(&config)? {
                            fs::remove_file(link)?;
                        }
                    }
                }
                Record::Attr(path, _) if path.ends_with("use") => write(&self.dir.join(path), "0")?,
                _ => (),
            }
        }
        Ok(())
    }

    /// Puts the gadget back as it was, then deletes the backup. Goes on after
    /// an error, to restore as much as possible, and returns the first one;
    /// the backup is then kept.
    pub fn give_back(&self) -> Result<()> {
        init_remove_handlers();
        let mut result = Ok(());
        let mut check = |what: &Path, res: Result<()>| {
            if let Err(err) = res {
                log::warn!("restoring {} failed: {err}", what.display());
                if result.is_ok() {
                    result = Err(Error::new(err.kind(), format!("restoring {} failed: {err}", what.display())));
                }
            }
        };

        check(&self.dir, self.clear());

        for record in self.records.iter().rev() {
            let Record::Created(path) = record else { continue };
            let path = self.dir.join(path);
            if !path.exists() {
                continue;
            }
            if path.parent().is_some_and(|parent| parent.ends_with("functions")) {
                check(&path, call_remove_handler(&path));
            }
            check(&path, fs::remove_dir(&path));
        }

        for record in &self.records {
            match record {
                Record::Attr(path, value) => check(path, write(&self.dir.join(path), value)),
                Record::Link(path, target) => check(path, symlink(target, self.dir.join(path))),
                _ => (),
            }
        }

        // Last: the kernel checks the functions when binding.
        for record in &self.records {
            if let Record::Udc(udc) = record {
                check(Path::new("UDC"), write(&self.dir.join("UDC"), udc));
            }
        }

        result?;
        match fs::remove_file(&self.backup) {
            Err(err) if err.kind() != ErrorKind::NotFound => Err(err),
            _ => Ok(()),
        }
    }

    /// Writes the backup so that it's either complete or missing.
    fn write_backup(&self) -> Result<()> {
        let partial = self.backup.with_extension("partial");
        let mut file = fs::File::create(&partial)?;
        writeln!(file, "gadget\t{}", self.dir.display())?;
        for record in &self.records {
            match record {
                Record::Attr(path, value) => writeln!(file, "attr\t{}\t{value}", path.display())?,
                Record::Config(path) => writeln!(file, "config\t{}", path.display())?,
                Record::Link(path, target) => writeln!(file, "link\t{}\t{}", path.display(), target.display())?,
                Record::Created(path) => writeln!(file, "created\t{}", path.display())?,
                Record::Udc(udc) => writeln!(file, "udc\t{udc}")?,
            }
        }
        writeln!(file, "end")?;
        file.sync_all()?;
        fs::rename(partial, &self.backup)
    }

    fn read_backup(backup: &Path) -> Result<Self> {
        let invalid = || Error::new(ErrorKind::InvalidData, format!("invalid backup {}", backup.display()));
        let content = fs::read_to_string(backup)?;
        let mut lines = content.lines();
        let dir = lines.next().and_then(|line| line.strip_prefix("gadget\t")).ok_or_else(invalid)?;
        if lines.next_back() != Some("end") {
            return Err(invalid());
        }

        let records = lines
            .map(|line| {
                let mut fields = line.splitn(3, '\t');
                let record = match (fields.next()?, fields.next()?, fields.next()) {
                    ("attr", path, Some(value)) => Record::Attr(relative(path)?, value.to_string()),
                    ("config", path, None) => Record::Config(relative(path)?),
                    ("link", path, Some(target)) => Record::Link(relative(path)?, target.into()),
                    ("created", path, None) => Record::Created(relative(path)?),
                    ("udc", udc, None) => Record::Udc(udc.to_string()),
                    _ => return None,
                };
                Some(record)
            })
            .collect::<Option<_>>()
            .ok_or_else(invalid)?;
        Ok(Self { dir: dir.into(), backup: backup.to_path_buf(), records })
    }
}

/// Gives back the gadget that a process borrowed with this `backup` file and
/// didn't give back. Returns whether there was one.
pub fn restore(backup: impl AsRef<Path>) -> Result<bool> {
    let backup = backup.as_ref();
    if !backup.try_exists()? {
        return Ok(false);
    }
    let borrowed = Borrowed::read_backup(backup)?;
    if borrowed.dir.is_dir() {
        borrowed.give_back()?;
    } else {
        // The system was restarted, or its gadget removed.
        fs::remove_file(backup)?;
    }
    Ok(true)
}

/// The configuration of the gadget at `dir` with the number `number`, as the
/// host sees it: the `1` of `b.1`.
pub(crate) fn find_config(dir: &Path, number: usize) -> Result<Option<PathBuf>> {
    let number = number.to_string();
    Ok(subdirs(&dir.join("configs"))?
        .into_iter()
        .find(|config| config.extension().is_some_and(|ext| *ext == *number)))
}

/// The directory with the strings of `dir`, a gadget or configuration, in
/// `lang`. Its name may be written otherwise than ours: Android's is `0x409`.
pub(crate) fn find_lang(dir: &Path, lang: Language) -> Result<Option<PathBuf>> {
    let strings = dir.join("strings");
    if !strings.is_dir() {
        return Ok(None); // A configuration yet to be created.
    }
    let lang: u16 = lang.into();
    Ok(subdirs(&strings)?.into_iter().find(|lang_dir| {
        let name = lang_dir.file_name().and_then(|name| name.to_str()).unwrap_or_default();
        u16::from_str_radix(name.trim_start_matches("0x"), 16) == Ok(lang)
    }))
}

/// How many configurations the gadget has.
pub(crate) fn config_count(dir: &Path) -> Result<usize> {
    Ok(subdirs(&dir.join("configs"))?.len())
}

fn save(dir: &Path) -> Result<Vec<Record>> {
    let mut records = Vec::new();
    let mut attr = |path: PathBuf| -> Result<()> {
        match fs::read_to_string(dir.join(&path)) {
            Ok(value) => {
                let value = value.trim_end_matches(['\n', '\0']).to_string();
                if value.contains('\n') {
                    return Err(Error::new(
                        ErrorKind::InvalidData,
                        format!("{} has several lines", path.display()),
                    ));
                }
                records.push(Record::Attr(path, value));
                Ok(())
            }
            // Not every kernel has them all.
            Err(err) if err.kind() == ErrorKind::NotFound => Ok(()),
            Err(err) => Err(err),
        }
    };

    for name in ATTRS {
        attr(name.into())?;
    }
    for lang in subdirs(&dir.join("strings"))? {
        for name in STRING_ATTRS {
            attr(within(dir, &lang.join(name)))?;
        }
    }
    let configs = subdirs(&dir.join("configs"))?;
    for config in &configs {
        for name in CONFIG_ATTRS {
            attr(within(dir, &config.join(name)))?;
        }
        for lang in subdirs(&config.join("strings"))? {
            attr(within(dir, &lang.join("configuration")))?;
        }
    }
    for config in &configs {
        records.push(Record::Config(within(dir, config)));
        for (link, target) in links(config)? {
            records.push(Record::Link(within(dir, &link), target));
        }
    }
    let udc = fs::read_to_string(dir.join("UDC"))?;
    if !udc.trim().is_empty() {
        records.push(Record::Udc(udc.trim().to_string()));
    }
    Ok(records)
}

fn unbind(dir: &Path) -> Result<()> {
    let udc = dir.join("UDC");
    if fs::read_to_string(&udc)?.trim().is_empty() {
        return Ok(());
    }
    write(&udc, "")
}

/// Writes an attribute. An empty value is written as a newline, which the
/// kernel strips: writing nothing would leave the attribute as it is.
fn write(path: &Path, value: &str) -> Result<()> {
    fs::write(path, if value.is_empty() { "\n" } else { value })
}

/// The directories in `dir`, sorted; not the links to some.
fn subdirs(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut dirs = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            dirs.push(entry.path());
        }
    }
    dirs.sort();
    Ok(dirs)
}

/// The symbolic links in `dir`, sorted, which is the order Android numbers
/// its functions in, and their absolute targets.
fn links(dir: &Path) -> Result<Vec<(PathBuf, PathBuf)>> {
    let mut links = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        if entry.file_type()?.is_symlink() {
            links.push((entry.path(), fs::canonicalize(entry.path())?));
        }
    }
    links.sort();
    Ok(links)
}

fn within(dir: &Path, path: &Path) -> PathBuf {
    path.strip_prefix(dir).expect("path is in the gadget").to_path_buf()
}

/// `path`, unless it leads out of the gadget.
fn relative(path: &str) -> Option<PathBuf> {
    let path = PathBuf::from(path);
    path.components().all(|c| matches!(c, Component::Normal(_))).then_some(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A directory that stands in for Android's gadget.
    struct Fake(PathBuf);

    impl Fake {
        fn new(name: &str) -> Self {
            let root = std::env::temp_dir().join(format!("usb-gadget-borrow-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let fake = Self(root);
            let dir = fake.dir();
            for path in ["strings/0x409", "configs/b.1/strings/0x409", "functions/mtp.gs0", "functions/ffs.adb"] {
                fs::create_dir_all(dir.join(path)).unwrap();
            }
            for (path, value) in [
                ("idVendor", "0x22d9\n"),
                ("idProduct", "0x2765\n"),
                ("UDC", "a600000.dwc3\n"),
                ("strings/0x409/manufacturer", "OnePlus\n"),
                ("strings/0x409/serialnumber", "\n"),
                ("configs/b.1/MaxPower", "500\n"),
                ("configs/b.1/strings/0x409/configuration", "mtp_adb\n"),
            ] {
                fs::write(dir.join(path), value).unwrap();
            }
            symlink(dir.join("functions/mtp.gs0"), dir.join("configs/b.1/f1")).unwrap();
            symlink(dir.join("functions/ffs.adb"), dir.join("configs/b.1/f2")).unwrap();
            fake
        }

        fn dir(&self) -> PathBuf {
            self.0.join("g1")
        }

        fn backup(&self) -> PathBuf {
            self.0.join("backup")
        }

        fn read(&self, path: &str) -> String {
            fs::read_to_string(self.dir().join(path)).unwrap().trim().to_string()
        }

        fn borrow(&self) -> Borrowed {
            Borrowed::new(&self.dir(), &self.backup(), vec!["functions/hid.ours".into(), "strings/0x40c".into()])
                .unwrap()
        }

        /// What a borrower does.
        fn change(&self) {
            let dir = self.dir();
            fs::create_dir(dir.join("functions/hid.ours")).unwrap();
            fs::create_dir(dir.join("strings/0x40c")).unwrap();
            symlink(dir.join("functions/hid.ours"), dir.join("configs/b.1/hid.ours")).unwrap();
            for path in ["idVendor", "strings/0x409/manufacturer", "strings/0x409/serialnumber", "UDC"] {
                fs::write(dir.join(path), "changed").unwrap();
            }
        }

        fn assert_original(&self) {
            assert_eq!(self.read("idVendor"), "0x22d9");
            assert_eq!(self.read("UDC"), "a600000.dwc3");
            assert_eq!(self.read("strings/0x409/manufacturer"), "OnePlus");
            assert_eq!(self.read("strings/0x409/serialnumber"), "");
            assert_eq!(self.read("configs/b.1/strings/0x409/configuration"), "mtp_adb");
            let names: Vec<_> = links(&self.dir().join("configs/b.1"))
                .unwrap()
                .into_iter()
                .map(|(link, target)| {
                    let name = |path: PathBuf| path.file_name().unwrap().to_str().unwrap().to_string();
                    (name(link), name(target))
                })
                .collect();
            assert_eq!(names, [("f1".into(), "mtp.gs0".into()), ("f2".into(), "ffs.adb".to_string())]);
            assert!(!self.dir().join("functions/hid.ours").exists());
            assert!(!self.dir().join("strings/0x40c").exists());
            assert!(!self.backup().exists());
        }
    }

    impl Drop for Fake {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn unbinds_and_unlinks_then_gives_back() {
        let fake = Fake::new("gives-back");
        let borrowed = fake.borrow();
        assert_eq!(fake.read("UDC"), "");
        assert!(links(&fake.dir().join("configs/b.1")).unwrap().is_empty());
        fake.change();
        borrowed.give_back().unwrap();
        fake.assert_original();
    }

    #[test]
    fn restores_after_the_borrower_was_killed() {
        let fake = Fake::new("killed");
        drop(fake.borrow());
        fake.change();
        assert!(restore(fake.backup()).unwrap());
        fake.assert_original();
        assert!(!restore(fake.backup()).unwrap());
    }

    #[test]
    fn gives_back_a_gadget_without_configurations() {
        let fake = Fake::new("no-config");
        let dir = fake.dir();
        fs::remove_dir_all(dir.join("configs/b.1")).unwrap();
        fs::write(dir.join("UDC"), "\n").unwrap();
        let created = vec!["functions/hid.ours".into(), "configs/c.1".into()];
        let borrowed = Borrowed::new(&dir, &fake.backup(), created).unwrap();
        fs::create_dir(dir.join("functions/hid.ours")).unwrap();
        fs::create_dir(dir.join("configs/c.1")).unwrap();
        symlink(dir.join("functions/hid.ours"), dir.join("configs/c.1/hid.ours")).unwrap();

        borrowed.give_back().unwrap();
        assert!(subdirs(&dir.join("configs")).unwrap().is_empty());
        assert!(!dir.join("functions/hid.ours").exists());
        assert!(!fake.backup().exists());
    }

    #[test]
    fn finds_a_language_however_it_is_written() {
        let fake = Fake::new("lang");
        let expected = fake.dir().join("strings/0x409");
        assert_eq!(find_lang(&fake.dir(), Language::Other(0x0409)).unwrap(), Some(expected));
        assert_eq!(find_lang(&fake.dir(), Language::Other(0x040c)).unwrap(), None);
    }

    #[test]
    fn refuses_a_cut_or_outside_backup() {
        let fake = Fake::new("invalid");
        for content in ["gadget\t/g1\nattr\tidVendor\t0x1", "gadget\t/g1\ncreated\t../g2\nend\n"] {
            fs::write(fake.backup(), content).unwrap();
            assert_eq!(restore(fake.backup()).unwrap_err().kind(), ErrorKind::InvalidData);
        }
    }
}
