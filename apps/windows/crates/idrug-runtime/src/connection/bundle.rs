use super::{ConnectionError, Result};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    io::Read,
    path::{Path, PathBuf},
    sync::RwLock,
    time::SystemTime,
};

#[derive(Clone, Copy)]
struct CachedMetadata {
    len: u64,
    modified: SystemTime,
}

static VERIFIED_CACHE: RwLock<Option<HashMap<PathBuf, CachedMetadata>>> = RwLock::new(None);

#[derive(Clone, Debug)]
pub struct CoreBundle {
    pub(crate) root: PathBuf,
}
impl CoreBundle {
    pub fn new(root: PathBuf) -> Result<Self> {
        Ok(Self {
            root: root
                .canonicalize()
                .map_err(|_| ConnectionError::Integrity)?,
        })
    }
    pub fn discover() -> Result<Self> {
        let exe = std::env::current_exe().map_err(|_| ConnectionError::Integrity)?;
        Self::new(
            exe.parent()
                .ok_or(ConnectionError::Integrity)?
                .join("cores"),
        )
    }
    pub(crate) fn path(&self, name: &str) -> PathBuf {
        self.root.join(name)
    }
    pub fn verify(&self) -> Result<()> {
        let manifest: serde_json::Value =
            serde_json::from_str(include_str!("../../../../resources/windows-cores.json"))
                .map_err(|_| ConnectionError::Integrity)?;
        for (name, key) in [
            ("xray.exe", "/xray/sha256"),
            ("sing-box.exe", "/singBox/sha256"),
            ("wintun.dll", "/wintunSha256"),
            ("idrug-probe.exe", "/probeSha256"),
            ("geoip.dat", "/geoipSha256"),
            ("geosite.dat", "/geositeSha256"),
        ] {
            let expected = manifest
                .pointer(key)
                .and_then(|v| v.as_str())
                .ok_or(ConnectionError::Integrity)?;
            verify_file(&self.path(name), expected)?;
        }
        Ok(())
    }
}
fn verify_file(path: &Path, expected: &str) -> Result<()> {
    if path
        .symlink_metadata()
        .map_err(|_| ConnectionError::Integrity)?
        .file_type()
        .is_symlink()
    {
        return Err(ConnectionError::Integrity);
    }
    let metadata = std::fs::metadata(path).map_err(|_| ConnectionError::Integrity)?;
    let len = metadata.len();
    let modified = metadata.modified().unwrap_or(SystemTime::UNIX_EPOCH);

    if let Ok(guard) = VERIFIED_CACHE.read() {
        if let Some(cache) = guard.as_ref() {
            if let Some(cached) = cache.get(path) {
                if cached.len == len && cached.modified == modified {
                    return Ok(());
                }
            }
        }
    }

    let mut file = std::fs::File::open(path).map_err(|_| ConnectionError::Integrity)?;
    let mut hash = Sha256::new();
    let mut buf = [0; 65536];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|_| ConnectionError::Integrity)?;
        if n == 0 {
            break;
        }
        hash.update(&buf[..n]);
    }
    if format!("{:x}", hash.finalize()) != expected {
        return Err(ConnectionError::Integrity);
    }
    if let Ok(mut guard) = VERIFIED_CACHE.write() {
        let cache = guard.get_or_insert_with(HashMap::new);
        cache.insert(path.to_path_buf(), CachedMetadata { len, modified });
    }
    Ok(())
}

pub(crate) struct WorkDir {
    pub path: PathBuf,
}
impl WorkDir {
    pub fn create(root: &Path) -> Result<Self> {
        std::fs::create_dir_all(root).map_err(|_| ConnectionError::Storage)?;
        let mut random = [0; 16];
        getrandom::fill(&mut random).map_err(|_| ConnectionError::Random)?;
        let id = random
            .iter()
            .map(|v| format!("{v:02x}"))
            .collect::<String>();
        let path = root.join(format!("session-{id}"));
        let builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            let mut permissions = builder;
            permissions.mode(0o700);
            permissions
                .create(&path)
                .map_err(|_| ConnectionError::Storage)?;
        }
        #[cfg(windows)]
        builder
            .create(&path)
            .map_err(|_| ConnectionError::Storage)?;
        let result = Self { path };
        #[cfg(windows)]
        private_windows_directory(&result.path)?;
        Ok(result)
    }
    pub fn write(&self, name: &str, document: &serde_json::Value) -> Result<PathBuf> {
        use std::io::Write;
        if !matches!(name, "core.json" | "tun.json") {
            return Err(ConnectionError::Storage);
        }
        let path = self.path.join(name);
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&path).map_err(|_| ConnectionError::Storage)?;
        let bytes = zeroize::Zeroizing::new(
            serde_json::to_vec(document).map_err(|_| ConnectionError::Config)?,
        );
        file.write_all(&bytes)
            .and_then(|_| file.sync_all())
            .map_err(|_| ConnectionError::Storage)?;
        Ok(path)
    }
}
impl Drop for WorkDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

#[cfg(windows)]
fn private_windows_directory(path: &Path) -> Result<()> {
    use std::{
        os::windows::ffi::OsStrExt,
        ptr::{null, null_mut},
    };
    use windows_sys::Win32::{
        Foundation::{CloseHandle, LocalFree},
        Security::{Authorization::*, *},
        System::Threading::*,
    };
    unsafe {
        let mut token = null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return Err(ConnectionError::Storage);
        }
        let mut size = 0;
        GetTokenInformation(token, TokenUser, null_mut(), 0, &mut size);
        let mut storage = vec![0usize; (size as usize).div_ceil(std::mem::size_of::<usize>())];
        if GetTokenInformation(
            token,
            TokenUser,
            storage.as_mut_ptr().cast(),
            size,
            &mut size,
        ) == 0
        {
            CloseHandle(token);
            return Err(ConnectionError::Storage);
        }
        CloseHandle(token);
        let user = &*(storage.as_ptr().cast::<TOKEN_USER>());
        let mut sid = null_mut();
        if ConvertSidToStringSidW(user.User.Sid, &mut sid) == 0 {
            return Err(ConnectionError::Storage);
        }
        let mut len = 0;
        while *sid.add(len) != 0 {
            len += 1;
        }
        let sid_text = String::from_utf16_lossy(std::slice::from_raw_parts(sid, len));
        LocalFree(sid.cast());
        let sddl = format!("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;{sid_text})")
            .encode_utf16()
            .chain(Some(0))
            .collect::<Vec<_>>();
        let mut sd = null_mut();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.as_ptr(),
            SDDL_REVISION_1,
            &mut sd,
            null_mut(),
        ) == 0
        {
            return Err(ConnectionError::Storage);
        }
        let mut dacl = null_mut();
        let mut present = 0;
        let mut defaulted = 0;
        let ok = GetSecurityDescriptorDacl(sd, &mut present, &mut dacl, &mut defaulted);
        let name = path
            .as_os_str()
            .encode_wide()
            .chain(Some(0))
            .collect::<Vec<_>>();
        let result = if ok != 0 {
            SetNamedSecurityInfoW(
                name.as_ptr(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                dacl,
                null(),
            )
        } else {
            1
        };
        LocalFree(sd);
        if result != 0 {
            return Err(ConnectionError::Storage);
        }
        Ok(())
    }
}
