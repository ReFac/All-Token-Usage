//! Optimistic atomic writes with rollback for hooks spanning provider and receipt files.
use super::Result;
use serde::de::{Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Value};
use std::{
    fmt, fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    time::SystemTime,
};

pub struct Change {
    pub path: PathBuf,
    pub before: Option<Vec<u8>>,
    pub after: Option<Vec<u8>>,
}
impl Change {
    pub fn new(path: &Path, before: Option<Vec<u8>>, after: Option<Vec<u8>>) -> Self {
        Self {
            path: path.into(),
            before,
            after,
        }
    }
}
fn open_options() -> fs::OpenOptions {
    let mut options = fs::OpenOptions::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .mode(0o600);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.custom_flags(0x0020_0000); // FILE_FLAG_OPEN_REPARSE_POINT
    }
    options
}
pub fn folder(path: &Path) -> io::Result<()> {
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(path)
}
pub fn read(path: &Path) -> Result<Option<Vec<u8>>> {
    match fs::symlink_metadata(path) {
        Ok(m) if !m.is_file() => {
            return Err("The hook configuration path is not a regular file.".into());
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.to_string()),
        _ => {}
    }
    let mut file = open_options()
        .read(true)
        .open(path)
        .map_err(|e| e.to_string())?;
    if !file.metadata().map_err(|e| e.to_string())?.is_file() {
        return Err("The hook configuration path is not a regular file.".into());
    }
    let mut data = Vec::new();
    file.read_to_end(&mut data).map_err(|e| e.to_string())?;
    Ok(Some(data))
}

fn replace(path: &Path, before: Option<&[u8]>, after: Option<&[u8]>) -> Result<()> {
    if before == after {
        return Ok(());
    }
    let check = || {
        if read(path)?.as_deref() == before {
            Ok(())
        } else {
            Err("The hook configuration changed during this operation.".to_owned())
        }
    };
    check()?;
    if let Some(data) = after {
        let parent = path.parent().ok_or("Invalid hook path.")?;
        folder(parent).map_err(|e| e.to_string())?;
        let mut temporary = tempfile::NamedTempFile::new_in(parent).map_err(|e| e.to_string())?;
        if before.is_some() {
            temporary
                .as_file()
                .set_permissions(fs::metadata(path).map_err(|e| e.to_string())?.permissions())
                .map_err(|e| e.to_string())?;
        }
        temporary.write_all(data).map_err(|e| e.to_string())?;
        temporary.flush().map_err(|e| e.to_string())?;
        check()?;
        if before.is_none() {
            temporary
                .persist_noclobber(path)
                .map_err(|e| e.to_string())?;
        } else {
            temporary.persist(path).map_err(|e| e.to_string())?;
        }
    } else {
        fs::remove_file(path).map_err(|e| e.to_string())?;
    }
    Ok(())
}

pub fn commit(changes: &[Change]) -> Result<()> {
    for (index, change) in changes.iter().enumerate() {
        if let Err(error) = replace(
            &change.path,
            change.before.as_deref(),
            change.after.as_deref(),
        ) {
            for prev in changes[..index].iter().rev() {
                let _ = replace(&prev.path, prev.after.as_deref(), prev.before.as_deref());
            }
            return Err(error);
        }
    }
    Ok(())
}

pub fn lock(directory: &Path) -> Result<fs::File> {
    folder(directory).map_err(|e| e.to_string())?;
    let file = open_options()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(directory.join(".lock"))
        .map_err(|e| e.to_string())?;
    if !file.metadata().map_err(|e| e.to_string())?.is_file() {
        return Err("Invalid hook lock.".into());
    }
    file.lock().map_err(|e| e.to_string())?;
    Ok(file)
}

pub fn signal(path: &Path) -> Result<()> {
    folder(path.parent().ok_or("Invalid notification path.")?).map_err(|e| e.to_string())?;
    if fs::symlink_metadata(path).is_ok_and(|m| !m.is_file() || m.len() != 0) {
        return Err("An unmanaged file occupies the hook notification.".into());
    }
    let file = open_options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(path)
        .map_err(|e| e.to_string())?;
    let info = file.metadata().map_err(|e| e.to_string())?;
    if !info.is_file() || info.len() != 0 {
        return Err("An unmanaged file occupies the hook notification.".into());
    }
    file.set_modified(SystemTime::now())
        .map_err(|e| e.to_string())
}

struct Unique(Value);
impl<'de> Deserialize<'de> for Unique {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct Reader;
        impl<'de> Visitor<'de> for Reader {
            type Value = Unique;
            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                write!(f, "unambiguous JSON")
            }
            fn visit_bool<E: serde::de::Error>(self, v: bool) -> std::result::Result<Unique, E> {
                Ok(Unique(v.into()))
            }
            fn visit_i64<E: serde::de::Error>(self, v: i64) -> std::result::Result<Unique, E> {
                Ok(Unique(v.into()))
            }
            fn visit_u64<E: serde::de::Error>(self, v: u64) -> std::result::Result<Unique, E> {
                Ok(Unique(v.into()))
            }
            fn visit_f64<E: serde::de::Error>(self, v: f64) -> std::result::Result<Unique, E> {
                Ok(Unique(v.into()))
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> std::result::Result<Unique, E> {
                Ok(Unique(v.into()))
            }
            fn visit_unit<E: serde::de::Error>(self) -> std::result::Result<Unique, E> {
                Ok(Unique(Value::Null))
            }
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut a: A,
            ) -> std::result::Result<Unique, A::Error> {
                let mut values = Map::new();
                while let Some((k, Unique(v))) = a.next_entry::<String, Unique>()? {
                    if values.insert(k, v).is_some() {
                        return Err(serde::de::Error::custom("duplicate JSON property"));
                    }
                }
                Ok(Unique(values.into()))
            }
            fn visit_seq<A: SeqAccess<'de>>(
                self,
                mut a: A,
            ) -> std::result::Result<Unique, A::Error> {
                let mut values = Vec::new();
                while let Some(Unique(v)) = a.next_element()? {
                    values.push(v);
                }
                Ok(Unique(values.into()))
            }
        }
        d.deserialize_any(Reader)
    }
}

pub fn object(bytes: Option<&[u8]>) -> Result<Map<String, Value>> {
    let Some(data) = bytes else {
        return Ok(Map::new());
    };
    match serde_json::from_slice::<Unique>(data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(data)) {
        Ok(Unique(Value::Object(map))) => Ok(map),
        Ok(_) => Err("The hook configuration must be a JSON object.".into()),
        Err(_) => Err("The hook configuration is not unambiguous JSON.".into()),
    }
}

pub fn dump(obj: &impl serde::Serialize) -> Vec<u8> {
    let mut output = serde_json::to_vec_pretty(obj).expect("valid JSON object");
    output.push(b'\n');
    output
}
