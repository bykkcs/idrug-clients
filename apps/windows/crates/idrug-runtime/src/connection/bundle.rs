use super::{ConnectionError, Result};
use sha2::{Digest, Sha256};
use std::{
    io::Read,
    path::{Path, PathBuf},
};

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
    // The bundle is an executable trust boundary. Matching size and mtime do
    // not prove unchanged bytes, even after an earlier successful verification.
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
    Ok(())
}

/// Check that the exact bytes match, regardless of file size or timestamps.
#[cfg(test)]
mod integrity_tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn same_size_modified_executable_does_not_pass() {
        let root = std::env::temp_dir().join(format!("idrug-core-integrity-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join("core.bin");
        std::fs::write(&path, b"original").unwrap();
        let expected = format!("{:x}", Sha256::digest(b"original"));
        assert!(verify_file(&path, &expected).is_ok());
        // Same byte length: metadata-based caches incorrectly accepted this.
        let mut file = std::fs::OpenOptions::new().write(true).truncate(true).open(&path).unwrap();
        file.write_all(b"tampered").unwrap();
        file.sync_all().unwrap();
        assert_eq!(std::fs::metadata(&path).unwrap().len(), 8);
        assert!(verify_file(&path, &expected).is_err());
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_dir(&root);
    }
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
